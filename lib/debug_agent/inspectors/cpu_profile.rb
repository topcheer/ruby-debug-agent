require 'timeout'

module DebugAgent
  # CPU profiler inspector. Uses stackprof if available, otherwise falls back
  # to a sampling profiler that periodically captures caller stacks.
  @cpu_profile_data = nil
  @cpu_profile_running = false
  @cpu_profile_lock = Mutex.new

  MAX_CPU_PROFILE_DURATION_SECONDS = 60
  MAX_TOP_FUNCTIONS_LIMIT = 200

  class << self
    attr_reader :cpu_profile_data, :cpu_profile_running
  end

  register_tool('start_cpu_profile',
                'Start CPU profiling for a given duration (1-60s). Uses stackprof if available, ' \
                'otherwise falls back to a sampling profiler. Auto-stops after duration.',
                duration_seconds: { type: 'integer', description: 'Profile duration in seconds (1-60, default 10)', required: false },
                timeout_seconds: 90) do |duration_seconds: 10|
    duration = ToolTimeout.clamp_int(duration_seconds, 1, MAX_CPU_PROFILE_DURATION_SECONDS, 10)

    started_here = false
    @cpu_profile_lock.synchronize do
      next { error: 'CPU profile already running' } if @cpu_profile_running
      @cpu_profile_running = true
      @cpu_profile_data = nil
      started_here = true
    end

    begin
      if defined?(::StackProf)
        # StackProf path: block-based profiling with cooperative sleep
        StackProf.run(mode: :cpu, interval: 1000) do
          ToolTimeout.cooperative_sleep(duration)
        end
        raw = StackProf.results
        @cpu_profile_data = parse_stackprof(raw) if raw
        {
          status: 'completed',
          backend: 'stackprof',
          duration_seconds: duration,
          samples: raw ? raw[:samples] : 0
        }
      else
        # Fallback: sampling profiler using caller stacks (cooperative with ToolContext)
        samples = Hash.new(0)
        total_samples = 0
        end_time = Process.clock_gettime(Process::CLOCK_MONOTONIC) + duration
        ctx = ToolTimeout.current_context

        while Process.clock_gettime(Process::CLOCK_MONOTONIC) < end_time && @cpu_profile_running
          break if ctx&.cancelled?

          stack = caller(2)&.join("\n")
          if stack
            samples[stack] += 1
            total_samples += 1
          end
          break if ToolTimeout.cooperative_sleep(0.01)
        end

        @cpu_profile_data = parse_call_samples(samples, total_samples)
        {
          status: 'completed',
          backend: 'sampling',
          duration_seconds: duration,
          total_samples: total_samples,
          unique_stacks: samples.size
        }
      end
    ensure
      @cpu_profile_lock.synchronize { @cpu_profile_running = false } if started_here
    end
  rescue => e
    { error: e.message }
  end

  register_tool('stop_cpu_profile',
                'Stop CPU profiling and return top 20 methods by self time. ' \
                'Each entry includes method name, file, line, self_ms, total_ms, calls.') do
    next { error: 'No profile data available. Run start_cpu_profile first.' } unless @cpu_profile_data

    @cpu_profile_running = false
    top = (@cpu_profile_data[:functions] || []).first(20)

    {
      status: 'stopped',
      backend: @cpu_profile_data[:backend],
      total_samples: @cpu_profile_data[:total_samples],
      top_functions: top
    }
  rescue => e
    { error: e.message }
  end

  register_tool('get_top_functions',
                'Return top methods from last CPU profile. Sort by self_time, total_time, or calls.',
                limit: { type: 'integer', description: 'Number of functions to return (default 20)', required: false },
                sort_by: { type: 'string', description: 'Sort key: self_time, total_time, or calls (default self_time)', required: false }) do |limit: 20, sort_by: 'self_time'|
    next { error: 'No profile data available. Run start_cpu_profile first.' } unless @cpu_profile_data

    funcs = (@cpu_profile_data[:functions] || []).dup
    sort_key = %w[self_time total_time calls].include?(sort_by.to_s) ? sort_by.to_sym : :self_time
    funcs.sort_by! { |f| -f[sort_key].to_f }
    clamped = ToolTimeout.clamp_int(limit, 1, MAX_TOP_FUNCTIONS_LIMIT, 20)
    top = funcs.first(clamped)

    {
      sort_by: sort_key,
      total_functions: @cpu_profile_data[:functions]&.size || 0,
      top_functions: top
    }
  rescue => e
    { error: e.message }
  end

  # --- Helpers ---

  class << self
    private

    def parse_stackprof(raw)
      return nil unless raw && raw[:frames]

      total = raw[:samples].to_i
      # A profile that collected no samples has no percentages to report. Dividing
      # by it would put NaN / Infinity into the result and break JSON.
      return { backend: 'stackprof', total_samples: 0, functions: [] } unless total.positive?

      span = ((raw[:gc_profile_time] || raw[:walltime] || 0) * 1000)
      funcs = raw[:frames].map do |_frame_key, frame|
        {
          method: frame[:name] || 'unknown',
          file: frame[:file],
          line: frame[:line],
          self_ms: (frame[:samples].to_f / total * span).round(2),
          total_ms: (frame[:total_samples].to_f / total * span).round(2),
          calls: frame[:samples].to_i
        }
      end.sort_by { |f| -f[:self_ms] }

      {
        backend: 'stackprof',
        total_samples: raw[:samples],
        functions: funcs
      }
    end

    def parse_call_samples(samples, total_samples)
      method_stats = Hash.new { |h, k| h[k] = { self_time: 0, total_time: 0, calls: 0 } }

      samples.each do |stack_str, count|
        lines = stack_str.split("\n")
        next if lines.empty?

        # First line of caller(2) is the most recently called method
        top_line = lines.first
        parsed = parse_backtrace_line(top_line)

        key = "#{parsed[:file]}:#{parsed[:method]}"
        method_stats[key][:self_time] += count
        method_stats[key][:total_time] += count
        method_stats[key][:calls] += 1

        # All lines contribute to total_time of their respective methods
        lines.each do |line|
          p = parse_backtrace_line(line)
          k = "#{p[:file]}:#{p[:method]}"
          method_stats[k][:total_time] += count
          method_stats[k][:calls] += count unless k == key
        end
      end

      funcs = method_stats.map do |_k, s|
        parsed = parse_backtrace_line(samples.keys.find { |stk| stk.include?(_k) || true }&.split("\n")&.first || '')
        {
          method: _k.split(':').last,
          file: _k.split(':')[0...-1].join(':'),
          line: parsed[:line],
          self_ms: (s[:self_time].to_f / total_samples.to_f * 10000).round(2),
          total_ms: (s[:total_time].to_f / total_samples.to_f * 10000).round(2),
          calls: s[:calls]
        }
      end.sort_by { |f| -f[:self_ms] }

      {
        backend: 'sampling',
        total_samples: total_samples,
        functions: funcs
      }
    end

    def parse_backtrace_line(line)
      # Format: "/path/to/file.rb:42:in `method_name'"
      if line =~ /^(.+):(\d+):in `(.+)'$/
        { file: $1, line: $2.to_i, method: $3 }
      else
        { file: 'unknown', line: 0, method: 'unknown' }
      end
    end
  end
end

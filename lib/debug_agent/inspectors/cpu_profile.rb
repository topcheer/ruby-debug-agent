require 'json'
require 'time'

module DebugAgent
  # CPU profiler (M8 rework). start_cpu_profile returns at once and profiles in
  # a background thread for the duration or until stop_cpu_profile: with
  # StackProf (when the gem is loaded) over the whole process, else with a
  # thread sampler that takes every thread's backtrace every
  # THREAD_SAMPLE_INTERVAL_MS. The profile covers every thread the runtime lets
  # the profiler sample, not only the thread that called start.
  @cpu_profile_data = nil
  @cpu_profile_running = false
  @cpu_profile_lock = Mutex.new
  @cpu_profile_thread = nil
  @cpu_profile_started_at = nil
  @cpu_profile_duration = nil
  @cpu_profile_backend = nil
  @cpu_profile_stop_requested = false

  MAX_CPU_PROFILE_DURATION_SECONDS = 120
  MAX_TOP_FUNCTIONS_LIMIT = 200
  THREAD_SAMPLE_INTERVAL_MS = 10
  STACKPROF_INTERVAL_US = 1000 # 1 ms
  PROFILE_POLL_SECONDS = 0.02

  class << self
    attr_reader :cpu_profile_data, :cpu_profile_running

    def cpu_profile_running?
      @cpu_profile_running == true
    end

    # Test and diagnostic helper: stop a running profile and wait for its thread.
    def stop_cpu_profile_for_test
      thread = nil
      @cpu_profile_lock.synchronize do
        @cpu_profile_stop_requested = true if @cpu_profile_running
        thread = @cpu_profile_thread
      end
      thread&.join(5)
      nil
    end

    # Test helper: also forget the last profile, so a fresh example has none.
    def reset_cpu_profile_for_test
      stop_cpu_profile_for_test
      DebugAgent::SamplerSlot.release(:cpu_profile)
      @cpu_profile_lock.synchronize do
        @cpu_profile_data = nil
        @cpu_profile_thread = nil
        @cpu_profile_started_at = nil
        @cpu_profile_duration = nil
        @cpu_profile_backend = nil
        @cpu_profile_stop_requested = false
      end
      nil
    end
  end

  register_tool('start_cpu_profile',
                'Start CPU profiling in the background for duration_seconds (1-120, default 10) and return at ' \
                'once; call stop_cpu_profile to end it early. Uses stackprof when it is loaded, else a thread sampler',
                duration_seconds: { type: 'integer', description: 'Profile duration in seconds (1-120, default 10)', required: false }) do |duration_seconds: 10|
    duration = ToolTimeout.clamp_int(duration_seconds, 1, MAX_CPU_PROFILE_DURATION_SECONDS, 10)
    backend = (defined?(::StackProf) && ::StackProf.respond_to?(:start) && ::StackProf.respond_to?(:stop)) ? 'stackprof' : 'thread_sampler'

    started =
      @cpu_profile_lock.synchronize do
        if @cpu_profile_running
          next({ running: true, duration: @cpu_profile_duration, started_at: @cpu_profile_started_at, backend: @cpu_profile_backend })
        end

        @cpu_profile_running = true
        unless DebugAgent::SamplerSlot.try_acquire(:cpu_profile)
          @cpu_profile_running = false
          next({ running: true, busy: DebugAgent::SamplerSlot.holder_label, duration: nil, started_at: nil, backend: backend })
        end
        @cpu_profile_data = nil
        @cpu_profile_duration = duration
        @cpu_profile_started_at = Time.now.utc.iso8601
        @cpu_profile_backend = backend
        @cpu_profile_stop_requested = false
        @cpu_profile_thread = Thread.new { run_profile(backend, duration) }
        @cpu_profile_thread.report_on_exception = false
        { running: false, duration: duration, started_at: @cpu_profile_started_at, backend: backend }
      end

    platform = {
      backend: started[:backend],
      sample_interval_ms: started[:backend] == 'stackprof' ? STACKPROF_INTERVAL_US / 1000.0 : THREAD_SAMPLE_INTERVAL_MS,
      ruby_version: RUBY_VERSION,
      engine: RUBY_ENGINE,
      # Known once the profile has ended (the earlier shape of this answer).
      samples: nil,
      total_samples: nil,
      unique_stacks: nil
    }

    if started[:busy]
      next platform.merge(
        status: 'not_started',
        active: false,
        duration_seconds: nil,
        started_at: nil,
        message: "not started: #{started[:busy]} is running (one sampler at a time); call again when it has stopped.",
        error: nil
      )
    end

    if started[:running]
      next platform.merge(
        status: 'already_running',
        active: true,
        duration_seconds: started[:duration],
        started_at: started[:started_at],
        message: 'A profile is already running; call stop_cpu_profile to end it early or wait for its duration.',
        error: nil
      )
    end

    platform.merge(
      status: 'started',
      active: true,
      duration_seconds: started[:duration],
      started_at: started[:started_at],
      message: "CPU profiling started in the background for #{started[:duration]}s over every thread; call stop_cpu_profile to end it early.",
      error: nil
    )
  rescue => e
    @cpu_profile_lock.synchronize { @cpu_profile_running = false }
    DebugAgent::SamplerSlot.release(:cpu_profile)
    { status: 'error', active: false, duration_seconds: nil, started_at: nil, message: nil, error: e.message }
  end

  # Runs in the background thread: samples until the duration is over or
  # stop_cpu_profile asks for the end, then stores the parsed profile.
  def self.run_profile(backend, duration)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + duration
    gc_before = (GC.stat[:time] rescue nil)
    cpu_before = Process.times
    gc_delta = nil
    cpu_delta = nil

    data =
      if backend == 'stackprof'
        ::StackProf.start(mode: :cpu, interval: STACKPROF_INTERVAL_US, raw: true)
        until stop_requested? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          sleep(PROFILE_POLL_SECONDS)
        end
        ::StackProf.stop
        raw = ::StackProf.results
        gc_delta = gc_time_delta_ms(gc_before)
        cpu_delta = cpu_seconds_delta(cpu_before)
        parse_stackprof(raw)
      else
        sampler = ThreadSampler.new(THREAD_SAMPLE_INTERVAL_MS / 1000.0)
        sampler.run(deadline) { stop_requested? }
        gc_delta = gc_time_delta_ms(gc_before)
        cpu_delta = cpu_seconds_delta(cpu_before)
        sampler.profile
      end

    data[:gc_time_ms] = gc_delta if data
    data[:cpu_seconds_delta] = cpu_delta if data
    @cpu_profile_lock.synchronize { @cpu_profile_data = data }
  rescue StandardError => e
    @cpu_profile_lock.synchronize do
      @cpu_profile_data = { backend: backend, total_samples: 0, functions: [], error: e.message }
    end
  ensure
    @cpu_profile_lock.synchronize { @cpu_profile_running = false }
    DebugAgent::SamplerSlot.release(:cpu_profile)
  end

  def self.stop_requested?
    @cpu_profile_lock.synchronize { @cpu_profile_stop_requested }
  end

  def self.gc_time_delta_ms(before)
    after = (GC.stat[:time] rescue nil)
    return nil if before.nil? || after.nil?

    (after - before).to_f
  end

  def self.cpu_seconds_delta(before)
    now = Process.times
    ((now.utime - before.utime) + (now.stime - before.stime)).round(4)
  end

  register_tool('stop_cpu_profile',
                'Stop the running CPU profile (or read the last one) and return the top functions by total time') do
    thread, running, elapsed =
      @cpu_profile_lock.synchronize do
        elapsed = @cpu_profile_started_at ? Time.now - Time.iso8601(@cpu_profile_started_at) : nil
        if @cpu_profile_running
          @cpu_profile_stop_requested = true
          [@cpu_profile_thread, true, elapsed]
        else
          [nil, false, nil]
        end
      end

    # Let the background thread finish its last sample and store the profile.
    thread&.join(5) if running

    data, backend, duration, started_at, stop_requested =
      @cpu_profile_lock.synchronize do
        [@cpu_profile_data, @cpu_profile_backend, @cpu_profile_duration, @cpu_profile_started_at, @cpu_profile_stop_requested]
      end

    elapsed_seconds = if running
                        elapsed&.round(3)
                      elsif data && started_at
                        # A profile that ended by itself ran for its duration.
                        duration&.to_f
                      end

    platform = {
      backend: backend || (defined?(::StackProf) && ::StackProf.respond_to?(:start) ? 'stackprof' : 'thread_sampler'),
      per_thread: nil,
      gc_time_ms: nil,
      cpu_seconds_delta: nil,
      sample_interval_ms: backend == 'stackprof' ? STACKPROF_INTERVAL_US / 1000.0 : THREAD_SAMPLE_INTERVAL_MS
    }

    unless data
      next platform.merge(
        status: 'not_running',
        elapsed_seconds: nil,
        total_samples: nil,
        top_functions: nil,
        message: 'No profile is running and none has run yet; call start_cpu_profile first.',
        error: nil
      )
    end

    top = (data[:functions] || []).first(20)
    platform.merge(
      backend: data[:backend] || backend,
      per_thread: data[:per_thread],
      gc_time_ms: data[:gc_time_ms],
      cpu_seconds_delta: data[:cpu_seconds_delta],
      status: running ? 'stopped' : 'completed',
      elapsed_seconds: elapsed_seconds,
      total_samples: data[:total_samples],
      top_functions: top,
      message: data[:error] ? "The profile ended with an error: #{data[:error]}" : nil,
      error: data[:error]
    )
  rescue => e
    { status: 'error', elapsed_seconds: nil, total_samples: nil, top_functions: nil, message: nil, error: e.message }
  end

  register_tool('get_top_functions',
                'Return top functions from the last CPU profile (self, total, samples or calls; default total)',
                limit: { type: 'integer', description: 'Number of top functions to return (default 20, 1 to 200)', required: false },
                sort_by: { type: 'string', description: 'Sort key: self, total, samples or calls (default total)', required: false }) do |limit: 20, sort_by: 'total'|
    data = @cpu_profile_lock.synchronize { @cpu_profile_data }

    clamped = ToolTimeout.clamp_int(limit, 1, MAX_TOP_FUNCTIONS_LIMIT, 20)
    wanted = sort_by.to_s.downcase
    key = %w[self total samples calls].include?(wanted) ? wanted : 'total'

    unless data
      next {
        count: 0,
        sort_by: key,
        functions: [],
        total_functions: 0,
        top_functions: [],
        sort_by_requested: sort_by.to_s,
        message: 'No profile data available. Call start_cpu_profile, then stop_cpu_profile (or wait for the duration).',
        error: nil
      }
    end

    funcs = (data[:functions] || []).dup
    funcs.sort_by! { |f| -(f[:"#{key}_ms"] || f[key.to_sym] || 0).to_f }
    top = funcs.first(clamped)

    {
      count: top.size,
      sort_by: key,
      functions: top,
      total_functions: funcs.size,
      top_functions: top,
      sort_by_requested: sort_by.to_s,
      message: nil,
      error: data[:error]
    }
  rescue => e
    { count: 0, sort_by: 'total', functions: [], error: e.message }
  end

  # --- Samplers and parsing ---

  # Samples every thread's Ruby backtrace at a fixed interval (Thread#backtrace
  # works across threads in MRI). A sample of one thread is one observation:
  # self goes to the top frame, total to every frame of that stack.
  class ThreadSampler
    attr_reader :profile

    def initialize(interval_seconds)
      @interval = interval_seconds
      @self = Hash.new(0)
      @total = Hash.new(0)
      @frames = {}
      @per_thread = Hash.new(0)
      @observations = 0
    end

    def run(deadline)
      me = Thread.current
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        break if yield

        tick_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        Thread.list.each do |t|
          next if t.equal?(me) || !t.alive?

          bt = begin
            t.backtrace
          rescue StandardError
            nil
          end
          next if bt.nil? || bt.empty?

          @observations += 1
          @per_thread[{ thread_id: t.object_id, thread_name: t.name }] += 1
          seen = {}
          bt.each_with_index do |line, index|
            parsed = DebugAgent.parse_backtrace_line(line)
            key = "#{parsed[:file]}:#{parsed[:line]}:#{parsed[:method]}"
            @frames[key] ||= parsed
            @total[key] += 1 unless seen[key]
            seen[key] = true
            @self[key] += 1 if index.zero?
          end
        end
        remaining = @interval - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - tick_at)
        sleep(remaining) if remaining.positive?
      end
    end

    def profile
      ms_per_sample = @interval * 1000.0
      functions = @total.map do |key, total|
        frame = @frames[key]
        self_samples = @self[key]
        {
          function: frame[:method],
          file: frame[:file],
          line: frame[:line],
          self_ms: (self_samples * ms_per_sample).round(2),
          total_ms: (total * ms_per_sample).round(2),
          samples: self_samples,
          calls: nil
        }
      end.sort_by { |f| -f[:total_ms] }

      {
        backend: 'thread_sampler',
        total_samples: @observations,
        functions: functions,
        per_thread: @per_thread.map do |meta, count|
          { thread_id: meta[:thread_id], thread_name: meta[:thread_name], samples: count }
        end.sort_by { |p| -p[:samples] }.first(50)
      }
    end
  end

  class << self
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
          function: frame[:name] || 'unknown',
          file: frame[:file],
          line: frame[:line],
          self_ms: (frame[:samples].to_f / total * span).round(2),
          total_ms: (frame[:total_samples].to_f / total * span).round(2),
          samples: frame[:samples].to_i,
          calls: nil
        }
      end.sort_by { |f| -f[:self_ms] }

      {
        backend: 'stackprof',
        total_samples: total,
        functions: funcs,
        per_thread: nil
      }
    end

    def parse_call_samples(samples, total_samples)
      method_stats = Hash.new { |h, k| h[k] = { self_time: 0, total_time: 0, calls: 0 } }

      samples.each do |stack_str, count|
        lines = stack_str.split("\n")
        next if lines.empty?

        top_line = lines.first
        parsed = parse_backtrace_line(top_line)

        key = "#{parsed[:file]}:#{parsed[:method]}"
        method_stats[key][:self_time] += count
        method_stats[key][:total_time] += count
        method_stats[key][:calls] += 1

        lines.each do |line|
          p = parse_backtrace_line(line)
          k = "#{p[:file]}:#{p[:method]}"
          method_stats[k][:total_time] += count
          method_stats[k][:calls] += count unless k == key
        end
      end

      funcs = method_stats.map do |_k, s|
        {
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
      # Ruby 3.4+: "/path/to/file.rb:42:in 'method_name'". Ruby 3.0 to 3.3:
      # "/path/to/file.rb:42:in `method_name'" (a backtick opens, a single quote
      # closes; seen in the ruby:3.0 to ruby:3.3 images). One backtrace can hold
      # both shapes, so each frame is matched on its own.
      if line =~ /^(.+):(\d+):in ([`'])(.+)'$/
        { file: $1, line: $2.to_i, method: $4 }
      else
        { file: 'unknown', line: 0, method: 'unknown' }
      end
    end
  end
end

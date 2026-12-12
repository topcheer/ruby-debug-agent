require 'time'
require 'thread'

module DebugAgent
  MAX_REQUESTS = 500
  @request_buffer = []
  @buffer_lock = Mutex.new
  # Cumulative counters behind the flight recorder (request_rate,
  # request_latency_ms, response_4xx_rate, response_5xx_rate); unlike the
  # ring buffer above they never drop entries.
  @http_totals = { count: 0, duration_ms: 0.0, status_5xx: 0, status_4xx: 0 }
  @http_totals_lock = Mutex.new

  # Requests in flight between DebugAgent.begin_request and the end callback
  # it returns (see HttpRequestTracker.begin_request).
  @active_requests = {}
  @active_lock = Mutex.new
  @active_seq = 0
  # In-flight requests older than this are reported as stuck.
  ACTIVE_STUCK_MS = 30_000
  MAX_SLOW_REQUESTS = 20

  module HttpRequestTracker
    def self.record(method, path, status, duration_ms, client = '')
      safe_path = Sanitizer.sanitize_string(path.to_s)
      DebugAgent.instance_variable_get(:@buffer_lock).synchronize do
        buffer = DebugAgent.instance_variable_get(:@request_buffer)
        buffer << {
          timestamp: Time.now.iso8601,
          method: method,
          path: safe_path,
          status: status,
          duration_ms: duration_ms.round(2),
          client: client
        }
        buffer.shift if buffer.size > MAX_REQUESTS
      end

      DebugAgent.instance_variable_get(:@http_totals_lock).synchronize do
        totals = DebugAgent.instance_variable_get(:@http_totals)
        totals[:count] += 1
        totals[:duration_ms] += duration_ms.to_f
        code = status.to_i
        if code >= 500
          totals[:status_5xx] += 1
        elsif code >= 400
          totals[:status_4xx] += 1
        end
      end
    end

    # Snapshot of the cumulative request counters since the process started:
    # count, duration_ms, status_5xx, status_4xx (feeds the flight recorder).
    def self.totals
      DebugAgent.instance_variable_get(:@http_totals_lock).synchronize do
        DebugAgent.instance_variable_get(:@http_totals).dup
      end
    end

    # Number of requests currently in flight (feeds the flight recorder).
    def self.active_count
      DebugAgent.instance_variable_get(:@active_lock).synchronize do
        DebugAgent.instance_variable_get(:@active_requests).size
      end
    end

    def self.all
      DebugAgent.instance_variable_get(:@buffer_lock).synchronize do
        DebugAgent.instance_variable_get(:@request_buffer).dup
      end
    end

    # Registers an in-flight HTTP request and returns the callback to invoke
    # when it completes. The callback removes the request from the in-flight
    # table and records it (record) with its real duration; calling it more
    # than once is a no-op. Thread-safe. Wrap your handlers with it:
    #
    #   finish = DebugAgent.begin_request(request.request_method, request.path, client_ip)
    #   ...
    #   finish.call(status) # status = the response code you are about to write
    def self.begin_request(method, path, client = '')
      started_at = Time.now
      started = monotonic_now
      lock = DebugAgent.instance_variable_get(:@active_lock)
      id = lock.synchronize do
        seq = DebugAgent.instance_variable_get(:@active_seq) + 1
        DebugAgent.instance_variable_set(:@active_seq, seq)
        DebugAgent.instance_variable_get(:@active_requests)[seq] = {
          method: method.to_s, path: Sanitizer.sanitize_string(path.to_s), client: client.to_s,
          started_at: started_at, started: started
        }
        seq
      end
      lambda do |status|
        # delete returns nil once the entry is gone, so a second call is a no-op.
        entry = lock.synchronize { DebugAgent.instance_variable_get(:@active_requests).delete(id) }
        next unless entry

        record(method, path, status, (monotonic_now - started) * 1000.0, client)
      end
    end

    # Snapshot of the in-flight requests (each: method, path, client,
    # started_at (Time), started (monotonic seconds)).
    def self.active
      DebugAgent.instance_variable_get(:@active_lock).synchronize do
        DebugAgent.instance_variable_get(:@active_requests).values.map(&:dup)
      end
    end

    # Reads a numeric tool argument that may arrive under a String or a
    # Symbol key (the engine passes JSON string keys) and as a number or a
    # numeric string. Returns nil when absent or not numeric.
    def self.number_arg(args, key)
      value = args[key] || args[key.to_s]
      case value
      when Numeric then value
      when String then value.strip.match?(/\A-?\d+(\.\d+)?\z/) ? value.to_f : nil
      end
    end

    def self.monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end

  # Registers an in-flight HTTP request and returns the callback to invoke
  # when it completes (see HttpRequestTracker.begin_request).
  def self.begin_request(method, path, client = '')
    HttpRequestTracker.begin_request(method, path, client)
  end

  register_tool('get_recent_requests', 'Get recent HTTP requests from ring buffer') do |limit: 50|
    reqs = HttpRequestTracker.all
    reqs = reqs.last(limit) if limit
    {
      total: HttpRequestTracker.all.size,
      requests: reqs.reverse
    }
  end

  register_tool('get_slow_requests', 'Get slowest HTTP requests sorted by duration',
                threshold_ms: { type: 'number', description: 'Minimum duration in ms', required: false }) do |**args|
    threshold = HttpRequestTracker.number_arg(args, :threshold_ms)
    reqs = HttpRequestTracker.all
    reqs = reqs.select { |r| r[:duration_ms] >= threshold } if threshold
    reqs = reqs.sort_by { |r| -r[:duration_ms] }.first(MAX_SLOW_REQUESTS)
    { count: reqs.size, requests: reqs }
  end

  register_tool('get_active_requests',
                'HTTP requests in flight right now, oldest first, with age; only requests wrapped with ' \
                'DebugAgent.begin_request are tracked. Long-lived entries point at stuck handlers or slow downstream calls',
                limit: { type: 'integer', description: 'Max requests to return (default 20)', required: false },
                min_duration_ms: { type: 'number', description: 'Only requests in flight for at least this long (ms)', required: false }) do |**args|
    limit = (HttpRequestTracker.number_arg(args, :limit) || 20).to_i
    limit = 20 if limit <= 0
    min_ms = HttpRequestTracker.number_arg(args, :min_duration_ms)
    min_ms = 0.0 if min_ms.nil? || min_ms <= 0

    now = HttpRequestTracker.monotonic_now
    active = HttpRequestTracker.active
    entries = []
    oldest = 0.0
    stuck = 0
    active.each do |r|
      age = (now - r[:started]) * 1000.0
      oldest = age if age > oldest
      stuck += 1 if age > ACTIVE_STUCK_MS
      if age >= min_ms
        entries << {
          method: r[:method], path: r[:path], client: r[:client],
          age_ms: age.round(2), started_at: r[:started_at].iso8601
        }
      end
    end
    entries = entries.sort_by { |e| -e[:age_ms] }.first(limit)
    warnings = stuck.positive? ? ["#{stuck} request(s) in flight for more than 30 s"] : []
    {
      total: active.size,
      oldest_age_ms: oldest.round(2),
      requests: entries,
      tracking_hint: 'in-flight tracking needs handlers wrapped with DebugAgent.begin_request',
      warnings: warnings
    }
  end

  register_tool('get_error_requests', 'Get error requests (4xx/5xx)') do
    reqs = HttpRequestTracker.all.select { |r| r[:status] >= 400 }
    {
      count: reqs.size,
      requests: reqs.sort_by { |r| -r[:duration_ms] }
    }
  end

  register_tool('get_request_stats', 'Get HTTP request stats: P50/P95/P99 latency, error rate') do
    reqs = HttpRequestTracker.all
    next({ message: 'No requests recorded yet' }) if reqs.empty?

    durations = reqs.map { |r| r[:duration_ms] }.sort
    n = durations.size
    errors = reqs.count { |r| r[:status] >= 400 }

    {
      total_requests: n,
      error_count: errors,
      error_rate: format('%.1f%%', errors.to_f / n * 100),
      latency_ms: {
        min: durations[0].round(2),
        p50: durations[(n * 0.5).to_i].round(2),
        p95: durations[(n * 0.95).to_i].round(2),
        p99: durations[(n * 0.99).to_i].round(2),
        max: durations[-1].round(2)
      }
    }
  end
end

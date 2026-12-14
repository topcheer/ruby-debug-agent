module DebugAgent
  # Registry of health check blocks. Each block returns a hash with at least
  # a :status key ('UP', 'DOWN', or 'DEGRADED').
  #
  #   DebugAgent.register_health_check(:database) { { status: 'UP' } }
  @health_checks = {}
  HEALTH_CHECK_TIMEOUT_SECONDS = 5.0

  class << self
    attr_reader :health_checks

    def register_health_check(name, &block)
      @health_checks[name.to_s] = block
    end
  end

  register_tool('get_health_status',
                'Run all registered health checks and report status per component: UP, DOWN, or DEGRADED') do
    if health_checks.empty?
      next {
        message: 'No health checks registered. Call DebugAgent.register_health_check(:name) { ... }.',
        overall_status: 'UNKNOWN'
      }
    end

    results = {}
    up = 0
    down = 0
    degraded = 0

    health_checks.each do |check_name, block|
      begin
        result = ToolTimeout.run_io(HEALTH_CHECK_TIMEOUT_SECONDS, label: "health check '#{check_name}'") do
          block.call
        end
        status = result.is_a?(Hash) ? (result[:status] || result['status'] || 'UP').to_s.upcase : 'UP'
        results[check_name] = result.is_a?(Hash) ? result.merge(status: status, latency_ms: nil) : { status: status, latency_ms: nil }

        case status
        when 'UP' then up += 1
        when 'DOWN' then down += 1
        when 'DEGRADED' then degraded += 1
        end
      rescue => e
        results[check_name] = { status: 'DOWN', error: e.message }
        down += 1
      end
    end

    overall = if down > 0
      'DOWN'
    elsif degraded > 0
      'DEGRADED'
    else
      'UP'
    end

    {
      overall_status: overall,
      up: up,
      down: down,
      degraded: degraded,
      total: health_checks.size,
      components: results
    }
  rescue => e
    { error: e.message }
  end

  HEALTH_STATUSES = %w[UP DOWN DEGRADED].freeze

  register_tool('get_health_detail',
                'Deep dive into a specific health check component: runs it up to three times and ' \
                'describes the latest run (status UP/DOWN/DEGRADED, latency, details)',
                component_name: { type: 'string', description: 'Name of the health check component to inspect', required: true }) do |component_name:|
    key = component_name.to_s
    block = health_checks[key]

    unless block
      next {
        name: key,
        status: nil,
        latency_ms: nil,
        details: nil,
        available: health_checks.keys.sort,
        error: if health_checks.empty?
                 'No health checks registered. Call DebugAgent.register_health_check(:name) { ... }.'
               else
                 "No health check registered for '#{key}'. Available: #{health_checks.keys.sort.join(', ')}"
               end,
        timestamp: nil,
        component: key,
        registered_checks: health_checks.keys.sort,
        latest: nil,
        samples: 0,
        latency_ms_summary: nil
      }
    end

    # Run the check up to three times to measure latency; a run that raises ends the series.
    samples = []
    3.times do
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        result = ToolTimeout.run_io(HEALTH_CHECK_TIMEOUT_SECONDS, label: "health check '#{key}'") do
          block.call
        end
        elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0).round(2)
        raw_status = result.is_a?(Hash) ? (result[:status] || result['status'] || 'UP').to_s : 'UP'
        samples << { status: raw_status.upcase, latency_ms: elapsed, detail: result, ran_at: Time.now.utc.iso8601 }
      rescue => e
        elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000.0).round(2)
        samples << { status: 'DOWN', latency_ms: elapsed, error: e.message, ran_at: Time.now.utc.iso8601 }
        break
      end
    end

    latencies = samples.map { |s| s[:latency_ms] }
    latest = samples.last
    detail = latest[:detail]
    details = if latest[:error]
                latest[:error]
              elsif detail.is_a?(Hash)
                detail.reject { |k, _| k.to_s == 'status' }
              else
                detail
              end
    status_text = latest[:status]
    normalized = HEALTH_STATUSES.include?(status_text) ? status_text : nil

    {
      name: key,
      status: normalized,
      latency_ms: latest[:latency_ms],
      details: details,
      available: nil,
      error: nil,
      timestamp: latest[:ran_at],
      component: key,
      registered_checks: health_checks.keys.sort,
      latest: latest,
      samples: samples.size,
      # The latency figures over every run (the tool's earlier latency_ms object).
      latency_ms_summary: {
        min: latencies.min,
        avg: (latencies.sum / latencies.size.to_f).round(2),
        max: latencies.max
      },
      ruby: {
        latency_ms: {
          min: latencies.min,
          avg: (latencies.sum / latencies.size.to_f).round(2),
          max: latencies.max
        },
        status_text: status_text
      }
    }
  rescue => e
    { error: e.message }
  end
end

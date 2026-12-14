require 'time'

module DebugAgent
  # Register connection pools for deep-dive inspection.
  #
  #   DebugAgent.register_pool(:primary, ActiveRecord::Base.connection_pool)
  @registered_pools = {}
  @pool_stats = {}
  @pool_meta_lock = Mutex.new

  class << self
    attr_reader :registered_pools, :pool_stats

    def register_pool(name, pool)
      pool_name = name.to_s
      @registered_pools[pool_name] = pool
      @pool_meta_lock.synchronize do
        @pool_stats[pool_name] ||= {
          acquire_times: [],
          last_checked_at: nil
        }
      end
      pool
    end
  end

  class << self
    private

    def sanitize_pool_value(val)
      case val
      when Float
        val.finite? ? val : nil
      when Hash
        val.transform_values { |v| sanitize_pool_value(v) }
      when Array
        val.map { |v| sanitize_pool_value(v) }
      else
        val
      end
    end

    def ar_pool_stats
      return nil unless defined?(::ActiveRecord::Base)

      begin
        pool = ::ActiveRecord::Base.connection_pool
        stats = {}

        # ActiveRecord::ConnectionPool#stats (Rails 5+)
        if pool.respond_to?(:stats)
          stats = sanitize_pool_value(pool.stats)
        end

        result = {
          size: pool.respond_to?(:size) ? sanitize_pool_value(pool.size) : nil,
          class: pool.class.name,
          stats: stats
        }

        # Try to get more detail via instance variables if available
        if pool.instance_variable_defined?(:@available)
          available = pool.instance_variable_get(:@available)
          if available.respond_to?(:size)
            result[:available_connections] = available.size
          end
        end

        if pool.instance_variable_defined?(:@connections)
          connections = pool.instance_variable_get(:@connections)
          if connections.is_a?(Array)
            result[:total_connections] = connections.size
            result[:connections] = connections.map do |conn|
              conn_info(conn)
            end
          end
        end

        result
      rescue => e
        { error: "ActiveRecord pool inspection failed: #{e.message}" }
      end
    end

    def conn_info(conn)
      info = { object_id: conn.object_id, class: conn.class.name }
      if conn.respond_to?(:active?)
        begin
          info[:active] = conn.active?
        rescue
          nil
        end
      end
      if conn.respond_to?(:in_use?)
        begin
          info[:in_use] = conn.in_use?
        rescue
          nil
        end
      end
      if conn.respond_to?(:seconds_idle)
        begin
          info[:seconds_idle] = conn.seconds_idle
        rescue
          nil
        end end
      info
    rescue
      { object_id: conn&.object_id, class: conn&.class&.name }
    end

    def pool_details_for(name, pool)
      if defined?(::ActiveRecord::ConnectionAdapters::AbstractAdapter) &&
         pool.is_a?(::ActiveRecord::ConnectionAdapters::AbstractAdapter)
        # Direct adapter, not a pool
        return {
          name: name,
          class: pool.class.name,
          type: 'adapter',
          active: (pool.active? if pool.respond_to?(:active?)),
          in_use: (pool.in_use? if pool.respond_to?(:in_use?)),
          seconds_idle: (pool.seconds_idle if pool.respond_to?(:seconds_idle))
        }
      end

      # ActiveRecord ConnectionPool
      if pool.respond_to?(:stats) || pool.respond_to?(:size)
        stats = {}
        stats[:size] = sanitize_pool_value(pool.size) if pool.respond_to?(:size)
        stats[:stats] = sanitize_pool_value(pool.stats) if pool.respond_to?(:stats)

        if pool.instance_variable_defined?(:@connections)
          conns = pool.instance_variable_get(:@connections)
          if conns.is_a?(Array)
            stats[:total_connections] = conns.size
            stats[:connections] = conns.map { |c| conn_info(c) }
            stats[:busy_connections] = conns.count { |c| c.respond_to?(:in_use?) ? c.in_use? : false }
            stats[:idle_connections] = conns.count { |c| c.respond_to?(:in_use?) ? !c.in_use? : true }
            stats[:dead_connections] = conns.count do |c|
              c.respond_to?(:active?) ? !c.active? : false
            rescue
              true
            end
          end
        end

        return { name: name, class: pool.class.name, type: 'active_record_pool' }.merge(stats)
      end

      # Custom pool — best-effort introspection
      info = { name: name, class: pool.class.name, type: 'custom' }
      %i[size available busy idle dead count total active checkout checkin].each do |m|
        if pool.respond_to?(m)
          begin
            val = sanitize_pool_value(pool.public_send(m))
            info[m] = val unless val.nil?
          rescue
            nil
          end
        end
      end
      info
    end
  end

  register_tool('get_pool_details',
                'Connection pool deep dive: size, busy, dead, idle connections. ' \
                'Auto-detects ActiveRecord::Base.connection_pool or uses registered pools') do
    pools = []

    # Registered pools
    registered_pools.each do |name, pool|
      pools << pool_details_for(name, pool)
    end

    # Auto-detect ActiveRecord pool if not already registered
    if defined?(::ActiveRecord::Base) && registered_pools.none? { |_, p| p == ::ActiveRecord::Base.connection_pool rescue false }
      begin
        ar = ar_pool_stats
        if ar && !ar[:error]
          pools << ar.merge(name: 'active_record_default', source: 'auto_detected')
        end
      rescue
        nil
      end
    end

    if pools.empty?
      next {
        error: 'No connection pools available. Load ActiveRecord or register a pool ' \
          'with DebugAgent.register_pool(:name, pool).'
      }
    end

    {
      total_pools: pools.size,
      pools: pools
    }
  rescue => e
    { error: e.message }
  end

  # Connection-pool counters as the contract names them (M8 detect_pool_leaks):
  # total, idle, active, waiting, max. From ActiveRecord's pool.stats when the
  # pool has it, from #size otherwise; unknown figures stay null.
  def self.pool_counters(pool)
    raw = pool.respond_to?(:stats) ? sanitize_pool_value(pool.stats) : nil
    raw = {} unless raw.is_a?(Hash)
    size = pool.respond_to?(:size) ? sanitize_pool_value(pool.size) : raw[:size]
    return nil if size.nil? && raw.empty?

    {
      total: size,
      idle: raw[:idle],
      active: raw[:busy],
      waiting: raw[:waiting],
      max: size
    }
  end

  DEFAULT_LEAK_THRESHOLD_SECONDS = 30.0

  register_tool('detect_pool_leaks',
                'Heuristic connection pool leak detection: flags connections checked out ' \
                'longer than threshold_seconds (default 30)',
                pool_name: { type: 'string', description: 'Only this registered pool (omitted: every pool, plus the ActiveRecord pool when loaded)', required: false },
                threshold_seconds: { type: 'number', description: 'How long a connection may be checked out before it counts as long held (default 30)', required: false }) do |pool_name: nil, threshold_seconds: DEFAULT_LEAK_THRESHOLD_SECONDS|
    threshold = threshold_seconds.to_f
    threshold = DEFAULT_LEAK_THRESHOLD_SECONDS unless threshold.finite? && threshold.positive?

    all_pools = registered_pools.dup
    if pool_name
      all_pools = all_pools.select { |name, _| name == pool_name.to_s }
    elsif defined?(::ActiveRecord::Base)
      # Auto-detect ActiveRecord pool
      begin
        all_pools['active_record_default'] = ::ActiveRecord::Base.connection_pool
      rescue
        nil
      end
    end

    leaks = []
    checked_out = []

    all_pools.each do |name, pool|
      pool_info = { name: name, connections: [], leak_count: 0 }

      # ActiveRecord ConnectionPool — access connections via instance variable
      if pool.instance_variable_defined?(:@connections)
        conns = pool.instance_variable_get(:@connections)
        if conns.is_a?(Array)
          conns.each do |conn|
            conn_data = conn_info(conn)

            # Check if connection has been checked out for too long
            if conn.respond_to?(:in_use?) && conn.in_use?
              idle_secs = (conn.respond_to?(:seconds_idle) ? conn.seconds_idle : nil)
              conn_data[:status] = 'checked_out'
              conn_data[:idle_seconds] = idle_secs
              checked_out << { pool: name }.merge(conn_data)

              if idle_secs && idle_secs > threshold
                conn_data[:leak_suspect] = true
                conn_data[:leak_reason] = "Checked out for #{idle_secs}s (threshold: #{threshold}s)"
                pool_info[:leak_count] += 1
              end
            end

            pool_info[:connections] << conn_data
          end
        end
      end

      # The contract's per-pool keys (M8): what was found, how bad, and the counters.
      leak_count = pool_info[:leak_count]
      long_held = pool_info[:connections].select { |c| c[:leak_suspect] }
                                      .map { |c| { held_seconds: c[:idle_seconds], thread: nil } }
      issues = []
      if leak_count.positive?
        longest = long_held.map { |c| c[:held_seconds] }.compact.max
        issues << {
          type: 'long_held_connection',
          severity: leak_count > 1 ? 'high' : 'elevated',
          message: "#{leak_count} connection(s) checked out for " \
                   "#{longest ? "up to #{ToolTimeout.format_timeout_seconds(longest)}s " : "more than #{ToolTimeout.format_timeout_seconds(threshold)}s "}" \
                   "(threshold #{ToolTimeout.format_timeout_seconds(threshold)}s): a checkout without release or an unclosed transaction"
        }
      end
      in_use = pool_info[:connections].count { |c| c[:status] == 'checked_out' }
      risk = if leak_count.positive?
               'high'
             elsif in_use.positive?
               'low'
             else
               'none'
             end
      pool_info[:leak_detected] = leak_count.positive?
      pool_info[:risk_level] = risk
      pool_info[:issues] = issues
      pool_info[:long_held_connections] = long_held
      pool_info[:stats] = DebugAgent.pool_counters(pool)

      leaks << pool_info
    end

    total_leaks = leaks.sum { |p| p[:leak_count] }

    message =
      if all_pools.empty?
        if pool_name
          "No pool registered under '#{pool_name}'. Register one with DebugAgent.register_pool(:name, pool)."
        else
          'No connection pools to inspect. Load ActiveRecord or register a pool ' \
          'with DebugAgent.register_pool(:name, pool).'
        end
      end

    {
      leak_detected: total_leaks.positive?,
      threshold_seconds: threshold,
      pools: leaks,
      message: message,
      total_leak_suspects: total_leaks,
      pools_inspected: leaks.size,
      checked_out_connections: checked_out.size,
      recommendation: if total_leaks > 0
                        "#{total_leaks} potential connection leak(s) detected. " \
                          "Check for missing connection.release or unclosed transactions."
                      elsif checked_out.any?
                        "#{checked_out.size} connection(s) checked out but within normal threshold."
                      else
                        'No connection leaks detected.'
                      end
    }
  rescue => e
    { error: e.message }
  end

  register_tool('get_pool_wait_stats',
                'Connection pool acquisition wait time statistics: threads waiting now per pool, ' \
                'plus the pool counters (checkout wait durations are not measured on Ruby)',
                pool_name: { type: 'string', description: 'Only this registered pool (omitted: every pool, plus the ActiveRecord pool when loaded)', required: false }) do |pool_name: nil|
    all_pools = registered_pools.dup
    if pool_name
      all_pools = all_pools.select { |name, _| name == pool_name.to_s }
    elsif defined?(::ActiveRecord::Base)
      # Auto-detect ActiveRecord pool
      begin
        all_pools['active_record_default'] = ::ActiveRecord::Base.connection_pool
      rescue
        nil
      end
    end

    pool_stats = all_pools.map do |name, pool|
      stats = { name: name, class: pool.class.name }

      # ActiveRecord connection pool metrics
      if pool.respond_to?(:stats)
        begin
          raw = sanitize_pool_value(pool.stats)
          stats[:raw_stats] = raw
          stats[:size] = raw[:size] if raw.is_a?(Hash) && raw.key?(:size)
          stats[:busy] = raw[:busy] if raw.is_a?(Hash) && raw[:busy]
          stats[:dead] = raw[:dead] if raw.is_a?(Hash) && raw[:dead]
          stats[:idle] = raw[:idle] if raw.is_a?(Hash) && raw[:idle]
          stats[:waiting] = raw[:waiting] if raw.is_a?(Hash) && raw[:waiting]
        rescue
          nil
        end
      end

      # Size info
      stats[:pool_size] = sanitize_pool_value(pool.size) if pool.respond_to?(:size)

      # Count threads waiting (approximate: scan for threads blocked on connection checkout)
      waiting_threads = Thread.list.select do |t|
        next false unless t.alive? && t.status == 'sleep'
        bt = begin
          t.backtrace || []
        rescue
          []
        end
        bt.any? { |line| line =~ /connection_pool|with_connection|checkout|acquire/i }
      end
      stats[:threads_waiting_for_connection] = waiting_threads.size
      stats[:waiting_thread_ids] = waiting_threads.map(&:object_id)

      # The contract's figures (M8): Ruby measures no checkout wait durations, so
      # the wait-time keys are null and say so rather than making a number up.
      stats[:sample_count] = 0
      stats[:wait_count] = nil
      stats[:avg_wait_ms] = nil
      stats[:min_wait_ms] = nil
      stats[:max_wait_ms] = nil
      stats[:p95_wait_ms] = nil
      stats[:timeout_count] = nil
      stats[:threads_waiting] = waiting_threads.size
      stats[:estimated] = false
      stats[:message] = 'Checkout wait durations are not measured on Ruby: ' \
                        'ActiveRecord reports the threads waiting now, not how long a checkout took.'
      stats
    end

    message =
      if all_pools.empty?
        if pool_name
          "No pool registered under '#{pool_name}'. Register one with DebugAgent.register_pool(:name, pool)."
        else
          'No connection pools to inspect. Load ActiveRecord or register a pool ' \
          'with DebugAgent.register_pool(:name, pool).'
        end
      end

    {
      pool_count: pool_stats.size,
      pools: pool_stats,
      message: message,
      total_pools: pool_stats.size,
      total_waiting_threads: pool_stats.sum { |p| p[:threads_waiting_for_connection] || 0 }
    }
  rescue => e
    { error: e.message }
  end
end

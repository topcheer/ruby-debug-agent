module DebugAgent
  # Registry for Redis clients (redis-rb). Applications register their
  # Redis / connection-pool objects so the inspector can introspect them.
  #
  #   DebugAgent.register_redis_client(:cache, Redis.new(url: ENV['REDIS_URL']))
  @redis_clients = {}
  REDIS_IO_TIMEOUT_SECONDS = 10.0
  REDIS_PING_TIMEOUT_SECONDS = 5.0
  MAX_REDIS_LATENCY_SAMPLES = 50

  class << self
    attr_reader :redis_clients

    def register_redis_client(name, client)
      @redis_clients[name.to_s] = client
    end
  end

  # Resolve a registered Redis client. Accepts a bare Redis object or a
  # ConnectionPool (redis-rb ships ConnectionPool support). We yield a
  # usable connection object to the block.
  def self.with_redis(name = nil)
    name, client = if name
      [name.to_s, redis_clients[name.to_s]]
    else
      redis_clients.first
    end

    return [nil, nil] unless client

    [name, client]
  end

  # Yield a usable Redis connection, keeping ConnectionPool checkouts strictly
  # scoped to the block so a connection is never used after it is returned.
  def self.with_redis_connection(client)
    if defined?(::ConnectionPool) && client.is_a?(::ConnectionPool)
      client.with { |conn| yield conn }
    else
      yield client
    end
  end

  register_tool('get_redis_pool_stats',
                'Get Redis connection pool stats: registered clients, pool size, ' \
                'available/in-use connections, host, port, db') do |name: nil|
    return { error: 'Redis is not loaded (redis gem not installed)' } unless defined?(::Redis)
    return { error: 'No Redis clients registered. Call DebugAgent.register_redis_client(:name, client).' } if redis_clients.empty?

    targets = name ? { name.to_s => redis_clients[name.to_s] } : redis_clients
    targets = targets.reject { |_, c| c.nil? }
    return { error: "No Redis client registered under '#{name}'" } if targets.empty?

    stats = targets.map do |client_name, client|
      begin
        info = {}

        # ConnectionPool vs bare Redis
        pool = (defined?(::ConnectionPool) && client.is_a?(::ConnectionPool)) ? client : nil

        # Basic server connection details
        info[:client_name] = client_name
        info[:type] = pool ? 'connection_pool' : 'redis'

        if pool
          # ConnectionPool does not expose live counters publicly; report
          # configured size. Available/in-use are best-effort via instance vars.
          info[:pool_configured_size] = pool.instance_variable_get(:@size)
          info[:pool_available] = pool.instance_variable_get(:@available)&.length
          info[:pool_in_use] = info[:pool_configured_size].to_i - info[:pool_available].to_i
        else
          info[:pool_configured_size] = 1
          info[:pool_available] = 1
          info[:pool_in_use] = 0
        end

        DebugAgent.with_redis_connection(client) do |redis_conn|
          if redis_conn.respond_to?(:connection)
            conn = redis_conn.connection rescue {}
            info[:host] = conn[:host]
            info[:port] = conn[:port]
            info[:db]   = conn[:db]
          end

          # Ping to confirm reachability (bounded by in-tool timeout)
          info[:connected] = begin
            ToolTimeout.run_io(REDIS_PING_TIMEOUT_SECONDS, label: "redis ping (#{client_name})") do
              redis_conn.ping == 'PONG'
            end
          rescue => e
            info[:ping_error] = e.message
            false
          end
        end

        info
      rescue => e
        { client_name: client_name, error: e.message }
      end
    end

    { clients: stats }
  rescue => e
    { error: e.message }
  end

  register_tool('get_redis_info',
                'Execute Redis INFO command and parse key sections ' \
                '(Server, Clients, Memory, Stats, Keyspace)') do |name: nil|
    return { error: 'Redis is not loaded (redis gem not installed)' } unless defined?(::Redis)

    _name, client = DebugAgent.with_redis(name)
    return { error: 'No Redis clients registered. Call DebugAgent.register_redis_client(:name, client).' } unless client

    raw = ToolTimeout.run_io(REDIS_IO_TIMEOUT_SECONDS, label: 'redis info') do
      DebugAgent.with_redis_connection(client, &:info)
    end
    sections = {}

    # Group known INFO keys into sections
    section_keys = {
      'Server'  => %w[redis_version redis_mode os arch_bits tcp_port uptime_in_seconds uptime_in_days],
      'Clients' => %w[connected_clients blocked_clients tracking_clients],
      'Memory'  => %w[used_memory used_memory_human used_memory_peak used_memory_peak_human used_memory_rss mem_fragmentation_ratio maxmemory maxmemory_human],
      'Stats'   => %w[total_connections_received total_commands_processed instantaneous_ops_per_sec keyspace_hits keyspace_misses expired_keys evicted_keys pubsub_channels pubsub_patterns],
      'Persistence' => %w[rdb_last_bgsave_status rdb_changes_since_last_save aof_enabled]
    }

    section_keys.each do |section, keys|
      sections[section] = keys.each_with_object({}) do |k, h|
        h[k] = raw[k] if raw.key?(k)
      end
    end

    # Keyspace section looks like "db0:keys=10,expires=0,avg_ttl=0"
    keyspace = {}
    raw.each do |k, v|
      next unless k =~ /^db\d+$/
      parsed = v.split(',').each_with_object({}) do |pair, h|
        key, val = pair.split('=')
        h[key] = val
      end
      keyspace[k] = parsed
    end
    sections['Keyspace'] = keyspace unless keyspace.empty?

    { sections: sections, raw_keys: raw.size }
  rescue => e
    { error: e.message }
  end

  register_tool('get_redis_latency',
                'Measure Redis PING latency over 10 samples (min/avg/max in ms)') do |name: nil, samples: 10|
    return { error: 'Redis is not loaded (redis gem not installed)' } unless defined?(::Redis)

    _name, client = DebugAgent.with_redis(name)
    return { error: 'No Redis clients registered. Call DebugAgent.register_redis_client(:name, client).' } unless client

    samples = ToolTimeout.clamp_int(samples, 1, MAX_REDIS_LATENCY_SAMPLES, 10)

    latencies = []
    ctx = ToolTimeout.current_context
    DebugAgent.with_redis_connection(client) do |redis_conn|
      samples.times do
        break if ctx&.cancelled?

        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        ToolTimeout.run_io(REDIS_PING_TIMEOUT_SECONDS, label: 'redis ping') { redis_conn.ping }
        finish = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        latencies << ((finish - start) * 1000.0)
      end
    end
    next { error: 'Redis latency measurement cancelled before completing any sample' } if latencies.empty?

    {
      samples: latencies.size,
      min_ms: latencies.min.round(3),
      avg_ms: (latencies.sum / latencies.size).round(3),
      max_ms: latencies.max.round(3),
      all_ms: latencies.map { |l| l.round(3) }
    }
  rescue => e
    { error: e.message }
  end

  register_tool('get_redis_db_size',
                'Execute Redis DBSIZE command (number of keys in current db)') do |name: nil|
    return { error: 'Redis is not loaded (redis gem not installed)' } unless defined?(::Redis)

    _name, client = DebugAgent.with_redis(name)
    return { error: 'No Redis clients registered. Call DebugAgent.register_redis_client(:name, client).' } unless client

    db_size = ToolTimeout.run_io(REDIS_IO_TIMEOUT_SECONDS, label: 'redis dbsize') do
      DebugAgent.with_redis_connection(client, &:dbsize)
    end

    {
      db_size: db_size,
      client: _name
    }
  rescue => e
    { error: e.message }
  end
end

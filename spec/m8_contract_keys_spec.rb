require 'spec_helper'

# M8 step 2: the contract keys of docs/design/probes/m8/contracts.json (rule K2:
# same name, same meaning in every port; a key a port cannot supply is null, never
# dropped). Every contracted tool answers with ALL its common keys when it is called
# with default arguments in a process where nothing is registered: empty lists,
# nulls and a `message` that says why there is nothing to report and how to
# register something. Existing keys stay (K4); the tests here pin the contract.
module M8ContractHelpers
  def execute_json(name, args = {})
    JSON.parse(JSON.generate(DebugAgent.registry.execute(name, args.transform_keys(&:to_s))))
  end

  # A fake ActiveRecord-like pool: @connections hold fake adapters that answer
  # in_use? / seconds_idle / active?, and #stats gives the Rails counters.
  def fake_ar_pool(connections, stats: nil, size: connections.size)
    pool = Object.new
    pool.instance_variable_set(:@connections, connections)
    pool.define_singleton_method(:size) { size }
    pool.define_singleton_method(:stats) { stats } if stats
    pool
  end

  def fake_adapter(in_use:, idle_seconds:)
    conn = Object.new
    conn.define_singleton_method(:in_use?) { in_use }
    conn.define_singleton_method(:seconds_idle) { idle_seconds }
    conn.define_singleton_method(:active?) { true }
    conn
  end
end

RSpec.describe 'M8 contract keys: detect_pool_leaks' do
  include M8ContractHelpers

  after { DebugAgent.registered_pools.clear; DebugAgent.pool_stats.clear }

  it 'answers every common key with nothing registered (K2, K10)' do
    res = execute_json('detect_pool_leaks')

    expect(res).to include('leak_detected' => false, 'threshold_seconds' => 30, 'pools' => [])
    expect(res['message']).to include('DebugAgent.register_pool')
    expect(res).to include('total_leak_suspects' => 0, 'pools_inspected' => 0, 'checked_out_connections' => 0)
    expect(res['recommendation']).to be_a(String)
    expect(res).not_to have_key('error')
  end

  it 'lists every checked pool with leak_detected, risk_level, issues, long_held_connections and stats' do
    pool = fake_ar_pool(
      [fake_adapter(in_use: true, idle_seconds: 45), fake_adapter(in_use: false, idle_seconds: 0)],
      stats: { size: 5, busy: 1, dead: 0, idle: 4, waiting: 0 }, size: 5
    )
    DebugAgent.register_pool('primary', pool)

    res = execute_json('detect_pool_leaks')
    entry = res['pools'].find { |p| p['name'] == 'primary' }

    expect(res['leak_detected']).to be true
    expect(res['total_leak_suspects']).to eq(1)
    expect(res['checked_out_connections']).to eq(1)
    expect(entry).to include('leak_detected' => true, 'risk_level' => 'high', 'leak_count' => 1)
    expect(entry['issues']).to include(a_hash_including('type' => 'long_held_connection', 'severity' => a_string_matching(/\A(elevated|high)\z/), 'message' => a_string_matching(/45/)))
    expect(entry['long_held_connections']).to eq([{ 'held_seconds' => 45, 'thread' => nil }])
    expect(entry['stats']).to eq({ 'total' => 5, 'idle' => 4, 'active' => 1, 'waiting' => 0, 'max' => 5 })
    expect(entry['connections']).to be_an(Array)
    expect(res['message']).to be_nil
  end

  it 'takes threshold_seconds and pool_name as parameters' do
    pool = fake_ar_pool([fake_adapter(in_use: true, idle_seconds: 45)])
    DebugAgent.register_pool('primary', pool)
    DebugAgent.register_pool('other', fake_ar_pool([]))

    within = execute_json('detect_pool_leaks', threshold_seconds: 60)
    expect(within['leak_detected']).to be false
    expect(within['threshold_seconds']).to eq(60)
    expect(within['pools'].map { |p| p['risk_level'] }).to eq(%w[low none])

    only = execute_json('detect_pool_leaks', pool_name: 'other')
    expect(only['pools'].map { |p| p['name'] }).to eq(['other'])
    expect(only['pools_inspected']).to eq(1)

    missing = execute_json('detect_pool_leaks', pool_name: 'nope')
    expect(missing['pools']).to eq([])
    expect(missing['message']).to include('nope')

    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'detect_pool_leaks' }['function']['parameters']
    expect(schema['properties'].keys).to eq(%w[pool_name threshold_seconds])
    expect(schema['required']).to eq([])
  end
end

RSpec.describe 'M8 contract keys: get_pool_wait_stats' do
  include M8ContractHelpers

  after { DebugAgent.registered_pools.clear; DebugAgent.pool_stats.clear }

  it 'answers every common key with nothing registered (K2, K10)' do
    res = execute_json('get_pool_wait_stats')

    expect(res).to include('pool_count' => 0, 'pools' => [], 'total_pools' => 0, 'total_waiting_threads' => 0)
    expect(res['message']).to include('DebugAgent.register_pool')
    expect(res).not_to have_key('error')
  end

  it 'reports the contract figures per pool next to the existing counters' do
    pool = fake_ar_pool([fake_adapter(in_use: false, idle_seconds: 0)],
                        stats: { size: 5, busy: 0, dead: 0, idle: 5, waiting: 2 }, size: 5)
    DebugAgent.register_pool('primary', pool)

    res = execute_json('get_pool_wait_stats')
    entry = res['pools'].find { |p| p['name'] == 'primary' }

    expect(res['pool_count']).to eq(1)
    expect(entry).to include('sample_count' => 0, 'wait_count' => nil, 'avg_wait_ms' => nil, 'min_wait_ms' => nil,
                             'max_wait_ms' => nil, 'p95_wait_ms' => nil, 'timeout_count' => nil, 'estimated' => false)
    expect(entry['threads_waiting']).to be_a(Integer)
    expect(entry['message']).to include('not measured')
    # the existing counters stay (K4)
    expect(entry).to include('raw_stats', 'pool_size', 'threads_waiting_for_connection', 'waiting_thread_ids', 'class')
    expect(entry['raw_stats']).to include('waiting' => 2)
    expect(res['message']).to be_nil
  end

  it 'takes pool_name as a parameter' do
    DebugAgent.register_pool('primary', fake_ar_pool([]))
    DebugAgent.register_pool('other', fake_ar_pool([]))

    only = execute_json('get_pool_wait_stats', pool_name: 'other')
    expect(only['pools'].map { |p| p['name'] }).to eq(['other'])
    expect(only['pool_count']).to eq(1)

    missing = execute_json('get_pool_wait_stats', pool_name: 'nope')
    expect(missing['pools']).to eq([])
    expect(missing['message']).to include('nope')

    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_pool_wait_stats' }['function']['parameters']
    expect(schema['properties'].keys).to eq(['pool_name'])
    expect(schema['required']).to eq([])
  end
end

RSpec.describe 'M8 contract keys: get_active_sessions' do
  include M8ContractHelpers

  after { DebugAgent.session_stores.clear }

  it 'answers every common key with nothing registered (K2, K10)' do
    res = execute_json('get_active_sessions')

    expect(res).to include('total_sessions' => 0, 'stores' => [], 'session_stores' => [])
    expect(res['message']).to include('DebugAgent.register_session_store')
    expect(JSON.generate(res)).to include('"message"')
  end

  it 'lists every store with active_count and sessions, hashed session ids and RFC 3339 times' do
    created = Time.utc(2026, 12, 14, 12, 0, 0)
    record_class = Struct.new(:session_id, :data, :created_at, :updated_at)
    store = [record_class.new('RAW-SESSION-ID-123', { 'user_id' => 42 }, created, created)]
    DebugAgent.register_session_store(:ar, store)

    res = execute_json('get_active_sessions')
    entry = res['stores'].find { |s| s['name'] == 'ar' }

    expect(res['total_sessions']).to eq(1)
    expect(entry).to include('active_count' => 1, 'error' => nil)
    expect(entry['sessions']).to eq([
      { 'session_id' => 'sha256:' + Digest::SHA256.hexdigest('RAW-SESSION-ID-123')[0, 8],
        'user' => 42, 'created_at' => '2026-12-14T12:00:00Z', 'expires_at' => nil }
    ])
    expect(JSON.generate(res)).not_to include('RAW-SESSION-ID-123')
    expect(res['message']).to be_nil
    # the platform key stays (K4)
    expect(res['session_stores'].first).to include('name' => 'ar', 'session_count' => 1)
  end

  it 'takes store_name as a parameter next to the existing name' do
    DebugAgent.register_session_store(:one, Object.new)
    DebugAgent.register_session_store(:two, Object.new)

    expect(execute_json('get_active_sessions', store_name: 'two')['stores'].map { |s| s['name'] }).to eq(['two'])
    expect(execute_json('get_active_sessions', name: 'one')['stores'].map { |s| s['name'] }).to eq(['one'])
    missing = execute_json('get_active_sessions', store_name: 'nope')
    expect(missing['stores']).to eq([])
    expect(missing['message']).to include('nope')

    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_active_sessions' }['function']['parameters']
    expect(schema['properties'].keys).to eq(%w[name store_name])
    expect(schema['required']).to eq([])
  end
end

RSpec.describe 'M8 contract keys: get_cors_config' do
  include M8ContractHelpers

  after { DebugAgent.app = nil }

  it 'answers every common key with no host CORS configuration, describing the agent policy' do
    DebugAgent.app = nil

    with_env({}) do
      res = execute_json('get_cors_config')
      expect(res).to include('detected' => false, 'source' => 'debug-agent', 'origins' => ['*'], 'allow_all_origins' => true,
                             'methods' => %w[GET POST OPTIONS], 'expose_headers' => [], 'allow_credentials' => false,
                             'max_age' => nil, 'cors_enabled' => false, 'rules' => [])
      expect(res['headers']).to include('Authorization', 'Content-Type', 'X-API-Key')
      expect(res['message']).to include('DEBUG_AGENT_CORS_ORIGIN')
    end
  end

  it 'reports the agent policy as closed when an API key is set with the wildcard origin' do
    DebugAgent.app = nil

    with_env('DEBUG_AGENT_API_KEY' => 'secret') do
      res = execute_json('get_cors_config')
      expect(res['origins']).to eq([])
      expect(res['allow_all_origins']).to be false
      expect(res['message']).to match(/same-origin|wildcard/i)
    end
  end

  it 'reads origins, methods, headers, expose_headers, credentials and max_age from a Rack::Cors rule' do
    cors_opts = { origins: 'https://example.com', methods: %i[get post], headers: :any,
                  expose_headers: ['X-Request-Id'], credentials: true, max_age: 3600 }
    cors_class = Class.new do
      def self.name
        'Rack::Cors'
      end
    end
    fake_app = Object.new
    fake_app.define_singleton_method(:middleware) { [[cors_class, cors_opts]] }
    DebugAgent.app = fake_app

    res = execute_json('get_cors_config')

    expect(res).to include('detected' => true, 'source' => 'Rack::Cors', 'origins' => ['https://example.com'],
                           'allow_all_origins' => false, 'methods' => %w[GET POST], 'headers' => ['*'],
                           'expose_headers' => ['X-Request-Id'], 'allow_credentials' => true, 'max_age' => 3600,
                           'cors_enabled' => true, 'message' => nil)
    expect(res['rules']).to include(a_hash_including('middleware' => 'Rack::Cors'))
    expect { JSON.generate(res) }.not_to raise_error
  end
end

RSpec.describe 'M8 contract keys: get_redis_latency' do
  include M8ContractHelpers

  def fake_redis(fail_every: nil)
    count = 0
    client = Object.new
    client.define_singleton_method(:ping) do
      count += 1
      raise 'connection refused' if fail_every && (count % fail_every).zero?

      sleep(0.002)
      'PONG'
    end
    client
  end

  after { DebugAgent.redis_clients.clear }

  it 'answers every common key with nothing registered (K2, K10)' do
    stub_const('Redis', Class.new)

    res = execute_json('get_redis_latency')

    expect(res).to include('client_count' => 0, 'clients' => [], 'samples' => nil, 'min_ms' => nil, 'avg_ms' => nil, 'max_ms' => nil, 'all_ms' => nil)
    expect(res['message']).to include('DebugAgent.register_redis_client')
  end

  it 'measures every registered client and keeps the single-client keys for the first one' do
    stub_const('Redis', Class.new)
    DebugAgent.register_redis_client(:cache, fake_redis)
    DebugAgent.register_redis_client(:queue, fake_redis(fail_every: 2))

    res = execute_json('get_redis_latency', samples: 4)
    cache = res['clients'].find { |c| c['name'] == 'cache' }
    queue = res['clients'].find { |c| c['name'] == 'queue' }

    expect(res).to include('client_count' => 2, 'message' => nil, 'samples' => 4)
    expect(cache).to include('samples' => 4, 'successful_pings' => 4, 'failed_pings' => 0, 'error' => nil, 'budget_exceeded' => false)
    expect(cache).to include('min_ms', 'avg_ms', 'max_ms', 'all_ms')
    expect(cache['avg_ms']).to be_a(Float)
    expect(queue).to include('samples' => 2, 'successful_pings' => 2, 'failed_pings' => 2, 'error' => 'connection refused')
    # the keys the tool always answered for one client stay, for the first measured client
    expect(res['all_ms']).to eq(cache['all_ms'])
    expect(res['name']).to eq('cache')
  end

  it 'takes client_name next to name, and clamps samples' do
    stub_const('Redis', Class.new)
    DebugAgent.register_redis_client(:one, fake_redis)
    DebugAgent.register_redis_client(:two, fake_redis)

    expect(execute_json('get_redis_latency', client_name: 'two')['clients'].map { |c| c['name'] }).to eq(['two'])
    expect(execute_json('get_redis_latency', name: 'one')['clients'].map { |c| c['name'] }).to eq(['one'])
    missing = execute_json('get_redis_latency', client_name: 'nope')
    expect(missing['clients']).to eq([])
    expect(missing['message']).to include('nope')
    expect(execute_json('get_redis_latency', samples: 500)['samples']).to eq(50)

    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_redis_latency' }['function']['parameters']
    expect(schema['properties'].keys.sort).to eq(%w[client_name name samples])
    expect(schema['required']).to eq([])
  end
end

RSpec.describe 'M8 contract keys: get_job_history' do
  include M8ContractHelpers

  def history_state
    DebugAgent.instance_variable_get(:@job_history)
  end

  around do |example|
    saved = history_state.dup
    history_state.clear
    example.run
  ensure
    history_state.replace(saved)
  end

  it 'answers every common key with nothing recorded (K2, K10)' do
    res = execute_json('get_job_history')

    expect(res).to include('job_count' => 0, 'jobs' => [], 'available' => nil, 'total' => 0)
    expect(res['message']).to include('DebugAgent.record_job_execution')
  end

  it 'reports every job with its runs, averages, last run and newest-first history' do
    DebugAgent.record_job_execution('mailer', 12.5)
    DebugAgent.record_job_execution('mailer', 7.5, success: false, error: 'boom')
    DebugAgent.record_job_execution('cleanup', 3.0)

    res = execute_json('get_job_history', limit: 1)
    mailer = res['jobs'].find { |j| j['job_name'] == 'mailer' }

    expect(res).to include('job_count' => 2, 'available' => nil, 'message' => nil)
    expect(mailer).to include('total_runs' => 2, 'successful' => 1, 'failed' => 1, 'avg_duration_ms' => 10.0,
                              'last_status' => 'failed', 'last_error' => 'boom', 'job' => 'mailer')
    expect(mailer['last_run']).to match(/\A\d{4}-\d{2}-\d{2}T/)
    expect(mailer['history']).to eq([{ 'started_at' => mailer['last_run'], 'duration_ms' => 7.5, 'status' => 'failed', 'error' => 'boom' }])
  end

  it 'takes job_name and limit, and names the recorded jobs for an unknown one' do
    DebugAgent.record_job_execution('mailer', 1.0)

    only = execute_json('get_job_history', job_name: 'mailer')
    expect(only['jobs'].map { |j| j['job_name'] }).to eq(['mailer'])
    expect(only).to include('job_count' => 1, 'job' => 'mailer', 'total' => 1)

    missing = execute_json('get_job_history', job_name: 'nope')
    expect(missing['jobs']).to eq([])
    expect(missing['available']).to eq(['mailer'])
    expect(missing['message']).to include('nope')

    3.times { |i| DebugAgent.record_job_execution('many', i.to_f) }
    expect(execute_json('get_job_history', job_name: 'many', limit: 2)['jobs'].first['history'].size).to eq(2)
    expect(execute_json('get_job_history', job_name: 'many', limit: 10_000)['jobs'].first['history'].size).to eq(3)

    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_job_history' }['function']['parameters']
    expect(schema['properties'].keys).to eq(%w[job_name limit])
    expect(schema['required']).to eq([])
  end
end

RSpec.describe 'M8 contract keys: get_health_detail' do
  include M8ContractHelpers

  after { DebugAgent.health_checks.clear }

  it 'answers every common key for an unknown component with nothing registered (sample_args, K10)' do
    res = execute_json('get_health_detail', component_name: 'm8-no-such-check')

    expect(res).to include('name' => 'm8-no-such-check', 'status' => nil, 'latency_ms' => nil, 'details' => nil,
                           'available' => [], 'timestamp' => nil, 'component' => 'm8-no-such-check', 'samples' => 0)
    expect(res['error']).to include('DebugAgent.register_health_check')
    expect(res).not_to have_key('ruby')
  end

  it 'describes the latest of up to three runs of a registered check' do
    DebugAgent.register_health_check(:database) { { status: 'up', latency_ms: 3, pool: 5 } }
    DebugAgent.register_health_check(:cache) { { status: 'healthy' } }

    res = execute_json('get_health_detail', component_name: 'database')

    expect(res).to include('name' => 'database', 'status' => 'UP', 'available' => nil, 'error' => nil, 'component' => 'database', 'samples' => 3)
    expect(res['latency_ms']).to be_a(Float)
    expect(res['details']).to include('pool' => 5)
    expect(res['timestamp']).to match(/\A\d{4}-\d{2}-\d{2}T.*Z\z/)
    expect(res['latest']).to include('status' => 'UP')
    expect(res['ruby']['latency_ms']).to include('min', 'avg', 'max')

    text = execute_json('get_health_detail', component_name: 'cache')
    expect(text).to include('status' => nil)
    expect(text['ruby']['status_text']).to eq('HEALTHY')

    missing = execute_json('get_health_detail', component_name: 'nope')
    expect(missing['available']).to eq(%w[cache database])
    expect(missing['error']).to include('nope')
  end

  it 'reports a check that raises as DOWN with the message in details' do
    DebugAgent.register_health_check(:broken) { raise 'connection refused' }

    res = execute_json('get_health_detail', component_name: 'broken')

    expect(res).to include('status' => 'DOWN', 'error' => nil)
    expect(res['details']).to eq('connection refused')
    expect(res['samples']).to eq(1)
  end
end

RSpec.describe 'M8 contract keys: get_config_sources' do
  include M8ContractHelpers

  around do |example|
    saved = DebugAgent.registered_configs.dup
    DebugAgent.registered_configs.clear
    example.run
  ensure
    DebugAgent.registered_configs.replace(saved)
  end

  it 'answers every common key with nothing registered (K2, K10)' do
    res = execute_json('get_config_sources')

    expect(res).to include('count' => 0, 'configs' => {}, 'config_name' => nil, 'total_sources' => 0, 'granularity' => 'configuration')
    expect(res['message']).to include('DebugAgent.register_config')
    expect(res['hint']).to be_a(String)
    expect(res).to include('registered_config_sources', 'env_var_count', 'summary')
  end

  it 'repeats the source of a configuration for every one of its keys' do
    DebugAgent.register_config(:app, { 'name' => 'demo', 'port' => 4567 }, source: 'file')
    DebugAgent.register_config(:feature, { flag: true }, source: 'env')

    res = execute_json('get_config_sources')

    expect(res).to include('count' => 2, 'config_name' => nil, 'message' => nil, 'total_sources' => 2)
    expect(res['configs']).to eq('app' => { 'name' => 'file', 'port' => 'file' }, 'feature' => { 'flag' => 'env' })
    expect(res['summary']).to include('file' => 1, 'env' => 1)
    expect(res['registered_config_sources'].map { |s| s['name'] }).to eq(%w[app feature])
  end

  it 'takes config_name and names the registered configurations for an unknown one' do
    DebugAgent.register_config(:app, { 'name' => 'demo' }, source: 'file')

    only = execute_json('get_config_sources', config_name: 'app')
    expect(only).to include('count' => 1, 'config_name' => 'app')
    expect(only['configs'].keys).to eq(['app'])

    missing = execute_json('get_config_sources', config_name: 'nope')
    expect(missing).to include('count' => 0, 'configs' => {}, 'config_name' => 'nope')
    expect(missing['message']).to include('nope')

    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_config_sources' }['function']['parameters']
    expect(schema['properties'].keys).to eq(['config_name'])
    expect(schema['required']).to eq([])
  end
end

RSpec.describe 'M8 contract keys: get_routes' do
  include M8ContractHelpers

  after { DebugAgent.app = nil }

  it 'answers every common key with no application (K2, K10)' do
    DebugAgent.app = nil
    hide_const('Rails') if defined?(Rails)

    res = execute_json('get_routes')

    expect(res).to include('framework' => nil, 'route_count' => 0, 'routes' => [], 'total' => 0)
    expect(res['message']).to match(/No application registered/)
  end

  it 'lists Sinatra routes with framework, path, methods and a null name, keeping the old keys' do
    app_class = Class.new do
      def self.routes
        { get: [['/users/:id', 'app.rb', 10]], post: [['/users', 'app.rb', 11]] }
      end
    end
    DebugAgent.app = app_class

    res = execute_json('get_routes')

    expect(res).to include('framework' => 'sinatra', 'route_count' => 2, 'total' => 2, 'message' => nil)
    get = res['routes'].find { |r| r['methods'] == %w[GET] }
    expect(get).to include('framework' => 'sinatra', 'path' => '/users/:id', 'methods' => %w[GET], 'name' => nil,
                           'method' => 'GET', 'pattern' => '/users/:id', 'file' => 'app.rb', 'line' => 10)

    only = execute_json('get_routes', framework: 'rails')
    expect(only).to include('framework' => nil, 'route_count' => 0, 'routes' => [])
    expect(only['message']).to include('rails')
  end

  it 'takes framework as a parameter' do
    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_routes' }['function']['parameters']
    expect(schema['properties'].keys).to eq(['framework'])
    expect(schema['required']).to eq([])
  end
end

RSpec.describe 'M8 contract keys: get_thread_summary' do
  include M8ContractHelpers

  it 'answers every common key and sums the state counts to the total' do
    res = execute_json('get_thread_summary')

    expect(res).to include('threads_truncated' => 0, 'daemon_threads' => nil, 'peak_threads' => nil)
    expect(res['total_threads']).to eq(res['threads'].size)
    expect(res['thread_states'].values.sum).to eq(res['total_threads'])
    expect(res['threads']).to all(include('name', 'id', 'state', 'daemon', 'alive', 'status'))
    expect(res['threads'].first).to include('daemon' => nil)
    expect(res['threads'].first['id']).to be_a(Integer)
  end

  it 'lists at most 100 threads and counts the rest as truncated' do
    spawned = Array.new(105) { Thread.new { sleep 30 } }
    begin
      res = execute_json('get_thread_summary')
      expect(res['threads'].size).to eq(100)
      expect(res['threads_truncated']).to eq(res['total_threads'] - 100)
      expect(res['threads_truncated']).to be > 0
      expect(res['thread_states'].values.sum).to eq(res['total_threads'])
      expect(res['threads']).to be_all { |t| t['status'] == t['state'] }
    ensure
      spawned.each(&:kill)
      spawned.each(&:join)
    end
  end
end

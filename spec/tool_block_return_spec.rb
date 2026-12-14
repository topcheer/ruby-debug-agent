# Contract part A3: tool bodies may use `return` (dependency-missing branches),
# required parameters are validated before the call, get_endpoint_coverage no
# longer references an undefined local, and get_gc_stats is registered once.
require 'spec_helper'

RSpec.describe 'tool blocks through the registry (return, required params)' do
  def error_of(result)
    result.is_a?(Hash) ? (result[:error] || result['error']) : nil
  end

  # Tool => the helpful hash returned when the dependency is missing. Each of
  # these raised LocalJumpError "unexpected return" with {} arguments before
  # register_tool turned blocks into methods.
  DEPENDENCY_MISSING = {
    'get_routes' => { total: 0, routes: [], message: 'No application registered with DebugAgent. Ensure the middleware is properly installed.' },
    'get_middleware_stack' => { total: 0, middleware: [], message: 'No application registered with DebugAgent.' },
    'get_puma_stats' => { error: 'Puma is not loaded (puma gem not installed)' },
    'get_redis_pool_stats' => { error: 'Redis is not loaded (redis gem not installed)' },
    'get_redis_info' => { error: 'Redis is not loaded (redis gem not installed)' },
    'get_redis_latency' => { error: 'Redis is not loaded (redis gem not installed)' },
    'get_redis_db_size' => { error: 'Redis is not loaded (redis gem not installed)' },
    'get_rails_routes' => { error: 'Rails is not loaded (Rails::Application not found)' },
    'get_rails_models' => { error: 'ActiveRecord is not loaded (ActiveRecord::Base not found)' },
    'get_rails_schema' => { error: 'ActiveRecord is not loaded (ActiveRecord::Base not found)' },
    'get_sidekiq_queues' => { error: 'Sidekiq is not loaded (sidekiq gem not installed)' },
    'get_sidekiq_workers' => { error: 'Sidekiq is not loaded (sidekiq gem not installed)' },
    'get_sidekiq_retries' => { error: 'Sidekiq is not loaded (sidekiq gem not installed)' }
  }.freeze

  DEPENDENCY_LOADED = {
    'get_puma_stats' => -> { defined?(::Puma) },
    'get_redis_pool_stats' => -> { defined?(::Redis) },
    'get_redis_info' => -> { defined?(::Redis) },
    'get_redis_latency' => -> { defined?(::Redis) },
    'get_redis_db_size' => -> { defined?(::Redis) },
    'get_rails_routes' => -> { defined?(::Rails) && defined?(::ActionDispatch) },
    'get_rails_models' => -> { defined?(::ActiveRecord) },
    'get_rails_schema' => -> { defined?(::ActiveRecord) },
    'get_sidekiq_queues' => -> { defined?(::Sidekiq) },
    'get_sidekiq_workers' => -> { defined?(::Sidekiq) },
    'get_sidekiq_retries' => -> { defined?(::Sidekiq) }
  }.freeze

  around do |example|
    saved_app = DebugAgent.app
    DebugAgent.app = nil
    example.run
  ensure
    DebugAgent.app = saved_app
  end

  it 'returns the helpful hash on every former LocalJumpError branch' do
    DEPENDENCY_MISSING.each do |name, expected|
      result = DebugAgent.registry.execute(name, {})
      expect(result).to include(expected), "#{name} returned #{result.inspect}"
      expect(error_of(result).to_s).not_to include('unexpected return')
    end
  end

  it 'keeps working when the dependency is present (no "unexpected return" either way)' do
    DEPENDENCY_LOADED.each do |name, loaded|
      next unless loaded.call

      result = DebugAgent.registry.execute(name, {})
      expect(error_of(result).to_s).not_to include('unexpected return')
    end
  end

  it 'answers get_fiber_info without an error (Fiber.list branch or live list)' do
    result = DebugAgent.registry.execute('get_fiber_info', {})
    expect(result).to have_key(:supported)
    expect(result).not_to have_key(:error)
  end

  it 'lets a tool block use return and next, keep keyword defaults and rely on self being DebugAgent' do
    name = 'spec_block_return'
    begin
      DebugAgent.register_tool(name, 'temp', flag: { type: 'boolean', required: false }) do |flag: nil|
        # `registry` is a DebugAgent module method: it only resolves when the
        # block still runs with self == DebugAgent.
        return { early: true, tools: registry.names.length } if flag

        next { late: true } unless flag

        { unreachable: true }
      end
      result = DebugAgent.registry.execute(name, { 'flag' => true })
      expect(result).to eq(early: true, tools: DebugAgent.registry.names.length)
      expect(result[:tools]).to be > 0
      expect(DebugAgent.registry.execute(name, {})).to eq(late: true)
    ensure
      DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(name)
    end
  end

  describe 'required parameters' do
    it 'reports every declared required parameter the caller omitted, before calling the tool' do
      expectations = {
        'get_metric_value' => 'name is required',
        'get_health_detail' => 'component_name is required',
        'evaluate_flag' => 'flag_name is required',
        'test_endpoint' => 'method, path are required',
        'batch_test_endpoints' => 'tests is required',
        'compare_snapshots' => 'snapshot_a, snapshot_b are required',
        'compare_heap_snapshots' => 'snapshot_a, snapshot_b are required'
      }
      expectations.each do |name, message|
        expect(DebugAgent.registry.execute(name, {})).to eq(error: message)
        expect(DebugAgent.registry.execute(name, nil)).to eq(error: message)
      end
    end

    it 'accepts String keys, optional parameters and explicit false values' do
      registry = DebugAgent::ToolRegistry.new
      registry.register(DebugAgent.register_tool('spec_required', 'temp',
                                                name: { type: 'string' },
                                                mode: { type: 'string', required: false },
                                                flag: { type: 'boolean' }) do |name:, mode: nil, flag:|
        { name: name, mode: mode, flag: flag }
      end)
      expect(registry.execute('spec_required', { 'name' => 'x', 'flag' => false })).to eq(name: 'x', mode: nil, flag: false)
      expect(registry.execute('spec_required', { 'name' => 'x', 'mode' => 'm', 'flag' => true })).to eq(name: 'x', mode: 'm', flag: true)
      expect(registry.execute('spec_required', { 'name' => 'x' })).to eq(error: 'flag is required')
      expect(registry.execute('spec_required', { 'flag' => true })).to eq(error: 'name is required')
      # A present key is passed through untouched: the tool's own validation stays in charge.
      expect(registry.execute('spec_required', { 'name' => nil, 'flag' => true })).to eq(name: nil, mode: nil, flag: true)
      expect(registry.execute('spec_required', { name: 'y', flag: 1 })).to eq(name: 'y', mode: nil, flag: 1)
    ensure
      DebugAgent::REGISTRY.instance_variable_get(:@tools).delete('spec_required')
    end

    it 'validates mutating tools too once they are enabled' do
      DebugAgent.set_allow_mutating_tools(true)
      expect(DebugAgent.registry.execute('set_log_level', {})).to eq(error: 'logger_name, level are required')
    end

    it 'does not change tools that only take optional parameters' do
      expect(DebugAgent.registry.execute('get_recent_requests', {})).not_to have_key(:error)
      expect(DebugAgent.registry.execute('get_gc_stats', {})).to have_key(:count)
    end
  end

  describe 'get_endpoint_coverage' do
    it 'runs with {} arguments instead of raising NameError for tested_routes_lock' do
      result = DebugAgent.registry.execute('get_endpoint_coverage', {})
      expect(result).to include(total_routes: 0, covered: 0, uncovered: 0)
      expect(result).to have_key(:recent_tests)
      expect(result).not_to have_key(:error)
    end

    it 'reports recorded tests through the lock-protected snapshot' do
      DebugAgent.record_tested_route('GET', '/spec-coverage', 200, 1.5)
      result = DebugAgent.registry.execute('get_endpoint_coverage', {})
      expect(result[:recent_tests].map { |t| t[:path] }).to include('/spec-coverage')
    ensure
      DebugAgent.reset_tested_routes
    end
  end

  describe 'get_gc_stats' do
    it 'is the inspectors/gc.rb definition (the runtime.rb duplicate is gone)' do
      tool = DebugAgent.registry.get('get_gc_stats')
      expect(tool.func.source_location.first).to end_with('inspectors/gc.rb')
      result = tool.func.call
      expect(result).to include(:total_slots, :heap_allocation_pages, :old_objects)
      # Since M8 the contract's error key is always present: null when nothing failed.
      expect(result[:error]).to be_nil
    end
  end
end

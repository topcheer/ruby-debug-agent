require 'spec_helper'

# M8 step 3: get_yjit_stats, Ruby's platform-specific tool of the plan. It never
# turns YJIT on (a process-wide switch the host decides at start): with YJIT off
# it answers available: false and says how to switch it on; with YJIT on it
# passes every figure of RubyVM::YJIT.runtime_stats through.
RSpec.describe 'M8 step 3: get_yjit_stats' do
  def execute
    JSON.parse(JSON.generate(DebugAgent.registry.execute('get_yjit_stats', {})))
  end

  def fake_yjit(enabled:, stats:)
    Module.new do
      define_singleton_method(:enabled?) { enabled }
      define_singleton_method(:runtime_stats) { |_keys = nil| stats }
    end
  end

  it 'is read-only with no parameters and the default timeout' do
    tool = DebugAgent.registry.get('get_yjit_stats')
    expect(tool.mutating).to be(false)
    expect(tool.timeout_seconds).to be_nil
    expect(DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_yjit_stats' }['function']['parameters']).to include('properties' => {}, 'required' => [])
  end

  it 'answers available false with the way to switch YJIT on when it is off' do
    hide_const('RubyVM::YJIT')
    stub_const('RubyVM::YJIT', fake_yjit(enabled: false, stats: nil))

    res = execute
    expect(res).to include('available' => false, 'enabled' => false, 'stats' => nil, 'ruby_version' => RUBY_VERSION, 'error' => nil)
    expect(res['message']).to include('--yjit')
    expect { JSON.generate(res) }.not_to raise_error
  end

  it 'answers available false when the Ruby has no RubyVM::YJIT at all, without raising' do
    hide_const('RubyVM::YJIT')

    res = execute
    expect(res).to include('available' => false, 'enabled' => false, 'stats' => nil, 'error' => nil)
    expect(res['message']).to include('--yjit')
  end

  it 'passes every runtime_stats figure through when YJIT is on' do
    hide_const('RubyVM::YJIT')
    stats = { inline_code_size: 123, outlined_code_size: 4567, ratio_in_yjit: 0.25,
              code_region_size: '16 KB', uninitialized_calls: Float::NAN, invalidation_count: 3,
              nested: { deep: [1, Float::INFINITY, 'x'] } }
    stub_const('RubyVM::YJIT', fake_yjit(enabled: true, stats: stats))

    res = execute
    expect(res).to include('available' => true, 'enabled' => true, 'message' => nil, 'error' => nil, 'ruby_version' => RUBY_VERSION)
    expect(res['stats'].keys.sort).to eq(stats.keys.map(&:to_s).sort)
    expect(res['stats']).to include('inline_code_size' => 123, 'ratio_in_yjit' => 0.25, 'code_region_size' => '16 KB', 'invalidation_count' => 3)
    # the whole set is passed on, not a selection
    expect(res['stat_count']).to eq(stats.size)
    # non-finite floats cannot be JSON: they become null and are counted
    expect(res['stats']).to include('uninitialized_calls' => nil)
    expect(res['stats']['nested']).to eq('deep' => [1, nil, 'x'])
    expect(res['non_finite_values']).to eq(2)
    expect { JSON.generate(res) }.not_to raise_error
  end

  it 'agrees with the real runtime this process runs on' do
    real_enabled = defined?(::RubyVM::YJIT) && ::RubyVM::YJIT.enabled?
    res = execute

    if real_enabled
      expect(res).to include('available' => true, 'enabled' => true, 'error' => nil)
      expect(res['stats'].keys.sort).to eq(::RubyVM::YJIT.runtime_stats.keys.map(&:to_s).sort)
    else
      expect(res).to include('available' => false, 'enabled' => false, 'stats' => nil, 'error' => nil)
    end
  end
end

require 'spec_helper'

# M8 step 3: the contract get_alloc_profile is an alias of get_object_allocations
# (the tool keeps its name). The common keys come next to the step 2 ones.
# Ruby cannot measure the real bytes of a site without walking the heap with
# memsize_of (heavy), so bytes are an estimate: allocations x slot size, and the
# answer says so.
RSpec.describe 'M8 step 3: get_alloc_profile keys on get_object_allocations' do
  def execute(args = {})
    JSON.parse(JSON.generate(DebugAgent.registry.execute('get_object_allocations', args.transform_keys(&:to_s))))
  end

  class M8Step3Probe
    attr_accessor :payload
  end

  def make_step3_probe
    M8Step3Probe.new
  end

  it 'answers every common key with the default arguments (sites null, message says why)' do
    res = execute(window_seconds: 1)

    expect(res).to include('available' => true, 'window_seconds' => 1, 'sampled' => false, 'sites' => nil, 'error' => nil,
                           'truncated' => false, 'tracer' => nil)
    expect(res['since']).to match(/\A\d{4}-\d{2}-\d{2}T\d\d:\d\d:\d\dZ\z/)
    expect(res['message']).to include('trace_sites')
    expect(res['total_bytes']).to be_a(Integer).and be >= 0
    expect(res['bytes_basis']).to include('estimate')
    expect(res['by_class']).to eq(res['top_classes'])
    # the step 2 keys stay
    expect(res).to include('allocated_delta', 'live_objects', 'top_classes', 'top_sites', 'tracing_enabled', 'total_objects', 'by_type')
  end

  it 'reports sites in the contract shape with estimated bytes when tracing is on' do
    probe_line = method(:make_step3_probe).source_location[1] + 1
    stop = { value: false }
    keeper = []
    allocator = Thread.new do
      until stop[:value]
        keeper.concat(Array.new(200) { make_step3_probe })
        sleep(0.001)
      end
    end

    res = execute(window_seconds: 1, top_n: 200, trace_sites: true)
    stop[:value] = true
    allocator.join
    keeper.clear

    expect(res).to include('available' => true, 'window_seconds' => 1, 'sampled' => false, 'truncated' => false,
                           'tracer' => 'trace_object_allocations', 'tracer_source' => 'tool', 'message' => nil, 'error' => nil)
    expect(res['since']).to match(/\A\d{4}-\d{2}-\d{2}T\d\d:\d\d:\d\dZ\z/)
    sites = res['sites']
    expect(sites).to be_an(Array)
    expect(sites).not_to be_empty
    expect(sites.first).to include('function', 'file', 'line', 'bytes', 'count')
    expect(sites.first.keys).to eq(%w[function file line bytes count])
    # bytes is the stated estimate: allocations x slot size (40)
    expect(sites).to all(satisfy { |s| s['bytes'] == s['count'] * 40 })
    expect(sites.map { |s| s['bytes'] }).to eq(sites.map { |s| s['bytes'] }.sort.reverse)
    site = sites.find { |s| s['file'].end_with?('_spec.rb') && s['line'] == probe_line && s['function'] == 'new' }
    expect(site).not_to be_nil
    expect(site['count']).to be > 0
    # sites and top_sites agree (top_sites keeps the class and method detail)
    expect(sites.map { |s| [s['file'], s['line'], s['count']] }).to eq(res['top_sites'].map { |s| [s['file'], s['line'], s['count']] })
    expect(res['total_bytes']).to eq(res['allocated_delta'] * 40)
    expect(res['bytes_basis']).to include('40')
    # no agent-made or VM-internal site
    expect(sites).to be_none { |s| s['file'].start_with?('<internal:') || s['file'].include?('/lib/debug_agent/') }
  end

  class M8Step3ProbeB
    attr_accessor :payload
  end

  def make_other_probe
    M8Step3ProbeB.new
  end

  it 'reports truncated when more sites exist than limit returns' do
    stop = { value: false }
    keeper = []
    allocator = Thread.new do
      until stop[:value]
        keeper.concat(Array.new(50) { make_step3_probe })
        keeper.concat(Array.new(50) { make_other_probe })
        sleep(0.001)
      end
    end

    res = execute(window_seconds: 1, top_n: 1, trace_sites: true)
    stop[:value] = true
    allocator.join
    keeper.clear

    expect(res['site_count']).to be >= 2
    expect(res['sites'].size).to eq(1)
    expect(res['truncated']).to be(true)
  end

  it 'leaves the host\'s own allocation tracing on and says the sites come from it' do
    # The host switched tracing on itself (a memory_profiler-style gem). The
    # tool has no enabled? method to ask; a fresh object carries a current
    # generation allocation record only when tracing is on (see
    # DebugAgent.allocation_tracing_on?).
    ObjectSpace.trace_object_allocations_start
    begin
      expect(DebugAgent.allocation_tracing_on?[1]).to be(true)
      res = execute(window_seconds: 1, trace_sites: true)

      expect(res).to include('tracing_enabled' => true, 'tracer' => 'trace_object_allocations',
                             'tracer_source' => 'host', 'error' => nil)
      expect(res['message']).to include('host')
      expect(res['sites']).to be_an(Array)
      # still on after the call
      expect(DebugAgent.allocation_tracing_on?[1]).to be(true)

      counted = execute(window_seconds: 1)
      expect(counted).to include('tracing_enabled' => true, 'tracer_source' => 'host', 'sites' => nil)
      expect(DebugAgent.allocation_tracing_on?[1]).to be(true)
    ensure
      ObjectSpace.trace_object_allocations_stop
    end
    expect(DebugAgent.allocation_tracing_on?[1]).to be(false)
  end

  it 'does not mistake a stale allocation record on a reused slot for tracing being on' do
    # After a traced batch is freed, fresh objects keep reporting the old
    # source file; only the generation tells that the record is stale.
    ObjectSpace.trace_object_allocations_start
    batch = Array.new(20_000) { Object.new }
    ObjectSpace.trace_object_allocations_stop
    batch = nil
    GC.start

    # Consume every free slot (the freed batch's among them), so the stale
    # records on reused slots are certain to show up; the number of free slots
    # varies with the heap state, which made a fixed count flaky.
    fresh = Array.new(GC.stat[:heap_free_slots] + 10_000) { Object.new }
    stale = fresh.count { |o| !ObjectSpace.allocation_sourcefile(o).nil? }
    expect(stale).to be > 0
    fresh = nil
    expect(DebugAgent.allocation_tracing_on?[1]).to be(false)
    res = execute(window_seconds: 1, trace_sites: true)
    expect(res).to include('tracer_source' => 'tool')
    expect(DebugAgent.allocation_tracing_on?[1]).to be(false)
  end

  it 'declares only the parameters the tool accepts (the contract get_alloc_profile maps its names onto them)' do
    expect(execute(window_seconds: 999)['window_seconds']).to eq(30)
    expect(execute(top_n: 1, window_seconds: 1)['top_classes'].size).to be <= 1

    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_object_allocations' }['function']['parameters']
    expect(schema['properties'].keys).to eq(%w[window_seconds top_n trace_sites])
    expect(schema['required']).to eq([])
  end
end

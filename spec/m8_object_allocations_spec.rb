require 'spec_helper'

# A class nothing else in the process allocates, so its sites are the test's.
class M8TracedProbe
  attr_accessor :payload
end

# M8 step 2 rework: get_object_allocations. The old tool called
# ObjectSpace.count_objects once (total_objects with FREE and TOTAL added in)
# and promised allocation sites it never traced. Now it measures a window:
# objects allocated during it, how the live count per class moved, and, only
# when trace_sites is true, the allocation sites (tracing slows allocation
# down for the length of the window).
RSpec.describe 'M8 rework: get_object_allocations' do
  def execute(args = {})
    JSON.parse(JSON.generate(DebugAgent.registry.execute('get_object_allocations', args.transform_keys(&:to_s))))
  end

  # Allocates strings and probes into +keeper+ until +stop[:value]+ becomes true
  # (kept reachable by the caller until the result is read), so the allocation
  # fills the tool's whole window whatever the machine load, and survives a GC
  # during the window.
  def allocate_until(stop, keeper)
    Thread.new do
      i = 0
      until stop[:value]
        keeper.concat(Array.new(200) { |j| "allocation-window-#{i}-#{j}" })
        keeper.concat(Array.new(200) { make_probe })
        i += 1
        sleep(0.001)
      end
      keeper
    end
  end

  # The one allocation whose site the tracing test looks for: the line right
  # below this def is the site the profiler must report.
  def make_probe
    M8TracedProbe.new
  end

  it 'measures the window and reports every common key without tracing' do
    # top_classes ranks by the change in LIVE objects per class. That change
    # turns negative for a crowded class when objects from earlier examples are
    # collected during the window, so GC is disabled around the measurement (and
    # enabled again in ensure): nothing is freed, the deltas are the allocations.
    stop = { value: false }
    keeper = []
    res = nil
    GC.disable
    begin
      allocator = allocate_until(stop, keeper)
      res = execute(window_seconds: 1, top_n: 5)
      stop[:value] = true
      allocator.join
    ensure
      GC.enable
    end
    keeper.clear

    expect(res).to include('window_seconds' => 1, 'tracing_enabled' => false, 'top_sites' => nil)
    # since M8 step 3 (contract get_alloc_profile) the message says why sites are null
    expect(res['message']).to include('trace_sites')
    expect(res['total_allocated_objects']).to be_a(Integer)
    expect(res['allocated_delta']).to be > 10_000
    expect(res['live_objects']).to be_a(Integer).and be_positive
    expect(res['top_classes']).to be_an(Array)
    expect(res['top_classes']).not_to be_empty
    expect(res['top_classes'].size).to be <= 5
    string_entry = res['top_classes'].find { |c| c['class'] == 'String' }
    expect(string_entry).to include('count', 'count_delta')
    expect(string_entry['count_delta']).to be > 0
    # the keys the tool always answered stay (K4)
    expect(res).to include('total_objects', 'by_type', 'engine', 'ruby_version', 'tracing_overhead_note', 'slot_estimate_bytes')
  end

  it 'traces allocation sites when asked, lists the test allocations and never the agent\'s own' do
    # Timing, spelled out: the allocator thread starts allocating BEFORE the call
    # and keeps going until the call returns (stop flag). Inside the call the tool
    # takes its first readings, opens tracing, waits the 1 s window, closes
    # tracing, then walks the heap for sites. So the window is always filled with
    # the test's objects whatever the machine load, and besides the test's own
    # allocations only the VM's and the agent's can have been traced, which must
    # not be listed.
    probe_line = method(:make_probe).source_location[1] + 1
    agent_lib = File.expand_path('../lib', __FILE__)
    stop = { value: false }
    keeper = []
    allocator = allocate_until(stop, keeper)

    res = execute(window_seconds: 1, trace_sites: true, top_n: 200)
    stop[:value] = true
    allocator.join
    keeper.clear

    expect(res).to include('tracing_enabled' => true)
    expect(res['top_sites']).to be_an(Array)
    expect(res['top_sites']).not_to be_empty
    expect(res['top_sites'].first).to include('file', 'line', 'class', 'method', 'count')
    # Hard requirement: no site the agent itself made (the VM's <internal:gc>
    # objects, or anything under the agent's lib/) may appear in the result.
    expect(res['top_sites']).to be_none { |s| s['file'].start_with?('<internal:') }
    expect(res['top_sites']).to be_none { |s| s['file'].start_with?(agent_lib) }
    expect(res).to include('agent_sites_excluded')
    # The ranking is not relied on: the site of make_probe's allocation line, a
    # class only this test allocates, must be there with a positive count. MRI
    # reports the allocating method (Class#new), not the method that called it.
    site = res['top_sites'].find do |s|
      s['file'].end_with?('_spec.rb') && s['line'] == probe_line && s['class'] == 'M8TracedProbe'
    end
    expect(site).not_to be_nil, "no site at line #{probe_line} among #{res['top_sites'].first(5).inspect}"
    expect(site['count']).to be > 0
    expect(site['method']).to be_a(String)
    expect(site['method']).not_to be_empty
    # The strings the test allocated are listed too, under their own line.
    expect(res['top_sites']).to include(a_hash_including('class' => 'String', 'file' => a_string_matching(/_spec\.rb\z/)))
    expect(res['tracing_overhead_note']).to include('window')
  end


  it 'clamps its parameters and declares them' do
    # 0 follows the repository's clamp convention: the default window.
    expect(execute(window_seconds: 0)['window_seconds']).to eq(5)
    expect(DebugAgent::MAX_ALLOCATION_WINDOW_SECONDS).to eq(30)
    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_object_allocations' }['function']['parameters']
    expect(schema['properties']['window_seconds']['description']).to include('1 to 30')
    expect(DebugAgent.registry.send(:resolve_timeout, DebugAgent.registry.get('get_object_allocations'), nil)).to eq(60.0)

    expect(schema['properties'].keys).to eq(%w[window_seconds top_n trace_sites])
    expect(schema['required']).to eq([])
  end
end

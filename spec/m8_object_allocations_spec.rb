require 'spec_helper'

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

  # Allocates strings for +seconds+ into +keeper+ (kept reachable by the caller
  # until the result is read) so the allocation overlaps the tool's window
  # whatever the thread scheduling and survives a GC during the window.
  def allocate_for(seconds, keeper)
    Thread.new do
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      i = 0
      while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        batch = Array.new(200) { |j| "allocation-window-#{i}-#{j}" }
        keeper.concat(batch)
        i += 1
      end
      keeper
    end
  end

  it 'measures the window and reports every common key without tracing' do
    keeper = []
    allocator = allocate_for(0.8, keeper)

    res = execute(window_seconds: 1, top_n: 5)
    allocator.join
    keeper.clear

    expect(res).to include('window_seconds' => 1, 'tracing_enabled' => false, 'top_sites' => nil, 'message' => nil)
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

  it 'traces allocation sites when asked and says tracing was on' do
    keeper = []
    allocator = allocate_for(0.8, keeper)

    res = execute(window_seconds: 1, trace_sites: true, top_n: 10)
    allocator.join
    keeper.clear

    expect(res).to include('tracing_enabled' => true)
    expect(res['top_sites']).to be_an(Array)
    expect(res['top_sites']).not_to be_empty
    expect(res['top_sites'].first).to include('file', 'line', 'class', 'count')
    # Under load the VM's own allocations (<internal:gc>) can lead; the strings
    # the allocator thread made in this file must still be among the sites.
    expect(res['top_sites']).to include(a_hash_including('file' => a_string_matching(/_spec\.rb\z/), 'class' => 'String'))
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

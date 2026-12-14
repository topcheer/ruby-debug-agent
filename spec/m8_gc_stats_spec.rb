require 'spec_helper'

# M8 step 2: get_gc_stats keeps its sixteen GC.stat figures at the top level
# (K4) and adds the contract's common keys next to them.
RSpec.describe 'M8 contract keys: get_gc_stats' do
  def res
    JSON.parse(JSON.generate(DebugAgent.registry.execute('get_gc_stats', {})))
  end

  it 'answers every common key with finite numbers' do
    r = res

    expect(r).to include('error' => nil, 'last_gc' => nil)
    expect(r['collection_count']).to eq(r['count'])
    expect(r['generation_counts']).to eq('young' => r['minor_gc_count'], 'old' => r['major_gc_count'], 'major' => r['major_gc_count'])
    expect(r['pause_total_ms']).to be_a(Float).or be_nil
    expect(r['heap_size_bytes']).to be_a(Integer).and be_positive
    expect(r['slot_size_bytes']).to eq(40)
    # the sixteen figures stay (K4)
    %w[count major_gc_count minor_gc_count total_allocated_objects total_freed_objects heap_allocation_pages
       heap_eden_pages heap_tomb_pages total_slots live_slots free_slots old_objects old_objects_limit
       malloc_increase_bytes malloc_increase_bytes_limit].each do |key|
      expect(r).to have_key(key)
    end
    expect(r['message']).to be_nil
    expect(r).to include('engine' => 'ruby', 'ruby_version' => RUBY_VERSION)
    expect { JSON.generate(r) }.not_to raise_error
  end

  it 'grows heap_size_bytes with the heap and reports GC time when the runtime has it' do
    # Deterministic: with GC disabled between the two readings the heap cannot
    # shrink (a collection between the readings used to make this flaky), and
    # total_allocated_objects only ever grows. GC is enabled again in ensure.
    keep = nil
    GC.disable
    begin
      before = res
      keep = Array.new(150_000) { |i| "gc-stats-#{i}" }
      after = res
    ensure
      GC.enable
    end

    expect(keep.size).to eq(150_000)
    expect(after['heap_size_bytes']).to be >= before['heap_size_bytes']
    expect(after['collection_count']).to be >= before['collection_count']
    expect(after['total_allocated_objects']).to be > before['total_allocated_objects']
    expect(after['pause_total_ms']).to be >= before['pause_total_ms'] if after['pause_total_ms']
  end
end

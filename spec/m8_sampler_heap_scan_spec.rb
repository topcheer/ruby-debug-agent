require 'spec_helper'

# M8 step 1, old defect 1 (docs/design/m8-rules.md S1/S2): the flight recorder's
# sampler ran ObjectSpace.memsize_of_all on every tick. That call walks every
# object on the heap while holding the GVL (measured 2026-12-14: about 126 ms on
# an 8-million-slot heap, every 10 seconds), stalling every Ruby thread in the
# host process. The sampler must estimate the heap from GC.stat instead; the
# on-demand get_memory_size tool still reports memsize_of_all under its tool
# timeout.
RSpec.describe 'M8 old defect 1: the sampler must not walk the heap under the GVL' do
  around do |example|
    saved_collector = DebugAgent::MetricHistory.collector
    example.run
  ensure
    DebugAgent::MetricHistory.collector = saved_collector
  end

  it 'collects a sample without calling ObjectSpace.memsize_of_all or each_object' do
    expect(ObjectSpace).not_to receive(:memsize_of_all)
    expect(ObjectSpace).not_to receive(:each_object)

    sample = DebugAgent::MetricHistory.collect_sample

    expect(sample.heap_used_bytes).to be_a(Float)
  end

  it 'estimates heap_used_bytes as GC.stat heap_live_slots times the slot size' do
    slot = GC::INTERNAL_CONSTANTS[:RVALUE_SIZE] || GC::INTERNAL_CONSTANTS[:BASE_SLOT_SIZE]
    pinned = GC.stat.merge(heap_live_slots: 123_456)
    allow(GC).to receive(:stat).and_return(pinned)

    sample = DebugAgent::MetricHistory.collect_sample

    expect(sample.heap_live_slots).to eq(123_456.0)
    expect(sample.heap_used_bytes).to eq(123_456 * slot)
    expect(JSON.generate(heap: sample.heap_used_bytes)).to eq("{\"heap\":#{Float(123_456 * slot)}}")
  end

  it 'describes the metric as an estimate from GC.stat, not memsize_of_all' do
    defn = DebugAgent::MetricHistory::DEFS.find { |d| d.name == 'heap_used_bytes' }
    expect(defn.desc).to include('GC.stat')
    expect(defn.desc).not_to include('ObjectSpace.memsize_of_all')
  end
end

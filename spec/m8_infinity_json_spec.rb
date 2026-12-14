require 'spec_helper'

# M8 step 1, old defect 3 (docs/design/m8-rules.md S1/S2): a Float::INFINITY or
# NaN that reaches JSON.generate raises and turns the whole turn into an internal
# error. M1 fixed the two producers found then (pool_inspector.rb's pool size,
# compare_heap_snapshots) and pinned them in m1_safety_correctness_spec.rb. One
# producer remained: the StackProf parser divided every frame by
# raw[:samples].to_f, which is 0.0 for a profile that collected no samples, and
# .round on the non-finite result raised FloatDomainError.
RSpec.describe 'M8 old defect 3: a CPU profile with zero samples must not produce a non-finite float' do
  def zero_sample_stackprof_result
    {
      samples: 0,
      walltime: 1000,
      frames: { 1 => { name: 'Kernel#sleep', file: 'kernel.rb', line: 1, samples: 0, total_samples: 0, edges: {} } }
    }
  end

  it 'parse_stackprof returns an empty profile that serializes to JSON instead of raising' do
    result = DebugAgent.send(:parse_stackprof, zero_sample_stackprof_result)

    expect(result[:total_samples]).to eq(0)
    expect(result[:functions]).to eq([])
    expect(JSON.generate(result)).to eq('{"backend":"stackprof","total_samples":0,"functions":[]}')
  end

  it 'the sampling fallback with zero samples stays finite and serializes to JSON' do
    result = DebugAgent.send(:parse_call_samples, {}, 0)

    expect(result[:total_samples]).to eq(0)
    expect(result[:functions]).to eq([])
    expect(JSON.generate(result)).to eq('{"backend":"sampling","total_samples":0,"functions":[]}')
  end
end

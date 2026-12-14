require 'spec_helper'

# M8 step 3 rework: get_gvl_stats adds a sampled estimate of the GVL wait: over
# a window it looks every 10 ms which threads are runnable (status "run") other
# than the one running; a runnable thread that is not running is waiting for the
# GVL. One sampler at a time: the CPU profile, the allocation window and this
# one share a slot, and a tool that finds it taken answers with a message.
RSpec.describe 'M8 step 3: get_gvl_stats sampled GVL wait' do
  def execute(name, args = {})
    JSON.parse(JSON.generate(DebugAgent.registry.execute(name, args.transform_keys(&:to_s))))
  end

  def burn(ms)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ms / 1000.0
    Math.sqrt(1234.5) while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
  end

  def wait_until(timeout: 3.0, &block)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      return true if yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(0.01)
    end
  end

  def busy_threads(n, stop)
    Array.new(n) { Thread.new { burn(20) until stop[:value] } }
  end

  after do
    DebugAgent.stop_cpu_profile_for_test
    DebugAgent.reset_cpu_profile_for_test
  end

  it 'answers the sampled estimate with every key and keeps the ones it always answered' do

    res = execute('get_gvl_stats', duration_seconds: 1)

    expect(res).to include('sampled' => true, 'sample_interval_ms' => 10, 'window_seconds' => 1, 'error' => nil, 'message' => nil)
    expect(res['since']).to match(/\A\d{4}-\d{2}-\d{2}T\d\d:\d\d:\d\dZ\z/)
    expect(res['sample_count']).to be_a(Integer).and be > 50
    expect(res['gvl_wait_ratio']).to be_a(Float).and be >= 0.0
    expect(res['gvl_wait_ratio']).to be <= 1.0
    expect(res['per_thread']).to be_an(Array)
    expect(res).to include('measure')
    # the existing keys stay (K4)
    %w[ruby_version platform thread_count alive_threads sleeping_threads gc_stat process_cpu_time_ns
       thread_cpu_time_ns monotonic_ns threads_with_pending_interrupts pending_interrupt_threads
       total_backtrace_depth avg_backtrace_depth].each { |k| expect(res).to have_key(k) }
    # The sampling is over when the call returns: it runs on the tool's own
    # worker thread (the registry's reusable pool keeps that worker), so the
    # exact check is that no thread is inside the sampling method any more and
    # the sampler slot is free. No name pattern: the agent's own
    # debug-agent-metric-sampler thread belongs to the flight recorder.
    expect(DebugAgent.gvl_sampler_running?).to be(false)
    expect(DebugAgent::SamplerSlot.holder).to be_nil
    inside_sampler = Thread.list.select do |t|
      bt = begin
        t.backtrace || []
      rescue StandardError
        []
      end
      bt.any? { |line| line.include?('DebugAgent.sample_gvl_wait') }
    end
    expect(inside_sampler).to eq([])
  end

  it 'reports a high ratio with threads fighting for the GVL and about zero with sleeping threads' do
    stop = { value: false }
    busy = busy_threads(3, stop)
    sleep 0.05
    busy_res = execute('get_gvl_stats', duration_seconds: 1)
    stop[:value] = true
    busy.each(&:join)

    sleepers = Array.new(3) { Thread.new { sleep 30 } }
    idle_res = execute('get_gvl_stats', duration_seconds: 1)
    sleepers.each(&:kill)
    sleepers.each(&:join)

    expect(busy_res['gvl_wait_ratio']).to be > 0.4
    expect(busy_res['per_thread'].map { |t| t['gvl_wait_ratio'] }.max).to be > 0.4
    expect(idle_res['gvl_wait_ratio']).to be < 0.05
    expect(busy_res['measure']).to include('sampled')
  end

  it 'does not start while the CPU profile runs, and answers with a message instead of an error' do
    hide_const('StackProf') if defined?(StackProf)
    execute('start_cpu_profile', duration_seconds: 30)

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res = execute('get_gvl_stats', duration_seconds: 5)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    expect(elapsed).to be < 1.0
    expect(res).to include('sampled' => false, 'gvl_wait_ratio' => nil, 'sample_count' => 0, 'window_seconds' => nil,
                           'since' => nil, 'per_thread' => [], 'error' => nil)
    expect(res['message']).to include('CPU profile')
    expect(res).to have_key('thread_count')
  end

  it 'keeps the CPU profile and the allocation window out while it samples' do
    hide_const('StackProf') if defined?(StackProf)

    gvl = Thread.new { DebugAgent.registry.execute('get_gvl_stats', { 'duration_seconds' => 2 }) }
    expect(wait_until { DebugAgent.gvl_sampler_running? }).to be true

    start = execute('start_cpu_profile', duration_seconds: 30)
    expect(start).to include('status' => 'not_started', 'active' => false, 'error' => nil)
    expect(start['message']).to include('GVL')

    alloc = execute('get_object_allocations', window_seconds: 1)
    expect(alloc).to include('error' => nil, 'tracing_enabled' => false, 'sites' => nil)
    expect(alloc['message']).to include('GVL')

    gvl.join
    expect(DebugAgent.gvl_sampler_running?).to be(false)

    expect(execute('start_cpu_profile', duration_seconds: 30)).to include('status' => 'started')
    expect(execute('stop_cpu_profile')).to include('status' => 'stopped')
  end

  it 'declares duration_seconds (1 to 30, default 5) and the default timeout plus five seconds' do
    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_gvl_stats' }['function']['parameters']
    expect(schema['properties'].keys).to eq(['duration_seconds'])
    expect(schema['required']).to eq([])
    expect(schema['properties']['duration_seconds']['description']).to include('1 to 30')
    expect(DebugAgent.registry.send(:resolve_timeout, DebugAgent.registry.get('get_gvl_stats'), nil)).to eq(35.0)
    expect(DebugAgent::MAX_GVL_SAMPLE_SECONDS).to eq(30)
  end
end

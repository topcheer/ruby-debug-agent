require 'spec_helper'

# M8 step 2 rework: detect_deadlock builds its wait graph from facts instead of
# reading stack text for object ids (which never appear there, so the old
# potential_cycles was always empty). register_mutex already wraps synchronize:
# the wrapper writes down "thread X is waiting for mutex M" before the real call
# blocks and removes it once the lock is held; ownership comes from the same
# wrapper and from Thread#owned_mutexes. A cycle thread -> lock -> owner ->
# lock the owner waits for -> ... is a deadlock.
RSpec.describe 'M8 rework: detect_deadlock' do
  def execute_json
    JSON.parse(JSON.generate(DebugAgent.registry.execute('detect_deadlock', {})))
  end

  def wait_until(timeout: 3.0, &block)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      return true if yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(0.01)
    end
  end

  after do
    registered = DebugAgent.registered_mutexes.dup
    registered.each_key do |name|
      DebugAgent.registered_mutexes.delete(name)
      DebugAgent.lock_stats.delete(name)
    end
    DebugAgent.clear_lock_waits_for_test
  end

  it 'answers every common key with nothing registered, saying how to register' do
    res = execute_json

    expect(res).to include('deadlock_detected' => false, 'detection' => 'unavailable', 'blocked_thread_count' => 0,
                           'deadlocked_threads' => [], 'waiting_threads' => [], 'cycle_count' => 0, 'risk_level' => 'none')
    expect(res['recommendation']).to include('register_mutex')
    expect(res).to include('blocked_threads', 'potential_cycles', 'stuck_mutexes', 'registered_mutexes', 'engine', 'detection_source')
    expect(res['detection_source']).to eq('none')
  end

  it 'reports a thread waiting for a registered mutex and who holds it' do
    a = DebugAgent.register_mutex(:a, Mutex.new)
    t1_ready = Queue.new
    release = Queue.new
    holder = Thread.new do
      a.synchronize do
        t1_ready << true
        release.pop
      end
    end
    t1_ready.pop
    waiter = Thread.new { a.synchronize {} }

    expect(wait_until { DebugAgent.lock_waits_for_test['a'].size == 1 }).to be true

    res = execute_json
    expect(res).to include('deadlock_detected' => false, 'detection' => 'heuristic', 'cycle_count' => 0,
                           'blocked_thread_count' => 1, 'risk_level' => 'low')
    expect(res['waiting_threads'].size).to eq(1)
    entry = res['waiting_threads'].first
    expect(entry).to include('thread_id' => waiter.object_id, 'waiting_on_lock' => 'a', 'lock_owner' => holder.object_id)
    expect(entry['wait_ms']).to be_a(Float)
    expect(res['detection_source']).to eq('registered_mutex_waits')
  ensure
    release << true if defined?(release) && release
    holder&.join(2)
    waiter&.join(2)
  end

  it 'finds a real cycle between two threads holding and waiting for two mutexes' do
    a = DebugAgent.register_mutex(:a, Mutex.new)
    b = DebugAgent.register_mutex(:b, Mutex.new)
    t1_ready = Queue.new
    t2_ready = Queue.new
    go1 = Queue.new
    go2 = Queue.new
    t1 = Thread.new do
      a.synchronize do
        t1_ready << true
        go1.pop
        b.synchronize {}
      end
    end
    t2 = Thread.new do
      b.synchronize do
        t2_ready << true
        go2.pop
        a.synchronize {}
      end
    end
    t1_ready.pop
    t2_ready.pop
    go1 << true
    go2 << true

    expect(wait_until { (DebugAgent.lock_waits_for_test['a'] || []).size == 1 && (DebugAgent.lock_waits_for_test['b'] || []).size == 1 }).to be true

    res = execute_json
    expect(res).to include('deadlock_detected' => true, 'cycle_count' => 1, 'risk_level' => 'high')
    expect(res['deadlocked_threads'].map { |t| t['name'] }).to contain_exactly(t1.name || t1.to_s, t2.name || t2.to_s)
    expect(res['deadlocked_threads']).to all(include('state', 'waiting_on_lock', 'lock_owner', 'stack_trace'))
    expect(res['deadlocked_threads'].first['stack_trace']).to be_an(Array)
    expect(res['waiting_threads']).to all(include('waiting_on_lock', 'lock_owner'))
    expect(res['recommendation']).to match(/lock order/i)
  ensure
    t1&.kill
    t2&.kill
    t1&.join(2)
    t2&.join(2)
  end

  it 'marks hold-and-wait as elevated and clears waits when the lock is released' do
    a = DebugAgent.register_mutex(:a, Mutex.new)
    b = DebugAgent.register_mutex(:b, Mutex.new)
    b_held = Queue.new
    release = Queue.new
    holder = Thread.new { b.synchronize { b_held << true; release.pop } }
    b_held.pop
    t1_ready = Queue.new
    waiter = Thread.new do
      a.synchronize do
        t1_ready << true
        b.synchronize {}
      end
    end
    t1_ready.pop
    expect(wait_until { (DebugAgent.lock_waits_for_test['b'] || []).size == 1 }).to be true

    res = execute_json
    expect(res).to include('deadlock_detected' => false, 'cycle_count' => 0, 'risk_level' => 'elevated')

    release << true
    holder.join(2)
    waiter.join(2)
    expect(DebugAgent.lock_waits_for_test.values.flatten).to be_empty
    after = execute_json
    expect(after).to include('blocked_thread_count' => 0, 'waiting_threads' => [], 'risk_level' => 'none')
  end

  it 'exposes the registry helpers the wrapper uses and keeps the existing contention counters' do
    m = DebugAgent.register_mutex(:counted, Mutex.new)
    2.times { m.synchronize { } }

    expect(DebugAgent.lock_stats['counted'][:acquire_count]).to eq(2)
    expect(DebugAgent.lock_stats['counted'][:contention_count]).to eq(0)
  end
end

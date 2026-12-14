require 'spec_helper'
require 'net/http'
require 'tmpdir'

RSpec.describe 'M5 tool timeouts, bounded pools, in-tool caps, and concurrency' do
  # Fake LLM returning a scripted sequence of tool calls on round 1 and
  # capturing the round-2 messages (including all role="tool" results).
  class M5ScriptedLLM
    attr_reader :requests

    def initialize(tool_calls)
      @tool_calls = tool_calls
      @requests = []
      @round = 0
    end

    def chat_stream_raw(messages, tools, tool_choice, handler)
      @requests << { messages: messages.map(&:dup), tools: tools, tool_choice: tool_choice }
      @round += 1
      if @round == 1
        handler.on_complete(@tool_calls, 'tool_calls', { 'prompt_tokens' => 10, 'completion_tokens' => 5 })
      else
        handler.on_content('all done')
        handler.on_complete([], 'stop', { 'prompt_tokens' => 20, 'completion_tokens' => 5 })
      end
    end

    def chat(_messages, _tools = nil)
      { 'choices' => [{ 'message' => { 'content' => 'summary' } }] }
    end
  end

  def make_tool(name, timeout_seconds: nil, mutating: false, &block)
    DebugAgent::ToolDefinition.new(
      name: name,
      description: "Test tool #{name}",
      func: block,
      params: {},
      mutating: mutating,
      timeout_seconds: timeout_seconds
    )
  end

  describe 'DEBUG_AGENT_TOOL_TIMEOUT_SECONDS configuration and per-tool limits' do
    it 'defaults to 30s, reads positive numbers from env, and falls back on invalid values' do
      with_env({}) { expect(DebugAgent::Config.from_env.tool_timeout_seconds).to eq(30.0) }
      with_env('DEBUG_AGENT_TOOL_TIMEOUT_SECONDS' => '45') { expect(DebugAgent::Config.from_env.tool_timeout_seconds).to eq(45.0) }
      with_env('DEBUG_AGENT_TOOL_TIMEOUT_SECONDS' => '0.5') { expect(DebugAgent::Config.from_env.tool_timeout_seconds).to eq(0.5) }
      with_env('DEBUG_AGENT_TOOL_TIMEOUT_SECONDS' => '0') { expect(DebugAgent::Config.from_env.tool_timeout_seconds).to eq(30.0) }
      with_env('DEBUG_AGENT_TOOL_TIMEOUT_SECONDS' => '-5') { expect(DebugAgent::Config.from_env.tool_timeout_seconds).to eq(30.0) }
      with_env('DEBUG_AGENT_TOOL_TIMEOUT_SECONDS' => 'abc') { expect(DebugAgent::Config.from_env.tool_timeout_seconds).to eq(30.0) }
    end

    it 'declares extended per-tool timeouts for heavy tools such as take_heap_snapshot (120s)' do
      expect(DebugAgent.registry.get('take_heap_snapshot').timeout_seconds).to eq(120)
      # Since M8 start_cpu_profile returns at once and profiles in the background, so it runs under the default deadline.
      expect(DebugAgent.registry.get('start_cpu_profile').timeout_seconds).to be_nil
    end
  end

  describe 'registry timeout backstop and deadline/cancellation semantics' do
    let(:registry) { DebugAgent::ToolRegistry.new }

    it 'times out an unresponsive tool with the exact standardized message without growing threads' do
      release = Queue.new
      pool = DebugAgent::ToolTimeout::BoundedWorkerPool.new(max_workers: 2, name: 'm5-test-pool')

      threads_before = Thread.list.size

      # Saturate both slots with hung tools that ignore cancellation.
      2.times do |i|
        expect do
          DebugAgent::ToolTimeout.run_in_tool_pool("stuck_#{i}", timeout_seconds: 0.08, pool: pool) do |_ctx|
            release.pop
            { ok: true }
          end
        end.to raise_error(DebugAgent::ToolTimeout::ToolTimeoutError, "tool 'stuck_#{i}' timed out after 0.08 seconds")
      end

      # Pool is saturated: a 3rd call must be rejected cleanly without spawning new threads.
      expect do
        DebugAgent::ToolTimeout.run_in_tool_pool('stuck_3', timeout_seconds: 0.08, pool: pool) do |_ctx|
          { ok: true }
        end
      end.to raise_error(DebugAgent::ToolTimeout::ToolSaturatedError, /rejected: too many timed-out tool calls still running/)

      # Thread count grew by at most max_workers (2), never unbounded.
      expect(Thread.list.size - threads_before).to be <= 2

      # Unblock the 2 hung workers so slots are reclaimed and reusable.
      2.times { release << :go }
      sleep(0.05)

      val = DebugAgent::ToolTimeout.run_in_tool_pool('healthy', timeout_seconds: 1.0, pool: pool) { |_ctx| { ok: true } }
      expect(val).to eq({ ok: true })
    ensure
      4.times { release << :go } rescue nil
      pool&.shutdown
    end

    it 'returns the exact timeout error when a tool raises after seeing the registry cancel signal' do
      registry.register(make_tool('raise_on_cancel', timeout_seconds: 0.08) do
        ctx = DebugAgent::ToolTimeout.current_context
        ctx.sleep(5.0)
        raise 'tool-specific abort error' if ctx.cancelled?

        { ok: true }
      end)

      result = registry.execute('raise_on_cancel', {})
      expect(result).to eq({ error: "tool 'raise_on_cancel' timed out after 0.08 seconds" })
    end

    it 'returns the exact timeout error when a tool returns normally after seeing the registry cancel signal' do
      registry.register(make_tool('return_on_cancel', timeout_seconds: 0.08) do
        ctx = DebugAgent::ToolTimeout.current_context
        ctx.sleep(5.0)
        next { 'cancelled' => true } if ctx.cancelled?

        { ok: true }
      end)

      result = registry.execute('return_on_cancel', {})
      expect(result).to eq({ error: "tool 'return_on_cancel' timed out after 0.08 seconds" })
    end

    it 'keeps the tool result or error on caller-initiated cancellation (not a registry timeout)' do
      registry.register(make_tool('caller_cancel_return', timeout_seconds: 5.0) do
        ctx = DebugAgent::ToolTimeout.current_context
        ctx.sleep(5.0)
        next { 'cancelled' => true } if ctx.cancelled?

        { ok: true }
      end)

      registry.register(make_tool('caller_cancel_raise', timeout_seconds: 5.0) do
        ctx = DebugAgent::ToolTimeout.current_context
        ctx.sleep(5.0)
        raise 'caller stopped work' if ctx.cancelled?

        { ok: true }
      end)

      sig1 = DebugAgent::ToolTimeout::CancelSignal.new
      Thread.new { sleep(0.05); sig1.cancel! }
      res1 = registry.execute('caller_cancel_return', {}, cancel_signal: sig1)
      expect(res1).to eq({ 'cancelled' => true })

      sig2 = DebugAgent::ToolTimeout::CancelSignal.new
      Thread.new { sleep(0.05); sig2.cancel! }
      res2 = registry.execute('caller_cancel_raise', {}, cancel_signal: sig2)
      expect(res2).to eq({ error: 'caller stopped work' })
    end

    it 'reuses bounded worker threads across many sequential calls without thread growth' do
      registry.register(make_tool('fast_ping') { { ok: true } })
      # Warm the pool
      registry.execute('fast_ping', {})
      baseline = Thread.list.size

      20.times do
        expect(registry.execute('fast_ping', {})).to eq({ ok: true })
      end

      expect(Thread.list.size).to be <= baseline + 1
    end

    it 'spawns up to min(in_flight, 16) workers under saturation after warm-up and recovers in one stuck duration' do
      pool = DebugAgent::ToolTimeout::BoundedWorkerPool.new(max_workers: 16, name: 'm5-drain-pool')
      stuck_duration = 0.5

      # Warm-up with sequential calls so live_workers starts well below 16.
      3.times do
        val = DebugAgent::ToolTimeout.run_in_tool_pool('warmup', timeout_seconds: 1.0, pool: pool) { |_ctx| :ok }
        expect(val).to eq(:ok)
      end
      expect(pool.live_workers).to be < 16

      # Fire 60 concurrent calls of a stuck tool (16 accepted, 44 rejected).
      burst_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      outcomes = Array.new(60)
      threads = Array.new(60) do |i|
        Thread.new do
          DebugAgent::ToolTimeout.run_in_tool_pool("stuck_#{i}", timeout_seconds: 0.08, pool: pool) do |_ctx|
            sleep(stuck_duration)
            :done
          end
          outcomes[i] = :ok
        rescue DebugAgent::ToolTimeout::ToolTimeoutError
          outcomes[i] = :timeout
        rescue DebugAgent::ToolTimeout::ToolSaturatedError
          outcomes[i] = :rejected
        end
      end
      threads.each(&:join)

      expect(outcomes.count(:timeout)).to eq(16)
      expect(outcomes.count(:rejected)).to eq(44)
      expect(pool.live_workers).to eq(16)

      # All 16 stuck jobs must run in parallel and drain within roughly one stuck
      # duration (not 16/2 * stuck_duration), allowing a healthy tool to succeed.
      recovered_val = nil
      deadline = burst_started + 2.5
      until Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        begin
          recovered_val = DebugAgent::ToolTimeout.run_in_tool_pool('zz_quick', timeout_seconds: 0.2, pool: pool) { |_ctx| { ok: true } }
          break
        rescue DebugAgent::ToolTimeout::ToolSaturatedError
          sleep(0.02)
        end
      end
      recovery_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - burst_started

      expect(recovered_val).to eq({ ok: true })
      expect(recovery_elapsed).to be < (stuck_duration * 2.2)
    ensure
      pool&.shutdown
    end

    it 'starts every accepted call immediately so a healthy call never times out waiting in the queue' do
      pool = DebugAgent::ToolTimeout::BoundedWorkerPool.new(max_workers: 16, name: 'm5-noqueue-pool')
      release = Queue.new

      # Warm up with sequential calls so live_workers < 16.
      2.times do
        DebugAgent::ToolTimeout.run_in_tool_pool('warmup', timeout_seconds: 1.0, pool: pool) { |_ctx| :ok }
      end
      expect(pool.live_workers).to be < 16

      # Occupy 15 of 16 slots with stuck tools that ignore cancellation.
      stuck_threads = Array.new(15) do |i|
        Thread.new do
          begin
            DebugAgent::ToolTimeout.run_in_tool_pool("slow_#{i}", timeout_seconds: 0.06, pool: pool) do |_ctx|
              release.pop
              :done
            end
          rescue DebugAgent::ToolTimeout::ToolTimeoutError
            :timeout
          end
        end
      end
      stuck_threads.each(&:join)

      expect(pool.in_flight).to eq(15)
      expect(pool.live_workers).to be >= 15

      # The 16th slot is free: an accepted quick tool must run immediately and
      # return its result rather than timing out queued behind the 15 stuck jobs.
      val = DebugAgent::ToolTimeout.run_in_tool_pool('zz_quick', timeout_seconds: 0.15, pool: pool) { |_ctx| { quick: true } }
      expect(val).to eq({ quick: true })
      expect(pool.live_workers).to eq(16)
    ensure
      20.times { release << :go } rescue nil
      pool&.shutdown
    end
  end

  describe 'in-tool timeouts, subprocess reaping, parameter clamping, callbacks, and cooldowns' do
    it 'kills and reaps a timed-out subprocess without leaving zombies' do
      pid_file = File.join(Dir.tmpdir, "debug-agent-m5-subproc-#{Process.pid}-#{rand(10_000)}.pid")
      cmd = [RbConfig.ruby, '-e', "File.write(#{pid_file.inspect}, Process.pid.to_s); STDOUT.sync = true; sleep 30"]

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      out, err = DebugAgent::ToolTimeout.run_subprocess(cmd, timeout: 0.2)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(out).to be_nil
      expect(err).to match(/timed out/i)
      expect(elapsed).to be < 3.0

      if File.exist?(pid_file)
        child_pid = File.read(pid_file).to_i
        sleep(0.05)
        expect { Process.kill(0, child_pid) }.to raise_error(Errno::ESRCH)
      end
    ensure
      File.delete(pid_file) if pid_file && File.exist?(pid_file)
    end

    it 'clamps get_redis_latency samples to max 50 and times out hung Redis calls' do
      ping_count = 0
      fast_redis = Object.new
      fast_redis.define_singleton_method(:ping) do
        ping_count += 1
        'PONG'
      end

      stub_const('Redis', Class.new)
      DebugAgent.register_redis_client(:m5_fast_redis, fast_redis)

      res = DebugAgent.registry.execute('get_redis_latency', { 'name' => 'm5_fast_redis', 'samples' => 500 })
      expect(res).not_to have_key(:error)
      expect(res[:samples]).to eq(50)
      expect(ping_count).to eq(50)

      # Hung Redis client must time out under in-tool / registry timeout.
      unblock = Queue.new
      slow_redis = Object.new
      slow_redis.define_singleton_method(:info) { unblock.pop; {} }
      DebugAgent.register_redis_client(:m5_slow_redis, slow_redis)

      slow_res = DebugAgent.registry.execute('get_redis_info', { 'name' => 'm5_slow_redis' }, timeout_seconds: 0.15)
      expect(slow_res[:error]).to match(/timed out/)
    ensure
      unblock << :go if defined?(unblock) && unblock
      DebugAgent.redis_clients.delete('m5_fast_redis')
      DebugAgent.redis_clients.delete('m5_slow_redis')
    end

    it 'caps batch_test_endpoints count to 20, sets 5s/10s HTTP timeouts, and enforces batch budget' do
      recorded_timeouts = []
      fake_resp = Net::HTTPOK.new('1.1', '200', 'OK')
      allow(fake_resp).to receive(:body).and_return('{"ok":true}')
      fake_http = instance_double(Net::HTTP)
      allow(fake_http).to receive(:open_timeout=) { |v| recorded_timeouts << [:open, v] }
      allow(fake_http).to receive(:read_timeout=) { |v| recorded_timeouts << [:read, v] }
      allow(fake_http).to receive(:write_timeout=) { |v| recorded_timeouts << [:write, v] }
      allow(fake_http).to receive(:request).and_return(fake_resp)
      allow(Net::HTTP).to receive(:new).and_return(fake_http)

      tests = Array.new(25) { |i| { 'method' => 'GET', 'path' => "/item/#{i}" } }
      res = DebugAgent.registry.execute('batch_test_endpoints', { 'tests' => tests })

      expect(res[:total]).to eq(20)
      expect(res[:results].size).to eq(20)
      expect(recorded_timeouts).to include([:open, 5], [:read, 10])

      # Enforce total batch budget so slow entries cannot multiply indefinitely.
      stub_const('DebugAgent::BATCH_TOTAL_BUDGET_SECONDS', 0.12)
      allow(fake_http).to receive(:request) do
        sleep(0.08)
        fake_resp
      end
      slow_tests = Array.new(5) { |i| { 'method' => 'GET', 'path' => "/slow/#{i}" } }
      budget_res = DebugAgent.registry.execute('batch_test_endpoints', { 'tests' => slow_tests })
      expect(budget_res[:results].any? { |r| r[:error].to_s.include?('batch test budget exceeded') }).to be true
    end

    it 'runs health check host callbacks with a timeout so a hung check does not stall get_health_status' do
      unblock = Queue.new
      DebugAgent.register_health_check(:m5_fast_ok) { { status: 'UP' } }
      DebugAgent.register_health_check(:m5_hung) { unblock.pop; { status: 'UP' } }
      stub_const('DebugAgent::HEALTH_CHECK_TIMEOUT_SECONDS', 0.15)

      res = DebugAgent.registry.execute('get_health_status', {})
      expect(res[:components]['m5_fast_ok'][:status]).to eq('UP')
      expect(res[:components]['m5_hung'][:status]).to eq('DOWN')
      expect(res[:components]['m5_hung'][:error]).to match(/timed out/i)
    ensure
      unblock << :go if defined?(unblock) && unblock
      DebugAgent.health_checks.delete('m5_fast_ok')
      DebugAgent.health_checks.delete('m5_hung')
    end

    it 'clamps start_cpu_profile duration_seconds to 1..120, returns at once under a short deadline, and stops on request' do
      # Passing an extreme duration like 9999 must be clamped (never sleep 9999s). Since M8 the tool
      # returns at once (the profile runs in the background), so a 0.12 s deadline does not fire;
      # stop_cpu_profile ends the background profile.
      res = DebugAgent.registry.execute('start_cpu_profile', { 'duration_seconds' => 9999 }, timeout_seconds: 0.12)
      expect(res[:error]).to be_nil
      expect(res[:duration_seconds]).to eq(120)
      expect(res[:status]).to eq('started')
      stopped = DebugAgent.registry.execute('stop_cpu_profile', {})
      expect(stopped[:status]).to eq('stopped')
      expect(DebugAgent.cpu_profile_running?).to be(false)
    ensure
      DebugAgent.stop_cpu_profile_for_test
    end

    it 'clamps get_object_count_by_class top_n to 1..200 and enforces trigger_gc cooldown' do
      obj_res = DebugAgent.registry.execute('get_object_count_by_class', { 'top_n' => 9999 })
      expect(obj_res).not_to have_key(:error)
      expect(obj_res[:top_classes].size).to be <= 200

      DebugAgent.set_allow_mutating_tools(true)
      DebugAgent.reset_gc_cooldowns
      first = DebugAgent.registry.execute('trigger_gc', {})
      expect(first).not_to have_key(:error)
      second = DebugAgent.registry.execute('trigger_gc', {})
      expect(second[:error]).to match(/cooldown/i)
    ensure
      DebugAgent.reset_gc_cooldowns if DebugAgent.respond_to?(:reset_gc_cooldowns)
    end
  end

  describe 'concurrent read-only tool execution and serial mutating calls through mounted Rack middleware' do
    RO_TOOL = 'm5_concurrent_ro_tool'.freeze
    MUT_TOOL = 'm5_serial_mut_tool'.freeze

    after do
      DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(RO_TOOL)
      DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(MUT_TOOL)
    end

    it 'runs 6 read-only calls concurrently (max 4) with results in call order through RackMiddleware' do
      lock = Mutex.new
      active = 0
      max_active = 0

      DebugAgent.register_tool(RO_TOOL, 'Slow read-only test tool', idx: { type: 'integer' }) do |idx:|
        lock.synchronize do
          active += 1
          max_active = active if active > max_active
        end
        sleep(0.15)
        lock.synchronize { active -= 1 }
        { idx: idx }
      end

      tool_calls = (0...6).map do |i|
        {
          'id' => "call_#{i}",
          'type' => 'function',
          'function' => { 'name' => RO_TOOL, 'arguments' => JSON.generate({ idx: i }) }
        }
      end

      config = hardening_config(rate_limit_per_minute: 0)
      mw = DebugAgent::RackMiddleware.new(lambda { |_e| [200, { 'content-type' => 'text/plain' }, ['ok']] }, config)
      engine = mw.instance_variable_get(:@engine)
      llm = M5ScriptedLLM.new(tool_calls)
      engine.instance_variable_set(:@llm, llm)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      status, _headers, body = request(mw, rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'run 6', sessionId: 'm5-conc' })))
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(status).to eq(200)
      expect(body).to include('event: done')
      # Serial would take >= 6 * 0.15 = 0.90s; concurrency 4 finishes in 2 waves (~0.30s).
      expect(elapsed).to be < 0.75
      expect(max_active).to be >= 2
      expect(max_active).to be <= 4

      tool_msgs = llm.requests[1][:messages].select { |m| m['role'] == 'tool' }
      expect(tool_msgs.map { |m| m['tool_call_id'] }).to eq((0...6).map { |i| "call_#{i}" })
      expect(tool_msgs.map { |m| JSON.parse(m['content'])['idx'] }).to eq([0, 1, 2, 3, 4, 5])
    end

    it 'keeps mutating calls strictly serial and never overlapping with read-only calls through Middleware' do
      lock = Mutex.new
      in_any = 0
      mut_overlap = false
      events = []

      DebugAgent.register_tool(RO_TOOL, 'RO tool', id: { type: 'string' }) do |id:|
        lock.synchronize do
          in_any += 1
          events << [:start, id]
        end
        sleep(0.06)
        lock.synchronize do
          events << [:end, id]
          in_any -= 1
        end
        { id: id }
      end

      DebugAgent.mutating_tool(MUT_TOOL, 'Mutating tool', id: { type: 'string' }) do |id:|
        lock.synchronize do
          mut_overlap = true if in_any > 0
          in_any += 1
          events << [:start, id]
        end
        sleep(0.06)
        lock.synchronize do
          mut_overlap = true if in_any > 1
          events << [:end, id]
          in_any -= 1
        end
        { id: id }
      end

      tool_calls = [
        { 'id' => 'c1', 'type' => 'function', 'function' => { 'name' => RO_TOOL,  'arguments' => '{"id":"r1"}' } },
        { 'id' => 'c2', 'type' => 'function', 'function' => { 'name' => RO_TOOL,  'arguments' => '{"id":"r2"}' } },
        { 'id' => 'c3', 'type' => 'function', 'function' => { 'name' => MUT_TOOL, 'arguments' => '{"id":"m1"}' } },
        { 'id' => 'c4', 'type' => 'function', 'function' => { 'name' => MUT_TOOL, 'arguments' => '{"id":"m2"}' } },
        { 'id' => 'c5', 'type' => 'function', 'function' => { 'name' => RO_TOOL,  'arguments' => '{"id":"r3"}' } }
      ]

      config = hardening_config(rate_limit_per_minute: 0, allow_mutating_tools: true)
      engine = DebugAgent::DebugEngine.new(config)
      llm = M5ScriptedLLM.new(tool_calls)
      engine.instance_variable_set(:@llm, llm)
      limiter = DebugAgent::RateLimiter.new(0)
      handler = lambda { |env| DebugAgent::MiddlewareCore.call(env, nil, engine, config, limiter) }

      status, _headers, body = request(handler, rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'mixed', sessionId: 'm5-mix' })))

      expect(status).to eq(200)
      expect(body).to include('event: done')
      expect(mut_overlap).to be false

      # Verify strict barrier ordering around mutating calls: r1/r2 end before m1 starts; m1 ends before m2 starts; m2 ends before r3 starts.
      expect(events.index([:end, 'r1'])).to be < events.index([:start, 'm1'])
      expect(events.index([:end, 'r2'])).to be < events.index([:start, 'm1'])
      expect(events.index([:end, 'm1'])).to be < events.index([:start, 'm2'])
      expect(events.index([:end, 'm2'])).to be < events.index([:start, 'r3'])

      tool_msgs = llm.requests[1][:messages].select { |m| m['role'] == 'tool' }
      expect(tool_msgs.map { |m| m['tool_call_id'] }).to eq(%w[c1 c2 c3 c4 c5])
      expect(tool_msgs.map { |m| JSON.parse(m['content'])['id'] }).to eq(%w[r1 r2 m1 m2 r3])
    end
  end
end

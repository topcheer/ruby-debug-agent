require 'spec_helper'

# M7 server-side stop generation specs (clauses C1.4, C1.5, C1.6, C1.7).
# Uses local mock models and mock tools through the real Rack middleware and DebugEngine.
RSpec.describe 'M7 server-side stop generation (C1.4-C1.7)' do
  M7_RO_TOOL = 'm7_stop_ro_tool'.freeze
  M7_MUT_TOOL = 'm7_stop_mut_tool'.freeze

  # Scripted mock LLM that plays a queue of turn lambdas (or falls back to 'ok').
  class M7ScriptedLLM
    attr_reader :requests

    def initialize(turns = [])
      @turns = turns.dup
      @requests = []
      @mutex = Mutex.new
    end

    def push_turn(&block)
      @mutex.synchronize { @turns << block }
    end

    def chat_stream_raw(messages, tools, tool_choice, handler)
      turn = nil
      @mutex.synchronize do
        @requests << {
          messages: Marshal.load(Marshal.dump(messages)),
          tools: tools,
          tool_choice: tool_choice
        }
        turn = @turns.shift
      end

      if turn
        turn.call(messages, tools, tool_choice, handler)
      else
        handler.on_content('ok-after-stop')
        handler.on_complete([], 'stop', { 'prompt_tokens' => 5, 'completion_tokens' => 2 })
      end
    end

    def chat(_messages, _tools = nil)
      { 'choices' => [{ 'message' => { 'content' => 'summary' } }] }
    end
  end

  def make_tool_calls(tool_name, count)
    (0...count).map do |i|
      {
        'id' => "call_#{i}",
        'type' => 'function',
        'function' => { 'name' => tool_name, 'arguments' => JSON.generate({ idx: i }) }
      }
    end
  end

  def wait_until(timeout: 3.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      return true if yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(0.01)
    end
  end

  def build_mw_and_engine(config_overrides = {}, turns = [])
    config = hardening_config({ rate_limit_per_minute: 0 }.merge(config_overrides))
    mw = DebugAgent::RackMiddleware.new(->(_e) { [200, { 'content-type' => 'text/plain' }, ['ok']] }, config)
    engine = mw.instance_variable_get(:@engine)
    llm = M7ScriptedLLM.new(turns)
    engine.instance_variable_set(:@llm, llm)
    [mw, engine, llm]
  end

  around do |example|
    orig_heartbeat = DebugAgent::MiddlewareCore.respond_to?(:sse_heartbeat_seconds) ? DebugAgent::MiddlewareCore.sse_heartbeat_seconds : nil
    example.run
  ensure
    DebugAgent::MiddlewareCore.sse_heartbeat_seconds = orig_heartbeat if orig_heartbeat && DebugAgent::MiddlewareCore.respond_to?(:sse_heartbeat_seconds=)
    DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(M7_RO_TOOL)
    DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(M7_MUT_TOOL)
  end

  describe 'C1.4 C1.6 C1.7: Rack body close stops the turn and keeps history paired' do
    it 'stops after the in-flight tool when the client disconnects before a hanging second model call' do
      started = Queue.new
      finish_tool = Queue.new
      tool_runs = 0
      lock = Mutex.new

      DebugAgent.register_tool(M7_RO_TOOL, 'M7 blocking tool', idx: { type: 'integer' }) do |idx:|
        lock.synchronize { tool_runs += 1 }
        started << idx
        finish_tool.pop
        { idx: idx, ok: true }
      end

      second_call_entered = false
      turns = [
        lambda do |_msgs, _tools, _tc, handler|
          handler.on_complete(make_tool_calls(M7_RO_TOOL, 1), 'tool_calls', { 'prompt_tokens' => 10, 'completion_tokens' => 5 })
        end,
        lambda do |_msgs, _tools, _tc, handler|
          second_call_entered = true
          sleep(5)
          handler.on_content('should never happen')
          handler.on_complete([], 'stop', nil)
        end
      ]

      mw, engine, llm = build_mw_and_engine({}, turns)
      status, _headers, body = mw.call(rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'run one', sessionId: 'm7-one-tool' })))
      expect(status).to eq(200)
      expect(body).to respond_to(:close)

      # Read until the first tool_start, then disconnect like a browser pressing Stop.
      seen = []
      body.each do |chunk|
        seen << chunk
        break if chunk.include?('event: tool_start')
      end
      expect(seen.join).to include("event: tool_start\ndata: #{M7_RO_TOOL}")
      expect(started.pop).to eq(0)

      body.close
      # Release the in-flight tool: C1.6 says the running tool is not interrupted.
      finish_tool << :go

      session = engine.send(:get_or_create_session, 'm7-one-tool')
      expect(wait_until { session.messages.any? { |m| m['role'] == 'tool' && m['tool_call_id'] == 'call_0' } }).to be true
      sleep(0.1)

      expect(tool_runs).to eq(1)
      expect(second_call_entered).to be false
      expect(llm.requests.length).to eq(1)

      # Follow-up request in the same session succeeds with paired history.
      llm.push_turn do |_msgs, _tools, _tc, handler|
        handler.on_content('follow-up ok')
        handler.on_complete([], 'stop', { 'prompt_tokens' => 12, 'completion_tokens' => 3 })
      end
      # Drop the unused hanging turn from the scripted queue before follow-up.
      llm.instance_variable_get(:@turns).shift

      status2, _h2, body2 = request(mw, rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'still there?', sessionId: 'm7-one-tool' })))
      expect(status2).to eq(200)
      expect(body2).to include('follow-up ok', 'event: done')

      follow_up_msgs = llm.requests.last[:messages]
      tool_msgs = follow_up_msgs.select { |m| m['role'] == 'tool' }
      expect(tool_msgs.map { |m| m['tool_call_id'] }).to eq(['call_0'])
      expect(JSON.parse(tool_msgs.first['content'])).to eq('idx' => 0, 'ok' => true)
    end

    it 'cancels remaining serial tool calls, appends cancelled-by-user results, and skips a second model request' do
      executed = []
      lock = Mutex.new
      first_started = Queue.new
      release_first = Queue.new

      DebugAgent.mutating_tool(M7_MUT_TOOL, 'M7 serial tool', idx: { type: 'integer' }) do |idx:|
        lock.synchronize { executed << idx }
        if idx == 0
          first_started << true
          release_first.pop
        end
        { idx: idx }
      end

      turns = [
        lambda do |_msgs, _tools, _tc, handler|
          handler.on_complete(make_tool_calls(M7_MUT_TOOL, 5), 'tool_calls', { 'prompt_tokens' => 10, 'completion_tokens' => 5 })
        end
      ]

      mw, engine, llm = build_mw_and_engine({ allow_mutating_tools: true }, turns)
      status, _headers, body = mw.call(rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'run 5', sessionId: 'm7-serial' })))
      expect(status).to eq(200)
      expect(body).to respond_to(:close)

      body.each do |chunk|
        break if chunk.include?('event: tool_start')
      end
      expect(first_started.pop).to be true

      body.close
      release_first << :go

      session = engine.send(:get_or_create_session, 'm7-serial')
      expect(wait_until { session.messages.count { |m| m['role'] == 'tool' } == 5 }).to be true
      sleep(0.08)

      expect(executed).to eq([0])
      expect(llm.requests.length).to eq(1)

      tool_msgs = session.messages.select { |m| m['role'] == 'tool' }
      expect(tool_msgs.map { |m| m['tool_call_id'] }).to eq(%w[call_0 call_1 call_2 call_3 call_4])
      expect(JSON.parse(tool_msgs[0]['content'])).to eq('idx' => 0)
      tool_msgs[1..4].each do |msg|
        expect(msg['content']).to eq('{"error": "cancelled by user"}')
        expect(JSON.parse(msg['content'])).to eq('error' => 'cancelled by user')
      end
      # No final summary assistant message was added after the tool results.
      expect(session.messages.last['role']).to eq('tool')

      # Follow-up in same session is accepted with the paired history.
      status2, _h2, body2 = request(mw, rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'next?', sessionId: 'm7-serial' })))
      expect(status2).to eq(200)
      expect(body2).to include('ok-after-stop', 'event: done')
      expect(llm.requests.length).to eq(2)
    end

    it 'cancels remaining concurrent read-only tool calls and pairs every call id in original order' do
      executed = []
      lock = Mutex.new
      wave_started = Queue.new
      release_wave = Queue.new

      DebugAgent.register_tool(M7_RO_TOOL, 'M7 concurrent RO tool', idx: { type: 'integer' }) do |idx:|
        count_now = lock.synchronize do
          executed << idx
          executed.length
        end
        if count_now <= 4
          wave_started << idx
          release_wave.pop
        end
        { idx: idx }
      end

      turns = [
        lambda do |_msgs, _tools, _tc, handler|
          handler.on_complete(make_tool_calls(M7_RO_TOOL, 12), 'tool_calls', { 'prompt_tokens' => 10, 'completion_tokens' => 5 })
        end
      ]

      mw, engine, llm = build_mw_and_engine({}, turns)
      status, _headers, body = mw.call(rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'run 12', sessionId: 'm7-conc' })))
      expect(status).to eq(200)

      body.each do |chunk|
        break if chunk.include?('event: tool_start')
      end
      4.times { wave_started.pop }

      body.close
      4.times { release_wave << :go }

      session = engine.send(:get_or_create_session, 'm7-conc')
      expect(wait_until { session.messages.count { |m| m['role'] == 'tool' } == 12 }).to be true
      sleep(0.08)

      expect(executed.length).to eq(4)
      expect(llm.requests.length).to eq(1)

      tool_msgs = session.messages.select { |m| m['role'] == 'tool' }
      expect(tool_msgs.map { |m| m['tool_call_id'] }).to eq((0...12).map { |i| "call_#{i}" })
      cancelled_count = tool_msgs.count { |m| m['content'] == '{"error": "cancelled by user"}' }
      expect(cancelled_count).to eq(8)
    end

    it 'C1.6: checks cancel before the final summary when max_tool_rounds is reached' do
      first_started = Queue.new
      release_first = Queue.new

      DebugAgent.register_tool(M7_RO_TOOL, 'M7 tool', idx: { type: 'integer' }) do |idx:|
        first_started << idx
        release_first.pop
        { idx: idx }
      end

      turns = [
        lambda do |_msgs, _tools, _tc, handler|
          handler.on_complete(make_tool_calls(M7_RO_TOOL, 1), 'tool_calls', nil)
        end
      ]

      llm_cfg = DebugAgent::LLMConfig.new(max_tool_rounds: 1).defaults!
      mw, engine, llm = build_mw_and_engine({ llm: llm_cfg }, turns)
      _status, _headers, body = mw.call(rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'one round', sessionId: 'm7-max-rounds' })))

      body.each { |chunk| break if chunk.include?('event: tool_start') }
      expect(first_started.pop).to eq(0)

      body.close
      release_first << :go

      session = engine.send(:get_or_create_session, 'm7-max-rounds')
      expect(wait_until { session.messages.any? { |m| m['role'] == 'tool' } }).to be true
      sleep(0.08)

      # Only the initial model call ran; the forced final summary call was skipped.
      expect(llm.requests.length).to eq(1)
    end
  end

  describe 'C1.5: SSE heartbeat : ping and write failure detection' do
    it 'emits : ping comment lines while the model is silent and then delivers the reply' do
      DebugAgent::MiddlewareCore.sse_heartbeat_seconds = 0.05

      turns = [
        lambda do |_msgs, _tools, _tc, handler|
          sleep(0.18)
          handler.on_content('late answer')
          handler.on_complete([], 'stop', { 'prompt_tokens' => 4, 'completion_tokens' => 2 })
        end
      ]

      mw, _engine, _llm = build_mw_and_engine({}, turns)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      status, _headers, body = mw.call(rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'slow', sessionId: 'm7-ping' })))
      expect(status).to eq(200)

      chunks = []
      ping_times = []
      body.each do |chunk|
        chunks << chunk
        ping_times << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) if chunk == ": ping\n\n"
      end
      body.close

      expect(ping_times).not_to be_empty
      expect(ping_times.first).to be < 0.15
      joined = chunks.join
      expect(joined).to include(": ping\n\n")
      expect(joined).to include('late answer')
      expect(joined).to include("event: done\ndata: \n\n")
    end

    it 'sets the cancel flag when a : ping write fails on a silent model' do
      DebugAgent::MiddlewareCore.sse_heartbeat_seconds = 0.05
      tool_runs = 0
      DebugAgent.register_tool(M7_RO_TOOL, 'Should not run', idx: { type: 'integer' }) do |idx:|
        tool_runs += 1
        { idx: idx }
      end

      model_finished = Queue.new
      turns = [
        lambda do |_msgs, _tools, _tc, handler|
          sleep(0.20)
          handler.on_complete(make_tool_calls(M7_RO_TOOL, 2), 'tool_calls', nil)
          model_finished << true
        end
      ]

      mw, engine, llm = build_mw_and_engine({}, turns)
      _status, _headers, body = mw.call(rack_env('POST', '/agent/api/chat', body: JSON.generate({ message: 'silent', sessionId: 'm7-ping-fail' })))

      expect do
        body.each do |chunk|
          raise Errno::EPIPE, 'broken pipe' if chunk == ": ping\n\n"
        end
      end.to raise_error(Errno::EPIPE)

      expect(model_finished.pop).to be true
      session = engine.send(:get_or_create_session, 'm7-ping-fail')
      expect(wait_until { session.messages.count { |m| m['role'] == 'tool' } == 2 }).to be true
      sleep(0.05)

      expect(tool_runs).to eq(0)
      expect(llm.requests.length).to eq(1)
      tool_msgs = session.messages.select { |m| m['role'] == 'tool' }
      expect(tool_msgs.map { |m| m['tool_call_id'] }).to eq(%w[call_0 call_1])
      tool_msgs.each do |msg|
        expect(msg['content']).to eq('{"error": "cancelled by user"}')
        expect(JSON.parse(msg['content'])).to eq('error' => 'cancelled by user')
      end
    end
  end

  describe 'C1.4 C1.7: library caller compatibility and Rack::Lint' do
    it 'keeps DebugEngine#chat public signature unchanged (three parameters, no new keyword arg)' do
      expect(DebugAgent::DebugEngine.instance_method(:chat).parameters).to eq(
        [[:req, :message], [:opt, :session_id], [:opt, :callback]]
      )
    end

    it 'leaves direct engine.chat callers with no cancel flag unchanged' do
      engine = engine_with_fake_llm(hardening_config)
      cb = DebugAgent::ChatCallback.new
      completed = false
      cb.define_singleton_method(:on_complete) { completed = true }

      expect { engine.chat('hello', 'm7-lib-normal', cb) }.not_to raise_error
      expect(completed).to be true
      expect(engine.send(:get_or_create_session, 'm7-lib-normal').messages.map { |m| m['content'] }).to eq(%w[hello ok])
    end

    it 'returns normally without raising when middleware SseCallback carries an already-cancelled signal' do
      engine = engine_with_fake_llm(hardening_config)
      sig = DebugAgent::ToolTimeout::CancelSignal.new
      sig.cancel!
      cb = DebugAgent::SseCallback.new(cancel_signal: sig)

      expect { engine.chat('hello', 'm7-lib-cancelled', cb) }.not_to raise_error
      expect(cb.events).to be_empty
      expect(engine.instance_variable_get(:@llm).requests).to be_empty
    end

    if RACK_AVAILABLE
      it 'passes Rack::Lint on a 200 SSE response from POST /api/chat' do
        mw, _engine, _llm = build_mw_and_engine({}, [])
        app = Rack::Lint.new(mw)
        status, headers, body = app.call(Rack::MockRequest.env_for('/agent/api/chat', method: 'POST', input: '{"message":"hi","sessionId":"m7-lint"}'))
        expect(status).to eq(200)
        expect(headers['content-type']).to eq('text/event-stream')
        chunks = []
        body.each { |c| chunks << c }
        body.close
        expect(chunks.join).to include('ok-after-stop', 'event: done')
      end
    end
  end
end

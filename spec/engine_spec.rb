require 'spec_helper'

# Engine-level hardening (session cap, TTL, history cap). The LLM is replaced by
# FakeLLM, so nothing here touches the network.
RSpec.describe DebugAgent::DebugEngine do
  def callback
    DebugAgent::ChatCallback.new
  end

  # Swaps $stderr and $stdout for StringIO objects for the block and returns
  # what was written to each. The once-per-process flag is reset and restored
  # around each example (see the around hook below).
  def with_captured_streams
    original_stderr = $stderr
    original_stdout = $stdout
    captured_err = StringIO.new
    captured_out = StringIO.new
    $stderr = captured_err
    $stdout = captured_out
    yield
    { stderr: captured_err.string, stdout: captured_out.string }
  ensure
    $stderr = original_stderr
    $stdout = original_stdout
  end

  around do |example|
    warned = DebugAgent.instance_variable_get(:@unauthenticated_warned)
    DebugAgent.instance_variable_set(:@unauthenticated_warned, false)
    example.run
  ensure
    DebugAgent.instance_variable_set(:@unauthenticated_warned, warned)
  end

  describe 'session cap' do
    it 'evicts the least-recently-active session beyond max_sessions' do
      engine = engine_with_fake_llm(hardening_config(max_sessions: 2))
      engine.chat('a', 's1', callback)
      engine.chat('b', 's2', callback)
      s1 = engine.send(:get_or_create_session, 's1')
      s2 = engine.send(:get_or_create_session, 's2')

      engine.chat('c', 's3', callback)

      expect(engine.session_count).to eq(2)
      # s2 and s3 survive; s1 (oldest activity) is gone and comes back empty.
      expect(engine.send(:get_or_create_session, 's2')).to equal(s2)
      expect(s2.messages.length).to eq(2)
      fresh = engine.send(:get_or_create_session, 's1')
      expect(fresh).not_to equal(s1)
      expect(fresh.messages).to be_empty
      expect(engine.session_count).to eq(2)
    end

    it 'never evicts when max_sessions is 0' do
      engine = engine_with_fake_llm(hardening_config(max_sessions: 0))
      5.times { |i| engine.chat("m#{i}", "s#{i}", callback) }
      expect(engine.session_count).to eq(5)
    end

    it 'uses the default cap of 200 when unset' do
      engine = engine_with_fake_llm(hardening_config(max_sessions: nil))
      201.times { |i| engine.send(:get_or_create_session, "s#{i}") }
      expect(engine.session_count).to eq(200)
    end
  end

  describe 'session TTL' do
    it 'starts a fresh history after the idle TTL' do
      engine = engine_with_fake_llm(hardening_config(session_ttl_seconds: 60))
      engine.chat('first', 's1', callback)
      engine.send(:get_or_create_session, 's1').last_active_at = Time.now - 120

      engine.chat('second', 's1', callback)

      session = engine.send(:get_or_create_session, 's1')
      expect(session.messages.map { |m| m['content'] }).to eq(%w[second ok])
      expect(session.last_active_at).to be > Time.now - 5
    end

    it 'keeps the history within the TTL' do
      engine = engine_with_fake_llm(hardening_config(session_ttl_seconds: 3600))
      engine.chat('first', 's1', callback)
      engine.chat('second', 's1', callback)
      expect(engine.send(:get_or_create_session, 's1').messages.length).to eq(4)
    end

    it 'never expires when the TTL is 0' do
      engine = engine_with_fake_llm(hardening_config(session_ttl_seconds: 0))
      engine.chat('first', 's1', callback)
      engine.send(:get_or_create_session, 's1').last_active_at = Time.now - (10 * 366 * 24 * 3600)
      engine.chat('second', 's1', callback)
      expect(engine.send(:get_or_create_session, 's1').messages.length).to eq(4)
    end
  end

  describe 'max_history inherited from config' do
    it 'caps stored messages with whole-round trimming' do
      engine = engine_with_fake_llm(hardening_config(max_history_messages: 3))
      engine.chat('first', 's1', callback)
      expect(engine.send(:get_or_create_session, 's1').max_history).to eq(3)

      engine.chat('second', 's1', callback)
      # user, assistant, user, assistant → cut at the user boundary → user, assistant
      expect(roles(engine.send(:get_or_create_session, 's1').messages)).to eq('ua')
    end

    it 'is unlimited when 0 and defaults to 100 when unset' do
      engine = engine_with_fake_llm(hardening_config(max_history_messages: 0))
      engine.chat('first', 's1', callback)
      expect(engine.send(:get_or_create_session, 's1').max_history).to eq(0)

      defaulted = engine_with_fake_llm(hardening_config(max_history_messages: nil))
      defaulted.chat('first', 's1', callback)
      expect(defaulted.send(:get_or_create_session, 's1').max_history).to eq(100)
    end
  end

  describe 'startup warning' do
    it 'emits the unauthenticated warning exactly once, to stderr only, without a key' do
      streams = with_captured_streams do
        3.times { DebugAgent::DebugEngine.new(hardening_config) }
      end

      lines = streams[:stderr].lines.map(&:chomp).reject(&:empty?)
      expect(lines).to eq([DebugAgent::UNAUTHENTICATED_WARNING])
      expect(lines.first).to include('WARNING: DEBUG_AGENT_API_KEY is not set')
      expect(lines.first).to include('safe on localhost only')
      expect(streams[:stdout]).not_to include('DEBUG_AGENT_API_KEY')
    end

    it 'does not emit the unauthenticated warning when a key is configured' do
      streams = with_captured_streams do
        2.times { DebugAgent::DebugEngine.new(hardening_config(api_key: 'k')) }
      end

      expect(streams[:stderr]).not_to include('DEBUG_AGENT_API_KEY')
      expect(streams[:stderr]).to be_empty
      expect(streams[:stdout]).not_to include('DEBUG_AGENT_API_KEY')
    end
  end

  describe 'mutating-tools flag' do
    it 'turns mutating tools off with the default config' do
      DebugAgent.set_allow_mutating_tools(true)
      engine_with_fake_llm(hardening_config)
      expect(DebugAgent.mutating_tools_allowed?).to be(false)
    end

    it 'turns mutating tools on when the config opts in' do
      engine_with_fake_llm(hardening_config(allow_mutating_tools: true))
      expect(DebugAgent.mutating_tools_allowed?).to be(true)
    end

    it 'takes the flag from DEBUG_AGENT_ALLOW_MUTATING_TOOLS at engine start' do
      with_env('DEBUG_AGENT_ALLOW_MUTATING_TOOLS' => 'true') do
        DebugAgent::DebugEngine.new(DebugAgent::Config.from_env)
        expect(DebugAgent.mutating_tools_allowed?).to be(true)
      end
      with_env({}) do
        DebugAgent::DebugEngine.new(DebugAgent::Config.from_env)
        expect(DebugAgent.mutating_tools_allowed?).to be(false)
      end
    end

    it 'hides mutating tools from the schemas handed to the LLM' do
      engine = engine_with_fake_llm(hardening_config)
      engine.chat('gc?', 's1', callback)
      names = engine.instance_variable_get(:@llm).requests.first[:tools].map { |s| s['function']['name'] }
      expect(names).not_to include('trigger_gc', 'force_gc', 'set_log_level', 'clear_cache')
      expect(names).to include('get_gc_stats', 'test_endpoint')
      expect(engine.system_prompt).not_to include('trigger_gc')
    end

    it 'offers mutating tools to the LLM after the opt-in' do
      engine = engine_with_fake_llm(hardening_config(allow_mutating_tools: true))
      engine.chat('gc?', 's1', callback)
      names = engine.instance_variable_get(:@llm).requests.first[:tools].map { |s| s['function']['name'] }
      expect(names).to include('trigger_gc', 'force_gc', 'set_log_level', 'clear_cache')
    end
  end

  describe 'clear_session' do
    it 'clears the history of an existing session' do
      engine = engine_with_fake_llm(hardening_config)
      engine.chat('first', 's1', callback)
      engine.clear_session('s1')
      expect(engine.send(:get_or_create_session, 's1').messages).to be_empty
      expect { engine.clear_session('missing') }.not_to raise_error
    end
  end
end

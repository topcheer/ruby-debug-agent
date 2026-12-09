require 'spec_helper'

RSpec.describe DebugAgent::Config do
  describe '.from_env' do
    it 'applies the documented defaults' do
      with_env({}) do
        config = described_class.from_env
        expect(config.enabled).to be(true)
        expect(config.base_path).to eq('/agent')
        expect(config.api_key).to eq('')
        expect(config.cors_origin).to eq('*')
        expect(config.max_sessions).to eq(200)
        expect(config.session_ttl_seconds).to eq(3600)
        expect(config.max_history_messages).to eq(100)
        expect(config.max_body_bytes).to eq(1_048_576)
        expect(config.rate_limit_per_minute).to eq(60)
        expect(config.allow_mutating_tools).to be(false)
        expect(config.metrics_interval_seconds).to eq(10)
        expect([config.runtime_toggle, config.enabled_file]).to eq([false, ''])
      end
    end

    it 'reads the runtime-switch opt-in and the switch file (both off by default)' do
      with_env({}) { expect(described_class.from_env.runtime_toggle).to be(false) }
      %w[true 1 t TRUE].each do |value|
        with_env('DEBUG_AGENT_RUNTIME_TOGGLE' => value) { expect(described_class.from_env.runtime_toggle).to be(true) }
      end
      %w[false 0 f maybe].each do |value|
        with_env('DEBUG_AGENT_RUNTIME_TOGGLE' => value) { expect(described_class.from_env.runtime_toggle).to be(false) }
      end
      with_env({}) { expect(described_class.from_env.enabled_file).to eq('') }
      with_env('DEBUG_AGENT_ENABLED_FILE' => '/etc/myapp/debug-agent.enabled') do
        expect(described_class.from_env.enabled_file).to eq('/etc/myapp/debug-agent.enabled')
      end
    end

    it 'reads the flight-recorder interval (0 disables; the recorder normalises the rest)' do
      with_env({}) { expect(described_class.from_env.metrics_interval_seconds).to eq(10) }
      with_env('DEBUG_AGENT_METRICS_INTERVAL_SECONDS' => '0') { expect(described_class.from_env.metrics_interval_seconds).to eq(0) }
      with_env('DEBUG_AGENT_METRICS_INTERVAL_SECONDS' => ' 7 ') { expect(described_class.from_env.metrics_interval_seconds).to eq(7) }
      with_env('DEBUG_AGENT_METRICS_INTERVAL_SECONDS' => '3600') { expect(described_class.from_env.metrics_interval_seconds).to eq(3600) }
      with_env('DEBUG_AGENT_METRICS_INTERVAL_SECONDS' => '5000') { expect(described_class.from_env.metrics_interval_seconds).to eq(5000) }
      with_env('DEBUG_AGENT_METRICS_INTERVAL_SECONDS' => 'abc') { expect(described_class.from_env.metrics_interval_seconds).to eq(10) }
      with_env('DEBUG_AGENT_METRICS_INTERVAL_SECONDS' => '-1') { expect(described_class.from_env.metrics_interval_seconds).to eq(10) }
    end

    it 'reads the mutating-tools opt-in from the environment (default false)' do
      with_env({}) { expect(described_class.from_env.allow_mutating_tools).to be(false) }
      %w[true 1 t TRUE].each do |value|
        with_env('DEBUG_AGENT_ALLOW_MUTATING_TOOLS' => value) { expect(described_class.from_env.allow_mutating_tools).to be(true) }
      end
      %w[false 0 f maybe].each do |value|
        with_env('DEBUG_AGENT_ALLOW_MUTATING_TOOLS' => value) { expect(described_class.from_env.allow_mutating_tools).to be(false) }
      end
      with_env('DEBUG_AGENT_ALLOW_MUTATING_TOOLS' => 'yes') { expect(described_class.from_env.allow_mutating_tools).to be(false) }
    end

    it 'reads every hardening field from the environment' do
      with_env(
        'DEBUG_AGENT_ENABLED' => 'false',
        'DEBUG_AGENT_API_KEY' => 'k',
        'DEBUG_AGENT_CORS_ORIGIN' => 'https://ops.example.com',
        'DEBUG_AGENT_MAX_SESSIONS' => '0',
        'DEBUG_AGENT_SESSION_TTL_SECONDS' => '0',
        'DEBUG_AGENT_MAX_HISTORY' => '7',
        'DEBUG_AGENT_MAX_BODY_BYTES' => '123',
        'DEBUG_AGENT_RATE_LIMIT' => '1000'
      ) do
        config = described_class.from_env
        expect([config.enabled, config.api_key, config.cors_origin]).to eq([false, 'k', 'https://ops.example.com'])
        expect([config.max_sessions, config.session_ttl_seconds, config.max_history_messages]).to eq([0, 0, 7])
        expect([config.max_body_bytes, config.rate_limit_per_minute]).to eq([123, 1000])
      end
    end

    it 'falls back to the default for malformed or negative integers' do
      with_env('DEBUG_AGENT_RATE_LIMIT' => 'abc') { expect(described_class.from_env.rate_limit_per_minute).to eq(60) }
      with_env('DEBUG_AGENT_RATE_LIMIT' => '-1') { expect(described_class.from_env.rate_limit_per_minute).to eq(60) }
      with_env('DEBUG_AGENT_RATE_LIMIT' => '') { expect(described_class.from_env.rate_limit_per_minute).to eq(60) }
      with_env('DEBUG_AGENT_RATE_LIMIT' => ' 5 ') { expect(described_class.from_env.rate_limit_per_minute).to eq(5) }
      with_env('DEBUG_AGENT_MAX_SESSIONS' => 'abc') { expect(described_class.from_env.max_sessions).to eq(200) }
    end

    it 'parses the enabled flag like Go strconv.ParseBool' do
      %w[false 0 f FALSE].each do |value|
        with_env('DEBUG_AGENT_ENABLED' => value) { expect(described_class.from_env.enabled).to be(false) }
      end
      %w[true 1 t TRUE].each do |value|
        with_env('DEBUG_AGENT_ENABLED' => value) { expect(described_class.from_env.enabled).to be(true) }
      end
      with_env('DEBUG_AGENT_ENABLED' => 'maybe') { expect(described_class.from_env.enabled).to be(true) }
    end
  end

  describe 'optional hardening fields' do
    it 'fills in the defaults when constructed without them' do
      config = described_class.new(enabled: true, base_path: '/agent', llm: DebugAgent::LLMConfig.new.defaults!)
      expect(config.api_key).to eq('')
      expect(config.cors_origin).to eq('*')
      expect(config.max_sessions).to eq(200)
      expect(config.session_ttl_seconds).to eq(3600)
      expect(config.max_history_messages).to eq(100)
      expect(config.max_body_bytes).to eq(1_048_576)
      expect(config.rate_limit_per_minute).to eq(60)
      expect(config.allow_mutating_tools).to eq(false)
      expect(config.metrics_interval_seconds).to eq(10)
      expect(described_class.new.enabled).to be(true)
    end

    it 'keeps an explicit mutating-tools opt-in' do
      expect(described_class.new(allow_mutating_tools: true).allow_mutating_tools).to be(true)
      expect(described_class.new(allow_mutating_tools: nil).allow_mutating_tools).to be(false)
    end

    it 'keeps explicit zeros and explicit nils' do
      config = described_class.new(max_sessions: 0, session_ttl_seconds: 0, max_history_messages: 0, max_body_bytes: 0, rate_limit_per_minute: 0)
      expect([config.max_sessions, config.session_ttl_seconds, config.max_history_messages, config.max_body_bytes, config.rate_limit_per_minute]).to eq([0, 0, 0, 0, 0])
      expect(described_class.new(enabled: nil).enabled).to be(true)
    end

    it 'keeps the legacy member order' do
      expect(described_class.members.first(3)).to eq(%i[enabled base_path llm])
    end
  end

  describe 'secret handling' do
    let(:config) do
      described_class.new(
        api_key: 'top-secret',
        llm: DebugAgent::LLMConfig.new(api_key: 'llm-secret', base_url: 'https://llm.example', model: 'm')
      )
    end

    it 'never serializes api_key' do
      expect(config.to_h).not_to have_key(:api_key)
      expect(JSON.parse(config.to_json)).not_to have_key('api_key')
      expect(config.inspect).not_to include('top-secret')
      expect(config.to_h.values).not_to include('top-secret')
    end

    it 'redacts the nested LLM api key' do
      expect(config.to_h[:llm].to_h[:api_key]).to eq('[REDACTED]')
      expect(JSON.parse(config.to_json)['llm']['api_key']).to eq('[REDACTED]')
      expect(config.inspect).not_to include('llm-secret')
    end

    it 'still exposes the key to the middleware through the accessor' do
      expect(config.api_key).to eq('top-secret')
      expect(config[:api_key]).to eq('top-secret')
    end
  end
end

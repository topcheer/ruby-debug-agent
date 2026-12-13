# Shared setup for the debug-agent test suite. No test talks to a real LLM:
# engines either receive a FakeLLM or the middleware receives a FakeEngine.
$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))

require 'debug_agent'
require 'json'
require 'stringio'

# Rack is optional: the middleware is exercised with hand-built Rack env hashes.
# When rack is installed (CI installs it via sinatra) the Rack::MockRequest and
# Rack::Utils.secure_compare paths are covered as well.
begin
  require 'rack'
  RACK_AVAILABLE = true
rescue LoadError
  RACK_AVAILABLE = false
end

module HardeningSpecHelpers
  # Deterministic config (no env) with tiny limits, mirroring the Go
  # hardeningConfig test helper.
  def hardening_config(overrides = {})
    DebugAgent::Config.new({
      enabled: true,
      base_path: '/agent',
      api_key: '',
      cors_origin: '*',
      max_body_bytes: 64,
      rate_limit_per_minute: 0
    }.merge(overrides))
  end

  def rack_header_key(name)
    key = name.upcase.tr('-', '_')
    key.start_with?('CONTENT_') ? key : "HTTP_#{key}"
  end

  # Hand-built Rack env ( Rack::MockRequest.env_for equivalent ).
  def rack_env(method, path, body: nil, headers: {}, remote_addr: '198.51.100.7:4444', query: '', content_length: true)
    env = {
      'REQUEST_METHOD' => method,
      'PATH_INFO' => path,
      'QUERY_STRING' => query,
      'SCRIPT_NAME' => '',
      'rack.url_scheme' => 'http',
      'SERVER_NAME' => 'localhost',
      'SERVER_PORT' => '80',
      'REMOTE_ADDR' => remote_addr,
      'rack.input' => StringIO.new(body.to_s)
    }
    env['CONTENT_LENGTH'] = body.to_s.bytesize.to_s if content_length && !body.nil?
    headers.each { |name, value| env[rack_header_key(name)] = value }
    env
  end

  # Both mount points (the RackMiddleware class and the Middleware lambda) share
  # MiddlewareCore, so every hardening behaviour is asserted through both.
  MOUNT_KINDS = [:class, :lambda].freeze

  def build_handler(kind, app, config)
    case kind
    when :class
      DebugAgent::RackMiddleware.new(app, config)
    when :lambda
      DebugAgent::Middleware.new(app, config)
    else
      raise ArgumentError, "unknown mount kind #{kind}"
    end
  end

  # => [status, headers, body_string]
  def request(handler, env)
    status, headers, body = handler.call(env)
    chunks = []
    body.each { |chunk| chunks << chunk } if body.respond_to?(:each)
    [status, headers, chunks.join]
  end

  def json_body(body)
    JSON.parse(body)
  end

  def downstream_app
    calls = []
    app = lambda do |env|
      calls << env['PATH_INFO']
      [200, { 'content-type' => 'text/plain' }, ['downstream']]
    end
    [app, calls]
  end

  # Stand-in for DebugEngine: records calls, never touches an LLM.
  class FakeEngine
    attr_reader :chats, :cleared, :callbacks

    def initialize
      @chats = []
      @cleared = []
      @callbacks = []
    end

    def chat(message, session_id, callback)
      @chats << [message, session_id]
      @callbacks << callback
      callback.on_content('pong')
      callback.on_complete
    end

    def clear_session(session_id)
      @cleared << session_id
    end

    def tools
      DebugAgent::REGISTRY
    end
  end

  # Stand-in for LLMClient: completes immediately without any network I/O.
  class FakeLLM
    attr_reader :requests

    def initialize
      @requests = []
    end

    def chat_stream_raw(messages, tools, tool_choice, handler)
      @requests << { messages: messages, tools: tools, tool_choice: tool_choice }
      handler.on_content('ok')
      handler.on_complete([], 'stop', { 'prompt_tokens' => 1, 'completion_tokens' => 1 })
    end

    def chat(messages, tools = nil)
      { 'choices' => [{ 'message' => { 'content' => 'summary' } }] }
    end
  end

  # Engine whose chat raises - used to prove the SSE error path.
  class ExplodingEngine < FakeEngine
    def chat(*)
      raise 'kaboom'
    end
  end

  def engine_with_fake_llm(config)
    engine = DebugAgent::DebugEngine.new(config)
    engine.instance_variable_set(:@llm, FakeLLM.new)
    engine
  end

  def roles(messages)
    messages.map { |m| m['role'][0] }.join
  end

  CONFIG_ENV_KEYS = %w[
    DEBUG_AGENT_ENABLED DEBUG_AGENT_BASE_PATH DEBUG_AGENT_API_KEY DEBUG_AGENT_CORS_ORIGIN
    DEBUG_AGENT_MAX_SESSIONS DEBUG_AGENT_SESSION_TTL_SECONDS DEBUG_AGENT_MAX_HISTORY
    DEBUG_AGENT_MAX_BODY_BYTES DEBUG_AGENT_RATE_LIMIT DEBUG_AGENT_TRUSTED_PROXIES DEBUG_AGENT_TOOL_TIMEOUT_SECONDS
    DEBUG_AGENT_TOOL_RESULT_MAX_CHARS DEBUG_AGENT_ALLOW_MUTATING_TOOLS
    DEBUG_AGENT_METRICS_INTERVAL_SECONDS
    DEBUG_AGENT_RUNTIME_TOGGLE DEBUG_AGENT_ENABLED_FILE
    LLM_BASE_URL LLM_API_KEY OPENAI_API_KEY LLM_MODEL
  ].freeze

  # Clears every agent/LLM env var, sets +vars+ for the block, restores afterwards.
  def with_env(vars)
    saved = CONFIG_ENV_KEYS.each_with_object({}) { |key, h| h[key] = ENV[key] }
    CONFIG_ENV_KEYS.each { |key| ENV.delete(key) }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    CONFIG_ENV_KEYS.each { |key| saved[key].nil? ? ENV.delete(key) : ENV[key] = saved[key] }
  end

  # Sets +vars+ on top of the current environment for the block.
  def stub_env(vars)
    saved = vars.keys.each_with_object({}) { |key, h| h[key] = ENV[key] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    vars.each_key { |key| saved[key].nil? ? ENV.delete(key) : ENV[key] = saved[key] }
  end
end

RSpec.configure do |config|
  config.include HardeningSpecHelpers
  config.expect_with(:rspec) do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end
  config.disable_monkey_patching!
  config.order = :random

  # The mutating-tools flag and the runtime switch are process-global (one
  # gates the global registry, the other every agent entry point), so an
  # opt-in example must not leak into whichever example runs next; the switch
  # reset also stops a switch-file poller an example may have started.
  config.around(:each) do |example|
    example.run
  ensure
    DebugAgent.set_allow_mutating_tools(false)
    DebugAgent.set_default_tool_timeout(nil)
    DebugAgent.set_default_tool_result_max_chars(nil)
    DebugAgent::RuntimeSwitch.reset(false)
  end
end

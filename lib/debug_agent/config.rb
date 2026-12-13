require 'json'

module DebugAgent
  LLMConfig = Struct.new(
    :base_url, :api_key, :model, :temperature, :max_tokens,
    :max_tool_rounds, :timeout_seconds, :max_retries,
    :retry_base_delay_ms, :retry_max_delay_ms, :context_window_tokens,
    keyword_init: true
  ) do
    def defaults!
      self.base_url            ||= ENV.fetch('LLM_BASE_URL', 'https://open.bigmodel.cn/api/coding/paas/v4')
      self.api_key             ||= ENV.fetch('LLM_API_KEY', ENV.fetch('OPENAI_API_KEY', ''))
      self.model               ||= ENV.fetch('LLM_MODEL', 'glm-5.2')
      self.temperature         ||= 0.3
      self.max_tokens          ||= 4096
      self.max_tool_rounds     ||= 25
      self.timeout_seconds     ||= 120
      self.max_retries         ||= 3
      self.retry_base_delay_ms ||= 1000
      self.retry_max_delay_ms  ||= 30000
      self.context_window_tokens ||= 100_000
      self
    end

    # The LLM api key is a secret: keep it out of inspect/serialization output.
    def to_h
      super.tap { |h| h[:api_key] = '[REDACTED]' unless h[:api_key].to_s.empty? }
    end

    def to_json(*args)
      to_h.to_json(*args)
    end

    def inspect
      fields = to_h.map { |field, value| "#{field}=#{value.inspect}" }
      "#<struct #{self.class.name} #{fields.join(', ')}>"
    end
  end

  # Agent configuration, env-driven (see Config.from_env).
  #
  # Hardening fields:
  #   api_key               non-empty → UI and all /api/* require the key
  #   cors_origin           Access-Control-Allow-Origin (see MiddlewareCore.cors_headers)
  #   max_sessions          session table cap (LRU eviction); 0 = unlimited
  #   session_ttl_seconds   idle > ttl → fresh history on next use; 0 = never
  #   max_history_messages  stored messages per session (whole rounds); 0 = unlimited
  #   max_body_bytes        POST body limit (413 beyond)
  #   rate_limit_per_minute POST /api/chat per client IP; 0 = unlimited
  #   allow_mutating_tools  true → tools with side effects (trigger_gc,
  #                          set_log_level, clear_cache, non-GET/HEAD/OPTIONS
  #                          test_endpoint requests) are offered and run.
  #                          false (default) → hidden from the LLM and refused.
  #   metrics_interval_seconds  cadence of the flight recorder that feeds
  #                          get_metric_history / get_metric_trends (default
  #                          10; 720 samples are kept, 2 hours at the default).
  #                          0 disables sampling; the tools then say so.
  #   runtime_toggle         true → the agent has a process-wide on/off gate that
  #                          can be switched while the process runs, through
  #                          DebugAgent.set_enabled / enabled? and a switch
  #                          file (enabled_file). false (default) → the gate is
  #                          always open and the programmatic switch is a no-op.
  #                          DEBUG_AGENT_ENABLED=false stays a hard-off either way.
  #   enabled_file           Path of the switch file (read only with the opt-in):
  #                          polled once a second, content true/false, 1/0,
  #                          yes/no, on/off, enabled/disabled. It decides the
  #                          initial state; empty (default) = no file polling.
  #   trusted_proxies        Additional reverse-proxy IPs/CIDRs (beyond loopback
  #                          and private networks) whose X-Forwarded-For headers
  #                          are trusted when resolving the client IP for rate
  #                          limiting (DEBUG_AGENT_TRUSTED_PROXIES).
  #   tool_timeout_seconds   Default per-tool execution deadline in seconds
  #                          (DEBUG_AGENT_TOOL_TIMEOUT_SECONDS, default 30.0).
  #   tool_result_max_chars   Maximum size of a tool result in characters before
  #                          it is trimmed by shape (DEBUG_AGENT_TOOL_RESULT_MAX_CHARS,
  #                          default 12000, clamped to 1000..100000).
  #
  # Every field is optional: a nil value falls back to DEFAULTS.
  Config = Struct.new(
    :enabled, :base_path, :llm,
    :api_key, :cors_origin, :max_sessions, :session_ttl_seconds,
    :max_history_messages, :max_body_bytes, :rate_limit_per_minute,
    :allow_mutating_tools, :metrics_interval_seconds,
    :runtime_toggle, :enabled_file, :trusted_proxies,
    :tool_timeout_seconds, :tool_result_max_chars,
    keyword_init: true
  ) do
    def self.from_env
      new(
        enabled: env_bool('DEBUG_AGENT_ENABLED', true),
        base_path: ENV.fetch('DEBUG_AGENT_BASE_PATH', '/agent'),
        api_key: ENV.fetch('DEBUG_AGENT_API_KEY', ''),
        cors_origin: ENV.fetch('DEBUG_AGENT_CORS_ORIGIN', '*'),
        max_sessions: env_int('DEBUG_AGENT_MAX_SESSIONS', 200),
        session_ttl_seconds: env_int('DEBUG_AGENT_SESSION_TTL_SECONDS', 3600),
        max_history_messages: env_int('DEBUG_AGENT_MAX_HISTORY', 100),
        max_body_bytes: env_int('DEBUG_AGENT_MAX_BODY_BYTES', 1_048_576),
        rate_limit_per_minute: env_int('DEBUG_AGENT_RATE_LIMIT', 60),
        allow_mutating_tools: env_bool('DEBUG_AGENT_ALLOW_MUTATING_TOOLS', false),
        metrics_interval_seconds: env_int('DEBUG_AGENT_METRICS_INTERVAL_SECONDS', 10),
        runtime_toggle: env_bool('DEBUG_AGENT_RUNTIME_TOGGLE', false),
        enabled_file: ENV.fetch('DEBUG_AGENT_ENABLED_FILE', '').to_s.strip,
        trusted_proxies: env_list('DEBUG_AGENT_TRUSTED_PROXIES'),
        tool_timeout_seconds: ToolTimeout.tool_timeout_from_env,
        tool_result_max_chars: ResultFormatter.budget_from_env,
        llm: LLMConfig.new.defaults!
      )
    end

    # Comma-separated string list env value (trimmed, blanks dropped).
    def self.env_list(key)
      normalize_string_list(ENV[key])
    end

    def self.normalize_string_list(raw)
      items =
        case raw
        when nil then []
        when String then raw.split(',')
        when Array then raw.flat_map { |v| v.to_s.split(',') }
        else []
        end
      items.map { |s| s.to_s.strip }.reject(&:empty?).freeze
    end

    # Integer env value; unset, malformed or negative values fall back to the
    # default (0 is valid and means "unlimited" / "off").
    def self.env_int(key, default)
      raw = ENV[key]
      return default if raw.nil? || raw.strip.empty?

      n = Integer(raw.strip, 10)
      n.negative? ? default : n
    rescue ArgumentError
      default
    end

    # Boolean env value (same spellings as Go's strconv.ParseBool); unset or
    # unparseable values fall back to the default.
    def self.env_bool(key, default)
      raw = ENV[key]
      return default if raw.nil? || raw.strip.empty?

      case raw.strip.downcase
      when 'true', '1', 't' then true
      when 'false', '0', 'f' then false
      else default
      end
    end

    # Fields a caller leaves out (nil) get their default, so configs built
    # before the hardening fields existed keep the default behaviour.
    def initialize(*args, &block)
      super
      Config::DEFAULTS.each { |field, value| self[field] = value if self[field].nil? }
      self.trusted_proxies = Config.normalize_string_list(self.trusted_proxies)
      @parsed_trusted_proxies_src = self.trusted_proxies
      @parsed_trusted_proxies = ClientIP.parse_trusted_proxies(self.trusted_proxies)
      self.tool_timeout_seconds = ToolTimeout.parse_timeout_seconds(
        self.tool_timeout_seconds,
        ToolTimeout::DEFAULT_TOOL_TIMEOUT_SECONDS
      )
      self.tool_result_max_chars = ResultFormatter.parse_budget(self.tool_result_max_chars)
      self.llm = LLMConfig.new.defaults! if self.llm.nil?
    end

    # Pre-parsed IPAddr networks for trusted_proxies (parsed once at startup).
    def parsed_trusted_proxies
      if @parsed_trusted_proxies.nil? || !@parsed_trusted_proxies_src.equal?(self.trusted_proxies)
        @parsed_trusted_proxies_src = self.trusted_proxies
        @parsed_trusted_proxies = ClientIP.parse_trusted_proxies(self.trusted_proxies)
      end
      @parsed_trusted_proxies
    end

    # The agent api key is a secret: it is never included in to_h / to_json /
    # inspect output.
    def to_h
      members.each_with_object({}) do |field, hash|
        hash[field] = self[field] unless field == :api_key
      end
    end

    def to_json(*args)
      to_h.to_json(*args)
    end

    def inspect
      fields = to_h.map { |field, value| "#{field}=#{value.inspect}" }
      "#<struct #{self.class.name} #{fields.join(', ')}>"
    end
  end

  Config::DEFAULTS = {
    enabled: true,
    base_path: '/agent',
    api_key: '',
    cors_origin: '*',
    max_sessions: 200,
    session_ttl_seconds: 3600,
    max_history_messages: 100,
    max_body_bytes: 1_048_576,
    rate_limit_per_minute: 60,
    allow_mutating_tools: false,
    metrics_interval_seconds: 10,
    runtime_toggle: false,
    enabled_file: '',
    trusted_proxies: [].freeze,
    tool_timeout_seconds: ToolTimeout::DEFAULT_TOOL_TIMEOUT_SECONDS,
    tool_result_max_chars: ResultFormatter::DEFAULT_BUDGET
  }.freeze
end

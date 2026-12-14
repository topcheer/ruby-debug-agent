module DebugAgent
  # Registry of auth configurations (Devise, Warden, OmniAuth, Rack auth).
  #
  #   DebugAgent.register_auth_config(:api_key, { strategy: 'X-API-Key', secret_present: true })
  @auth_configs = {}

  # Registry of session stores (Rack::Session, ActiveRecord::Session, custom).
  #
  #   DebugAgent.register_session_store(:rack_session, env['rack.session'])
  @session_stores = {}

  class << self
    attr_reader :auth_configs, :session_stores

    def register_auth_config(name, config)
      @auth_configs[name.to_s] = config
    end

    def register_session_store(name, store)
      @session_stores[name.to_s] = store
    end
  end

  register_tool('get_auth_config',
                'List registered auth configurations (Devise, Warden, OmniAuth, Rack auth). ' \
                'Shows strategy, whether a secret is present, and token expiry') do |name: nil|
    # Auto-detect from loaded gems when nothing is registered
    if auth_configs.empty?
      auto = {}
      if defined?(::Devise)
        auto['Devise'] = {
          strategy: 'Devise',
          secret_present: defined?(Devise.secret_key) && !Devise.secret_key.to_s.empty?,
          models: (Devise.mappings.keys.map(&:to_s) rescue []),
          token_expiry: nil
        }
      end
      if defined?(::Warden)
        auto['Warden'] = {
          strategy: 'Warden',
          secret_present: !!(Warden::Manager.respond_to?(:secret) rescue false),
          default_strategies: (Warden::Config.new.default_strategies rescue []),
          token_expiry: nil
        }
      end
      if defined?(::OmniAuth)
        auto['OmniAuth'] = {
          strategy: 'OmniAuth',
          providers: (OmniAuth.strategies.map(&:to_s) rescue []),
          secret_present: !!(OmniAuth.configuration rescue nil),
          token_expiry: nil
        }
      end
      if auto.any?
        next { auth_configs: auto, source: 'auto-detected' }
      end
      next { error: 'No auth configs registered. Call DebugAgent.register_auth_config(:name, config).' }
    end

    targets = name ? { name.to_s => auth_configs[name.to_s] } : auth_configs
    targets = targets.reject { |_, c| c.nil? }
    next { error: "No auth config registered under '#{name}'" } if targets.empty?

    results = targets.map do |cfg_name, cfg|
      begin
        if cfg.is_a?(Hash)
          sanitized_cfg = Sanitizer.sanitize(cfg)
          normalized = {
            name: cfg_name,
            strategy: sanitized_cfg[:strategy] || sanitized_cfg['strategy'],
            secret_present: sanitized_cfg.key?(:secret_present) ? sanitized_cfg[:secret_present] : sanitized_cfg['secret_present'],
            token_expiry: sanitized_cfg[:token_expiry] || sanitized_cfg['token_expiry']
          }.merge(sanitized_cfg.reject { |k, _| %i[strategy secret_present token_expiry].include?(k.to_sym) })
          normalized
        else
          { name: cfg_name, type: cfg.class.name, raw: Sanitizer.sanitize_inspect(cfg.inspect) }
        end
      rescue => e
        { name: cfg_name, error: Sanitizer.sanitize_string(e.message) }
      end
    end

    { auth_configs: results }
  rescue => e
    { error: e.message }
  end

  register_tool('get_active_sessions',
                'List active sessions from registered session stores ' \
                '(Rack::Session, ActiveRecord::Session). ' \
                'Shows session ID (hashed), user, creation, and expiry',
                name: { type: 'string', description: 'Only this registered store (kept for callers that used it)', required: false },
                store_name: { type: 'string', description: 'Only this registered store (omitted: every registered store)', required: false }) do |name: nil, store_name: nil|
    selected = store_name || name
    if session_stores.empty?
      next {
        total_sessions: 0,
        stores: [],
        session_stores: [],
        message: 'No session stores registered. Call DebugAgent.register_session_store(:name, store).'
      }
    end

    targets = selected ? { selected.to_s => session_stores[selected.to_s] } : session_stores
    targets = targets.reject { |_, s| s.nil? }
    if targets.empty?
      next {
        total_sessions: 0,
        stores: [],
        session_stores: [],
        message: "No session store registered under '#{selected}'. Registered: #{session_stores.keys.join(', ')}"
      }
    end

    results = targets.map do |store_name_, store|
      begin
        introspect_session_store(store_name_, store)
      rescue => e
        { name: store_name_, error: e.message }
      end
    end

    # The contract's view of each store (M8): active_count and sessions, next to
    # the introspection detail the tool always returned under session_stores.
    stores = results.map do |info|
      sessions = if info[:sessions]
                   info[:sessions]
                 elsif info[:session_id]
                   [{ session_id: info[:session_id] }]
                 end
      {
        name: info[:name],
        active_count: info[:session_count].is_a?(Integer) ? info[:session_count] : nil,
        sessions: sessions,
        error: info[:error]
      }.merge(info.reject { |k, _| %i[name session_count sessions error].include?(k) })
    end

    {
      total_sessions: stores.sum { |s| s[:active_count] || 0 },
      stores: stores,
      session_stores: results,
      message: nil
    }
  rescue => e
    { error: e.message }
  end

  register_tool('get_cors_config',
                'Show CORS settings: the host\'s Rack::Cors rules (origins, methods, headers, ' \
                'expose_headers, credentials, max_age) or, when the host has none, the debug agent\'s own policy') do
    # Find Rack::Cors middleware in the app middleware stack. The report keeps
    # {middleware, args}; the class and arguments are kept apart for reading the
    # rule fields, so no host object ends up in the result.
    cors_rules = []
    entries = []

    if app && app.respond_to?(:middleware)
      app.middleware.each do |middleware_entry|
        if middleware_entry.is_a?(Array)
          middleware_class = middleware_entry.first
          args = middleware_entry.drop(1)
        elsif middleware_entry.respond_to?(:klass)
          middleware_class = middleware_entry.klass
          args = middleware_entry.respond_to?(:args) ? middleware_entry.args : []
        else
          middleware_class = middleware_entry
          args = []
        end
        cors_name = middleware_class.respond_to?(:name) ? middleware_class.name.to_s : middleware_class.to_s
        cors_name = middleware_class.to_s if cors_name.empty?
        next unless cors_name.include?('Cors')

        cors_rules << { middleware: cors_name, args: args.inspect }
        entries << [middleware_class, args.reject { |a| a.is_a?(Proc) }]
      end
    end

    # Try Rack::Cors introspection
    if defined?(::Rack::Cors)
      begin
        rack_cors = ::Rack::Cors
        cors_rules << { middleware: 'Rack::Cors', version: rack_cors.respond_to?(:VERSION) ? rack_cors::VERSION : 'unknown' }
      rescue => e
        cors_rules << { middleware: 'Rack::Cors', error: e.message }
      end
    end

    if cors_rules.empty?
      policy = agent_cors_policy
      next policy.merge(
        detected: false,
        source: 'debug-agent',
        message: policy[:message] || 'No CORS configuration detected in the host (no Rack::Cors middleware found). ' \
                 'The fields describe the debug agent\'s own policy (DEBUG_AGENT_CORS_ORIGIN).',
        cors_enabled: false,
        rules: []
      )
    end

    fields = cors_fields(entries)
    if fields
      source = 'Rack::Cors'
      message = nil
    else
      fields = agent_cors_policy
      source = 'debug-agent'
      message = 'Rack::Cors middleware is configured but its rules could not be read (they may be set in a ' \
                 'configure block). The fields describe the debug agent\'s own policy.'
    end

    {
      detected: fields[:origins].any? || source == 'Rack::Cors',
      source: source,
      origins: fields[:origins],
      allow_all_origins: fields[:allow_all_origins],
      methods: fields[:methods],
      headers: fields[:headers],
      expose_headers: fields[:expose_headers],
      allow_credentials: fields[:allow_credentials],
      max_age: fields[:max_age],
      message: message,
      cors_enabled: true,
      rules: cors_rules
    }
  rescue => e
    { error: e.message }
  end

  # The debug agent's own CORS policy (M8 get_cors_config): the wildcard unless an
  # API key is set, then same-origin only (no Access-Control-Allow-Origin).
  def self.agent_cors_policy
    config = Config.from_env
    origin = config.cors_origin.to_s
    origin = '*' if origin.empty?
    closed = origin == '*' && !config.api_key.to_s.empty?

    {
      origins: closed ? [] : [origin],
      allow_all_origins: origin == '*' && !closed,
      methods: MiddlewareCore::CORS_METHODS.split(',').map(&:strip),
      headers: MiddlewareCore::CORS_ALLOW_HEADERS.split(',').map(&:strip),
      expose_headers: [],
      allow_credentials: false,
      max_age: nil,
      message: closed ? 'DEBUG_AGENT_API_KEY is set with the wildcard origin: the agent answers same-origin only ' \
                        '(no CORS headers); set DEBUG_AGENT_CORS_ORIGIN to allow other origins.' : nil
    }
  end

  # Reads the contract's CORS fields from the Rack::Cors entries the middleware
  # scan found: Hash arguments (the options, or a Hash held under a key such as
  # :allow), else the rule list of a fresh instance of the class (Rack::Cors keeps
  # its rules on the instance). nil when no field could be read.
  def self.cors_fields(entries)
    hashes = []
    entries.each do |_klass, args|
      Array(args).each do |arg|
        next unless arg.is_a?(Hash)

        hashes << arg
        hashes.concat(arg.values.grep(Hash))
      end
    end

    if hashes.empty?
      rules = entries.filter_map do |klass, args|
        next unless klass.respond_to?(:new)

        begin
          klass.new(->(_env) { [200, {}, []] }, *Array(args))
        rescue StandardError
          nil
        end
      end.flat_map { |inst| Array(inst.respond_to?(:rules) ? inst.rules : inst.instance_variable_get(:@rules)) }
      rules.each do |rule|
        next unless rule.respond_to?(:origins) || rule.is_a?(Hash)

        hashes << rule
      end
    end
    return nil if hashes.empty?

    merged = { origins: [], methods: [], headers: [], expose_headers: [], credentials: [], max_age: [] }
    hashes.each do |h|
      %i[origins methods headers expose_headers].each do |key|
        value = cors_value(h, key)
        merged[key].concat(cors_list(value)) unless value.nil?
      end
      cred = cors_value(h, :credentials)
      cred = cors_value(h, :allow_credentials) if cred.nil?
      merged[:credentials] << cred unless cred.nil?
      age = cors_value(h, :max_age)
      merged[:max_age] << age unless age.nil?
    end
    return nil if merged.values.all?(&:empty?)

    methods = merged[:methods].map { |m| m.to_s.upcase }.uniq
    methods = %w[GET POST OPTIONS] if methods.empty?
    {
      origins: merged[:origins].map(&:to_s).uniq,
      allow_all_origins: merged[:origins].map(&:to_s).include?('*'),
      methods: methods,
      headers: merged[:headers].map { |h| %w[any *].include?(h.to_s) ? '*' : h.to_s }.uniq,
      expose_headers: merged[:expose_headers].map(&:to_s).uniq,
      allow_credentials: merged[:credentials].any? && merged[:credentials].all? { |c| c == true },
      max_age: merged[:max_age].map(&:to_i).max
    }
  end

  def self.cors_value(hash, key)
    return hash[key] if hash.is_a?(Hash) && hash.key?(key)
    return hash[key.to_s] if hash.is_a?(Hash) && hash.key?(key.to_s)
    return nil unless hash.respond_to?(key)

    hash.public_send(key)
  rescue StandardError
    nil
  end

  def self.cors_list(value)
    case value
    when Array then value
    when String then value.split(/[,\s]+/).reject(&:empty?)
    else [value]
    end
  end

  # --- Helpers ---

  def self.introspect_session_store(store_name, store)
    info = { name: store_name, type: store.class.name }

    # Rack::Session::Abstract::SessionHash or similar
    if store.respond_to?(:to_hash)
      begin
        data = store.to_hash
        info[:session_count] = data.size
        info[:keys] = data.keys.first(50).map { |k| Sanitizer.sanitize_string(k.to_s) }
        info[:has_user] = data.key?('user_id') || data.key?(:user_id) || data.key?('user')
      rescue
        info[:session_count] = 'unable to read'
      end
    end

    # ActiveRecord::SessionStore, an AR scope, or a plain list of session records
    if store.respond_to?(:all)
      begin
        sessions = ToolTimeout.run_io(5.0, label: "session store '#{store_name}'") { store.all.to_a }
        info[:session_count] = sessions.size
        info[:sessions] = sessions.first(20).map { |sess| session_entry(sess) }
      rescue
        info[:session_count] = 'unable to read'
      end
    elsif store.is_a?(Array)
      info[:session_count] = store.size
      info[:sessions] = store.first(20).map { |sess| session_entry(sess) }
    end

    # Generic session store with session_id method
    if store.respond_to?(:session_id)
      begin
        info[:session_id] = Sanitizer.hash_session_id(store.session_id)
      rescue
        # ignore
      end
    end

    info
  end

  # One session record in the contract's shape (M8 get_active_sessions): the raw
  # session identifier is never returned, only its 8-character SHA-256 prefix.
  def self.session_entry(sess)
    hash = sess.is_a?(Hash) ? sess : nil
    raw_sid = if sess.respond_to?(:session_id)
                sess.session_id
              elsif hash
                hash['session_id'] || hash[:session_id]
              elsif sess.respond_to?(:id)
                sess.id
              end
    data = if sess.respond_to?(:data)
             sess.data
           elsif hash
             hash
           end
    user = data.is_a?(Hash) ? (data['user_id'] || data[:user_id] || data['user'] || data[:user]) : nil
    {
      session_id: Sanitizer.hash_session_id(raw_sid),
      user: Sanitizer.sanitize(user),
      created_at: rfc3339(sess.respond_to?(:created_at) ? sess.created_at : nil),
      expires_at: rfc3339(sess.respond_to?(:expires_at) ? sess.expires_at : nil)
    }
  end

  def self.rfc3339(time)
    return nil if time.nil?
    return time.utc.iso8601 if time.respond_to?(:utc)
    return time.iso8601 if time.respond_to?(:iso8601)

    time.to_s
   rescue StandardError
    nil
  end
end

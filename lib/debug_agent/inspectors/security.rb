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
                'Show CORS settings (Rack::Cors config: allowed origins, methods, headers)') do
    # Try to find Rack::Cors middleware in the app middleware stack
    cors_rules = []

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
        next unless middleware_class.to_s.include?('Cors')

        cors_rules << { middleware: middleware_class.to_s, args: args.inspect }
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
      next {
        message: 'No CORS configuration detected. Install rack-cors and configure Rack::Cors middleware, ' \
                 'or the inspector could not find CORS rules in the middleware stack.',
        cors_enabled: false
      }
    end

    { cors_enabled: true, rules: cors_rules }
  rescue => e
    { error: e.message }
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

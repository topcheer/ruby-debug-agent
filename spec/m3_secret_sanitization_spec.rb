require 'spec_helper'
require 'digest'
require 'net/http'

RSpec.describe 'M3 secret sanitization (egress gate, unified [REDACTED], source tightening)' do
  # Fake LLM that calls the given tools on round 1 and captures the follow-up
  # request (which carries every role="tool" message) on round 2.
  class SecretEgressFakeLLM
    attr_reader :requests

    def initialize(tool_calls)
      @tool_calls = tool_calls
      @requests = []
      @round = 0
    end

    def chat_stream_raw(messages, tools, tool_choice, handler)
      @requests << {
        messages: messages.map(&:dup),
        tools: tools,
        tool_choice: tool_choice
      }
      @round += 1
      if @round == 1
        handler.on_complete(@tool_calls, 'tool_calls', { 'prompt_tokens' => 10, 'completion_tokens' => 5 })
      else
        handler.on_content('done')
        handler.on_complete([], 'stop', { 'prompt_tokens' => 20, 'completion_tokens' => 5 })
      end
    end

    def chat(_messages, _tools = nil)
      { 'choices' => [{ 'message' => { 'content' => 'summary' } }] }
    end
  end

  let(:sample_jwt) do
    ['eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9',
     'eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkFsaWNlIn0',
     'SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c'].join('.')
  end

  let(:sample_pem) do
    ["-----BEGIN RSA " + "PRIVATE KEY-----",
     "MIIEowIBAAKCAQEAsentinelPrivateKeyMaterialLine1",
     "MIIEowIBAAKCAQEAsentinelPrivateKeyMaterialLine2",
     "-----END RSA " + "PRIVATE KEY-----"].join("\n")
  end

  describe 'DebugAgent::Sanitizer rules (key roots, metadata exemptions, value patterns, JSON strings)' do
    it 'redacts sensitive keys across case, separators, camelCase, nested structures, and whole objects/arrays' do
      payload = {
        password: 'p1',
        dbPasswd: 'p2',
        'db-pwd' => 'p3',
        clientSecret: 's1',
        'api key' => 'k1',
        X_API_Key: 'k2',
        accessKey: 'ak1',
        private_key: 'pk1',
        signingKey: 'sg1',
        encryption_key: 'ek1',
        credential: 'cr1',
        Authorization: 'raw-auth-val',
        Cookie: 'sid=rawcookie',
        'Set-Cookie' => 'sid=rawsetcookie; HttpOnly',
        session_id: 'raw-session-id-999',
        jwt: 'raw-jwt-field',
        bearer: 'raw-bearer-field',
        dsn: 'postgres://raw-dsn',
        connectionString: 'Server=a;Database=b',
        account_key: 'acct1',
        sharedAccessKey: 'sak1',
        numeric_token: 123_456,
        nested_secrets: { a: 's2', b: 's3' },
        api_keys: %w[keyA keyB],
        nested: {
          items: [
            { 'user_password' => 'deep-secret', 'label' => 'safe-label' }
          ]
        }
      }

      sanitized = DebugAgent::Sanitizer.sanitize(payload)

      %i[
        password dbPasswd clientSecret X_API_Key accessKey private_key
        signingKey encryption_key credential Authorization Cookie session_id
        jwt bearer dsn connectionString account_key sharedAccessKey
        numeric_token nested_secrets api_keys
      ].each do |k|
        expect(sanitized[k]).to eq('[REDACTED]'), "expected #{k} to be [REDACTED], got #{sanitized[k].inspect}"
      end
      expect(sanitized['db-pwd']).to eq('[REDACTED]')
      expect(sanitized['api key']).to eq('[REDACTED]')
      expect(sanitized['Set-Cookie']).to eq('[REDACTED]')
      expect(sanitized[:nested][:items].first['user_password']).to eq('[REDACTED]')
      expect(sanitized[:nested][:items].first['label']).to eq('safe-label')
    end

    it 'keeps metadata keys readable (password_policy, token_count, has_secret, etc.)' do
      payload = {
        password_policy: 'min 12 chars',
        token_count: 42,
        has_secret: true,
        is_token_valid: true,
        isPasswordExpired: false,
        secret_present: true,
        token_expiry: '2026-12-31',
        api_key_name: 'prod-key',
        password_min_length: 12,
        password_max_age: 90,
        session_id_ttl: 3600,
        token_size: 256,
        token_type: 'bearer',
        token_limit: 100,
        token_timeout: 30,
        token_status: 'active',
        jwt_algorithm: 'RS256',
        secret_configured: true,
        password_required: true,
        token_rotation: 'daily',
        auth_enabled: true
      }

      sanitized = DebugAgent::Sanitizer.sanitize(payload)
      expect(sanitized).to eq(payload)
    end

    it 'redacts value patterns under non-sensitive keys (JWT, PEM, prefixes, URLs, conn strings, query params, Bearer/Basic, headers)' do
      tok_sk    = 'sk-' + 'sentinel1234567890'
      tok_ghp   = 'ghp_' + 'sentinelAbCdEf123456'
      tok_ghpat = 'github_pat_' + 'sentinel1234567890'
      tok_akia  = 'AKIA' + 'IOSFODNN7EXAMPLE'
      tok_aiza  = 'AIza' + 'SySentinelGoogleApiKey12345'
      tok_xox   = 'xoxb-' + '1234567890-sentinel'
      tok_glpat = 'glpat-' + 'sentinel123456789'
      tok_hvs   = 'hvs.' + 'sentinelVaultToken1234'

      payload = {
        note_jwt: "got #{sample_jwt} from upstream",
        note_pem: "loaded:\n#{sample_pem}\ndone",
        note_sk: "openai=#{tok_sk}",
        note_ghp: "gh=#{tok_ghp}",
        note_ghpat: "pat=#{tok_ghpat}",
        note_akia: "aws=#{tok_akia}",
        note_aiza: "gcp=#{tok_aiza}",
        note_xox: "slack=#{tok_xox}",
        note_glpat: "gitlab=#{tok_glpat}",
        note_hvs: "vault=#{tok_hvs}",
        note_url: 'postgres://dbadmin:' + 'SuperSecretPass99@db.internal:5432/app',
        note_conn: 'Server=db;Password=ConnSecret1!;Pwd=ConnSecret2!;AccountKey=AcctSecret==;SharedAccessKey=SakSecret==;SharedAccessKeyName=Root',
        note_query: 'https://app.internal/orders?api_key=QueryKey123&token=QueryTok456&page=2&token_count=5',
        note_bearer: 'header was Bearer sentinelBearerTok999',
        note_basic: 'header was Basic dXNlcjpzZWNyZXQ=',
        note_prose: 'Basic authentication failed because Bearer header is missing',
        note_headers: "Authorization: Bearer hdrSecret1\nCookie: sid=hdrSecret2\nSet-Cookie: sid=hdrSecret3; HttpOnly\nX-API-Key: hdrSecret4"
      }

      sanitized = DebugAgent::Sanitizer.sanitize(payload)
      serialized = JSON.generate(sanitized)

      [
        'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9',
        'MIIEowIBAAKCAQEAsentinelPrivateKeyMaterialLine1',
        tok_sk,
        tok_ghp,
        tok_ghpat,
        tok_akia,
        tok_aiza,
        tok_xox,
        tok_glpat,
        tok_hvs,
        'SuperSecretPass99',
        'ConnSecret1!',
        'ConnSecret2!',
        'AcctSecret==',
        'SakSecret==',
        'QueryKey123',
        'QueryTok456',
        'sentinelBearerTok999',
        'dXNlcjpzZWNyZXQ=',
        'hdrSecret1',
        'hdrSecret2',
        'hdrSecret3',
        'hdrSecret4'
      ].each do |sentinel|
        expect(serialized).not_to include(sentinel), "sentinel leaked: #{sentinel}"
      end

      expect(sanitized[:note_url]).to include('postgres://[REDACTED]@db.internal:5432/app')
      expect(sanitized[:note_conn]).to include('SharedAccessKeyName=Root')
      expect(sanitized[:note_query]).to include('page=2')
      expect(sanitized[:note_query]).to include('token_count=5')
      expect(sanitized[:note_prose]).to eq('Basic authentication failed because Bearer header is missing')
    end

    it 'parses valid JSON strings recursively and falls back to value matching for malformed JSON strings' do
      json_str = JSON.generate({
        'user' => 'alice',
        'password' => 'json_pw_sentinel',
        'nested' => { 'note' => 'key sk-jsonSentinel12345', 'token_count' => 3 }
      })
      malformed_json = '{"broken": "Bearer malformedSentinelToken99", sk-malformed999999'

      sanitized = DebugAgent::Sanitizer.sanitize(raw_json: json_str, broken_json: malformed_json)
      parsed = JSON.parse(sanitized[:raw_json])

      expect(parsed['user']).to eq('alice')
      expect(parsed['password']).to eq('[REDACTED]')
      expect(parsed['nested']['note']).to eq('key [REDACTED]')
      expect(parsed['nested']['token_count']).to eq(3)
      expect(sanitized[:broken_json]).not_to include('malformedSentinelToken99')
      expect(sanitized[:broken_json]).not_to include('sk-malformed999999')
    end

    it 'is an identity transform on secret-free data (preserves types and object references; copies only affected paths)' do
      require 'set'
      custom_class = Struct.new(:label, :count)
      now = Time.now
      tags = Set.new(%w[alpha beta])
      custom_obj = custom_class.new('ok', 3)
      clean_json = '{ "host": "localhost", "port": 4567 }'
      clean_array = ['safe', 42, now, tags, custom_obj, clean_json]
      clean_nested = { items: clean_array, timestamp: now, tags: tags, custom: custom_obj, json: clean_json }
      clean_root = { status: 'ok', nested: clean_nested }

      sanitized_clean = DebugAgent::Sanitizer.sanitize(clean_root)
      expect(sanitized_clean).to equal(clean_root)
      expect(sanitized_clean[:nested]).to equal(clean_nested)
      expect(sanitized_clean[:nested][:items]).to equal(clean_array)
      expect(sanitized_clean[:nested][:timestamp]).to equal(now)
      expect(sanitized_clean[:nested][:tags]).to equal(tags)
      expect(sanitized_clean[:nested][:custom]).to equal(custom_obj)
      expect(sanitized_clean[:nested][:json]).to equal(clean_json)

      # When a secret is present, only the affected path allocates new containers;
      # untouched sibling subtrees keep the same reference and the input is never mutated.
      untouched_branch = { count: 5, time: now, tags: tags }
      affected_branch = { password: 'SECRET_M3_RULE9', keep: 'plain' }
      mixed = { clean: untouched_branch, dirty: affected_branch }

      sanitized_mixed = DebugAgent::Sanitizer.sanitize(mixed)
      expect(sanitized_mixed).not_to equal(mixed)
      expect(sanitized_mixed[:clean]).to equal(untouched_branch)
      expect(sanitized_mixed[:dirty]).not_to equal(affected_branch)
      expect(sanitized_mixed[:dirty][:password]).to eq('[REDACTED]')
      expect(sanitized_mixed[:dirty][:keep]).to equal(affected_branch[:keep])
      expect(affected_branch[:password]).to eq('SECRET_M3_RULE9')
    end
  end

  describe 'egress sanitization in DebugEngine and ToolRegistry' do
    RESULT_TOOL = 'm3_fake_secret_result_tool'.freeze
    ERROR_TOOL = 'm3_fake_secret_error_tool'.freeze

    after do
      DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(RESULT_TOOL)
      DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(ERROR_TOOL)
    end

    it 'redacts sentinel secrets in both tool results and raised tool errors before sending to the LLM' do
      DebugAgent.register_tool(RESULT_TOOL, 'Test tool returning secrets') do
        {
          ok: true,
          password: 'SENTINEL_RESULT_PASSWORD',
          nested: [{ 'note' => 'leaked sk-sentinelResultKey9999' }],
          json_blob: JSON.generate({ 'api_key' => 'SENTINEL_JSON_API_KEY', 'password_policy' => 'strict' })
        }
      end
      DebugAgent.register_tool(ERROR_TOOL, 'Test tool raising error with secrets') do
        raise 'connect failed to postgres://u:SENTINEL_ERR_PASS@db/app with sk-sentinelErrKey8888'
      end

      tool_calls = [
        { 'id' => 'call_res', 'type' => 'function', 'function' => { 'name' => RESULT_TOOL, 'arguments' => '{}' } },
        { 'id' => 'call_err', 'type' => 'function', 'function' => { 'name' => ERROR_TOOL, 'arguments' => '{}' } }
      ]

      engine = DebugAgent::DebugEngine.new(hardening_config)
      llm = SecretEgressFakeLLM.new(tool_calls)
      engine.instance_variable_set(:@llm, llm)

      tool_callbacks = []
      cb = DebugAgent::ChatCallback.new
      cb.define_singleton_method(:on_tool_result) { |name, result| tool_callbacks << [name, result] }

      engine.chat('run secret tools', 'm3-sess', cb)

      expect(llm.requests.length).to eq(2)
      sent_messages = llm.requests[1][:messages]
      tool_messages = sent_messages.select { |m| m['role'] == 'tool' }
      expect(tool_messages.length).to eq(2)

      combined = (tool_messages.map { |m| m['content'] } + tool_callbacks.map(&:last)).join("\n")
      %w[
        SENTINEL_RESULT_PASSWORD
        sk-sentinelResultKey9999
        SENTINEL_JSON_API_KEY
        SENTINEL_ERR_PASS
        sk-sentinelErrKey8888
      ].each do |sentinel|
        expect(combined).not_to include(sentinel)
      end
      expect(combined).to include('[REDACTED]')
      expect(combined).to include('strict')
    end

    it 'exposes no configuration, environment variable, or tool parameter to disable sanitization' do
      config_members = DebugAgent::Config.members.map(&:to_s)
      expect(config_members.grep(/sanitiz|redact|unmask|show_sensitive/i)).to be_empty

      DebugAgent.set_allow_mutating_tools(true)
      all_param_names = DebugAgent.registry.all_schemas.flat_map do |schema|
        (schema.dig('function', 'parameters', 'properties') || {}).keys
      end
      expect(all_param_names.grep(/show_sensitive|include_details|unmask|disable_sanitiz|raw_secret/i)).to be_empty

      stub_env('DEBUG_AGENT_DISABLE_SANITIZATION' => 'true', 'SHOW_SENSITIVE' => 'true') do
        stub_env('M3_TEST_SECRET_KEY' => 'SENTINEL_NO_BYPASS') do
          res = DebugAgent.registry.execute('get_env_vars', { 'prefix' => 'M3_TEST_' })
          expect(res[:env_vars]['M3_TEST_SECRET_KEY']).to eq('[REDACTED]')
        end
      end
    end
  end

  describe 'unified [REDACTED] mask and source tightening across audited Ruby inspectors' do
    it 'masks get_config_snapshot, get_env_vars, and get_environment_variables with [REDACTED] (never *** or ***masked***)' do
      DebugAgent.register_config(:m3_cfg, {
        app_name: 'demo',
        api_key: 'CFG_SECRET_1',
        database_url: 'postgres://u:CFG_DB_PASS@db/app',
        password_policy: 'len>=12',
        entries: [{ 'client_secret' => 'CFG_ARRAY_SECRET', 'name' => 'svc' }]
      })

      snap = DebugAgent.registry.execute('get_config_snapshot', {})
      cfg = snap[:configs].find { |c| c[:name] == 'm3_cfg' }
      expect(cfg[:values][:api_key]).to eq('[REDACTED]')
      expect(cfg[:values][:database_url]).to eq('postgres://[REDACTED]@db/app')
      expect(cfg[:values][:password_policy]).to eq('len>=12')
      expect(cfg[:values][:entries].first['client_secret']).to eq('[REDACTED]')
      expect(JSON.generate(cfg)).not_to include('***', 'CFG_SECRET_1', 'CFG_DB_PASS', 'CFG_ARRAY_SECRET')

      stub_env(
        'M3_ENV_PASSWORD' => 'ENV_PW_1',
        'M3_ENV_DATABASE_URL' => 'redis://default:ENV_REDIS_PW@127.0.0.1:6379/0',
        'M3_ENV_TOKEN_COUNT' => '7'
      ) do
        env_res = DebugAgent.registry.execute('get_env_vars', { 'prefix' => 'M3_ENV_' })
        expect(env_res[:env_vars]['M3_ENV_PASSWORD']).to eq('[REDACTED]')
        expect(env_res[:env_vars]['M3_ENV_DATABASE_URL']).to eq('redis://[REDACTED]@127.0.0.1:6379/0')
        expect(env_res[:env_vars]['M3_ENV_TOKEN_COUNT']).to eq('7')
        expect(env_res[:sensitive_masked]).to be >= 2
        expect(JSON.generate(env_res)).not_to include('***')

        sys_env = DebugAgent.registry.execute('get_environment_variables', { 'prefix' => 'M3_ENV_' })
        expect(sys_env[:variables]['M3_ENV_PASSWORD']).to eq('[REDACTED]')
        expect(sys_env[:variables]['M3_ENV_DATABASE_URL']).to eq('redis://[REDACTED]@127.0.0.1:6379/0')
        expect(sys_env[:variables]['M3_ENV_TOKEN_COUNT']).to eq('7')
        expect(JSON.generate(sys_env)).not_to include('***masked***', '***')
      end
    ensure
      DebugAgent.registered_configs.delete('m3_cfg')
    end

    it 'tightens get_auth_config and hashes raw session IDs to 8-char SHA-256 prefix in get_active_sessions' do
      DebugAgent.register_auth_config(:m3_oauth, {
        strategy: 'OAuth2',
        secret_present: true,
        token_expiry: 3600,
        client_secret: 'AUTH_CLIENT_SECRET_1',
        extra_tokens: ['tok1', 'tok2']
      })

      custom_auth = Object.new
      custom_auth.instance_variable_set(:@api_key, 'CUSTOM_IVAR_SECRET_9')
      DebugAgent.register_auth_config(:m3_custom, custom_auth)

      auth_res = DebugAgent.registry.execute('get_auth_config', {})
      oauth = auth_res[:auth_configs].find { |c| c[:name] == 'm3_oauth' }
      expect(oauth[:strategy]).to eq('OAuth2')
      expect(oauth[:secret_present]).to be true
      expect(oauth[:token_expiry]).to eq(3600)
      expect(oauth[:client_secret]).to eq('[REDACTED]')
      expect(oauth[:extra_tokens]).to eq('[REDACTED]')
      expect(JSON.generate(auth_res)).not_to include('AUTH_CLIENT_SECRET_1', 'CUSTOM_IVAR_SECRET_9')

      raw_sid_1 = 'raw-ar-session-id-987654321'
      raw_sid_2 = 'raw-generic-session-id-123456789'
      expected_hash_1 = "sha256:#{Digest::SHA256.hexdigest(raw_sid_1)[0, 8]}"
      expected_hash_2 = "sha256:#{Digest::SHA256.hexdigest(raw_sid_2)[0, 8]}"

      ar_sess = Struct.new(:session_id, :data, :created_at, :updated_at).new(raw_sid_1, { 'user_id' => 1 }, 'now', 'now')
      ar_store = Object.new
      ar_store.define_singleton_method(:all) { [ar_sess] }

      generic_store = Object.new
      generic_store.define_singleton_method(:session_id) { raw_sid_2 }

      DebugAgent.register_session_store(:m3_ar_store, ar_store)
      DebugAgent.register_session_store(:m3_gen_store, generic_store)

      sess_res = DebugAgent.registry.execute('get_active_sessions', {})
      serialized = JSON.generate(sess_res)
      expect(serialized).not_to include(raw_sid_1, raw_sid_2)

      ar_out = sess_res[:session_stores].find { |s| s[:name] == 'm3_ar_store' }
      gen_out = sess_res[:session_stores].find { |s| s[:name] == 'm3_gen_store' }
      expect(ar_out[:sessions].first[:session_id]).to eq(expected_hash_1)
      expect(gen_out[:session_id]).to eq(expected_hash_2)
    ensure
      DebugAgent.auth_configs.delete('m3_oauth')
      DebugAgent.auth_configs.delete('m3_custom')
      DebugAgent.session_stores.delete('m3_ar_store')
      DebugAgent.session_stores.delete('m3_gen_store')
    end

    it 'redacts credentials in get_faraday_connections and get_http_client_config proxy URLs' do
      stub_const('Faraday', Module.new)
      fake_uri = URI('https://fuser:FARADAY_SECRET_PASS@api.example.com/v1?api_key=FARADAY_QUERY_KEY')
      fake_conn = Object.new
      fake_conn.define_singleton_method(:url_prefix) { fake_uri }
      fake_conn.define_singleton_method(:headers) do
        { 'Authorization' => 'Bearer FARADAY_BEARER_TOK', 'X-API-Key' => 'FARADAY_HDR_KEY', 'Accept' => 'application/json' }
      end
      DebugAgent.register_faraday(:m3_api, fake_conn)

      faraday_res = DebugAgent.registry.execute('get_faraday_connections', { 'name' => 'm3_api' })
      entry = faraday_res[:connections].first
      expect(JSON.generate(faraday_res)).not_to include('FARADAY_SECRET_PASS', 'FARADAY_QUERY_KEY', 'FARADAY_BEARER_TOK', 'FARADAY_HDR_KEY')
      expect(entry[:url]).to eq('https://[REDACTED]@api.example.com/v1?api_key=[REDACTED]')
      expect(entry[:headers]['Authorization']).to eq('[REDACTED]')
      expect(entry[:headers]['X-API-Key']).to eq('[REDACTED]')
      expect(entry[:headers]['Accept']).to eq('application/json')

      stub_env('http_proxy' => 'http://puser:PROXY_SECRET_PW@proxy.internal:3128', 'HTTPS_PROXY' => nil, 'https_proxy' => nil, 'REQUEST_METHOD' => nil) do
        http_cfg = DebugAgent.registry.execute('get_http_client_config', {})
        expect(http_cfg[:proxy][:http]).to eq('http://[REDACTED]@proxy.internal:3128')
        expect(JSON.generate(http_cfg)).not_to include('PROXY_SECRET_PW')
      end
    ensure
      DebugAgent.faraday_connections.delete('m3_api')
    end

    it 'tightens slow SQL literals, Sidekiq retry args, WebSocket previews, cache keys, HTTP paths, errors, and logs' do
      # 1. ActiveRecord slow SQL literal scrubbing
      stub_const('ActiveRecord', Module.new)
      stub_const('ActiveRecord::Base', Class.new)
      now = Time.now
      DebugAgent.record_ar_query(now - 0.5, now, { sql: "SELECT * FROM users WHERE password = 'SQL_SECRET_LITERAL'", name: 'User Load' })
      ar_res = DebugAgent.registry.execute('get_active_record_query_stats', {})
      expect(JSON.generate(ar_res)).not_to include('SQL_SECRET_LITERAL')
      expect(ar_res[:slow_queries].first[:sql]).to include('[REDACTED]')

      # 2. Sidekiq retry args & error_message
      retry_job = Struct.new(:klass, :queue, :args, :jid, :at, :extra) do
        def [](key)
          extra[key]
        end
      end.new(
        'SyncWorker', 'default',
        [{ 'password' => 'SIDEKIQ_PW_SECRET', 'token' => 'sk-sidekiqSecret12345' }],
        'jid-1', Time.now,
        { 'retry_count' => 1, 'error_message' => 'failed with Bearer SIDEKIQ_BEARER_99' }
      )
      sidekiq_mod = Module.new
      retry_set_cls = Class.new
      retry_set_cls.define_method(:first) { |_n| [retry_job] }
      retry_set_cls.define_method(:size) { 1 }
      sidekiq_mod.const_set(:RetrySet, retry_set_cls)
      stub_const('Sidekiq', sidekiq_mod)

      sk_res = DebugAgent.registry.execute('get_sidekiq_retries', {})
      expect(JSON.generate(sk_res)).not_to include('SIDEKIQ_PW_SECRET', 'sk-sidekiqSecret12345', 'SIDEKIQ_BEARER_99')

      # 3. WebSocket message preview
      DebugAgent.log_ws_message('ws-m3', 'received', JSON.generate({ 'token' => 'WS_SECRET_TOK_1', 'event' => 'ping' }))
      ws_res = DebugAgent.registry.execute('get_ws_stats', {})
      expect(JSON.generate(ws_res)).not_to include('WS_SECRET_TOK_1')

      # 4. Cache keys
      DebugAgent.register_cache(:m3_cache, {
        'users:42:profile' => 'ok',
        'session_id:CACHE_RAW_SID_123' => 'v',
        'api_key:CACHE_SECRET_KEY_456' => 'v',
        "jwt:#{sample_jwt}" => 'v'
      })
      cache_keys = DebugAgent.registry.execute('get_cache_keys', { 'name' => 'm3_cache' })
      cache_stats = DebugAgent.registry.execute('get_cache_stats', { 'name' => 'm3_cache' })
      [cache_keys, cache_stats].each do |res|
        serialized = JSON.generate(res)
        expect(serialized).not_to include('CACHE_RAW_SID_123', 'CACHE_SECRET_KEY_456', sample_jwt)
        expect(serialized).to include('users:42:profile')
      end

      # 5. HTTP tracker path query params
      DebugAgent::HttpRequestTracker.record('GET', '/api/orders?api_key=HTTP_PATH_SECRET&page=1', 200, 12.0)
      http_res = DebugAgent.registry.execute('get_recent_requests', { 'limit' => 5 })
      expect(JSON.generate(http_res)).not_to include('HTTP_PATH_SECRET')
      expect(http_res[:requests].first[:path]).to eq('/api/orders?api_key=[REDACTED]&page=1')

      # 6. Error tracking message & context
      DebugAgent.record_error(RuntimeError.new('failed sk-errorTrackSecret123'), { authorization: 'Bearer ERR_CTX_TOK' })
      err_res = DebugAgent.registry.execute('get_recent_errors', { 'limit' => 5 })
      expect(JSON.generate(err_res)).not_to include('sk-errorTrackSecret123', 'ERR_CTX_TOK')

      # 7. Log buffer message
      DebugAgent.capture_log(Logger::INFO, ['Outbound Authorization: Bearer LOG_SECRET_TOK_77'])
      log_res = DebugAgent.registry.execute('get_log_buffer', { 'limit' => 5 })
      expect(JSON.generate(log_res)).not_to include('LOG_SECRET_TOK_77')

      # 8. test_endpoint response headers (Set-Cookie) & body
      fake_resp = Net::HTTPOK.new('1.1', '200', 'OK')
      fake_resp['Set-Cookie'] = 'session_id=ENDPOINT_COOKIE_SECRET; HttpOnly'
      fake_resp['Content-Type'] = 'application/json'
      allow(fake_resp).to receive(:body).and_return(JSON.generate({ 'access_token' => 'ENDPOINT_BODY_SECRET', 'status' => 'ok' }))
      fake_http = instance_double(Net::HTTP)
      allow(fake_http).to receive(:read_timeout=)
      allow(fake_http).to receive(:open_timeout=)
      allow(fake_http).to receive(:request).and_return(fake_resp)
      allow(Net::HTTP).to receive(:new).and_return(fake_http)

      ep_res = DebugAgent.registry.execute('test_endpoint', { 'method' => 'GET', 'path' => '/health?token=ENDPOINT_QUERY_SECRET' })
      ep_json = JSON.generate(ep_res)
      expect(ep_json).not_to include('ENDPOINT_COOKIE_SECRET', 'ENDPOINT_BODY_SECRET', 'ENDPOINT_QUERY_SECRET')
      expect(ep_res[:headers]['set-cookie']).to eq('[REDACTED]')
      expect(ep_res[:body]['access_token']).to eq('[REDACTED]')
      expect(ep_res[:body]['status']).to eq('ok')
    ensure
      DebugAgent.caches.delete('m3_cache')
      DebugAgent.instance_variable_get(:@ar_lock).synchronize { DebugAgent.ar_stats[:slow_queries].clear }
      DebugAgent.instance_variable_get(:@ws_lock).synchronize { DebugAgent.ws_message_log.reject! { |m| m[:connection_id] == 'ws-m3' } }
    end
  end
end

require 'spec_helper'

RSpec.describe DebugAgent::MiddlewareCore do
  before do
    # Safety net: no spec may reach the LLM through the real engine.
    allow_any_instance_of(DebugAgent::DebugEngine).to receive(:chat) { |_engine, _message, _session, cb| cb.on_complete }
  end

  HardeningSpecHelpers::MOUNT_KINDS.each do |kind|
    context "mounted via #{kind}" do
      let(:mount_kind) { kind }
      let!(:app_and_calls) { downstream_app }
      let(:app) { app_and_calls[0] }
      let(:calls) { app_and_calls[1] }

      def build(config, wrapped_app = :inherit)
        build_handler(mount_kind, wrapped_app == :inherit ? app : wrapped_app, config)
      end

      describe 'DEBUG_AGENT_ENABLED=false' do
        let(:config) { hardening_config(enabled: false) }

        it 'passes every agent route through to the app as if not mounted' do
          handler = build(config)
          paths = ['/agent', '/agent/', '/agent/api/health', '/agent/api/tools']
          paths.each do |path|
            expect(request(handler, rack_env('GET', path))).to eq([200, { 'content-type' => 'text/plain' }, 'downstream'])
          end
          expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{"message":"hi"}'))).to eq([200, { 'content-type' => 'text/plain' }, 'downstream'])
          expect(request(handler, rack_env('OPTIONS', '/agent/api/chat'))).to eq([200, { 'content-type' => 'text/plain' }, 'downstream'])
          expect(request(handler, rack_env('GET', '/agent/api/health', headers: { 'X-API-Key' => 'anything' }))).to eq([200, { 'content-type' => 'text/plain' }, 'downstream'])
          expect(calls).to eq(paths + ['/agent/api/chat', '/agent/api/chat', '/agent/api/health'])
        end

        it 'answers 404 when there is no wrapped app' do
          handler = build(config, nil)
          [rack_env('GET', '/agent'), rack_env('GET', '/agent/api/health'), rack_env('POST', '/agent/api/chat', body: '{}')].each do |env|
            expect(request(handler, env)[0]).to eq(404)
          end
        end

        it 'honours the flag from the environment at mount time' do
          stub_env('DEBUG_AGENT_ENABLED' => 'false') do
            handler = build(DebugAgent::Config.from_env)
            expect(request(handler, rack_env('GET', '/agent/api/health'))).to eq([200, { 'content-type' => 'text/plain' }, 'downstream'])
          end
        end

        if kind == :class
          it 'builds no engine while disabled' do
            expect(build(config).instance_variable_get(:@engine)).to be_nil
          end
        end
      end

      describe 'authentication' do
        let(:config) { hardening_config(api_key: 'secret') }

        it 'rejects the UI and every /api/* route when the key is missing or wrong' do
          handler = build(config)
          checks = [
            ['GET', '/agent', nil, {}],
            ['GET', '/agent/api/health', nil, {}],
            ['GET', '/agent/api/tools', nil, {}],
            ['POST', '/agent/api/clear', '{"sessionId":"x"}', {}],
            ['POST', '/agent/api/chat', '{"message":"hi"}', {}],
            ['GET', '/agent/api/health', nil, { 'Authorization' => 'Bearer wrong' }],
            ['GET', '/agent/api/health', nil, { 'X-API-Key' => 'wrong' }],
            ['GET', '/agent/api/health', nil, { 'Authorization' => 'Bearer ' }],
            ['GET', '/agent/api/health', nil, { 'Authorization' => 'secret' }],
            ['GET', '/agent/api/health', nil, { 'Authorization' => 'bearer secret' }],
            ['GET', '/agent', nil, { 'Authorization' => 'Basic secret' }]
          ]
          checks.each do |method, path, body, headers|
            status, _, payload = request(handler, rack_env(method, path, body: body, headers: headers))
            expect([method, path, status]).to eq([method, path, 401])
            expect(json_body(payload)).to eq('error' => 'unauthorized')
          end
          expect(request(handler, rack_env('GET', '/agent/api/health', query: 'api_key=wrong'))[0]).to eq(401)
          expect(calls).to be_empty
        end

        it 'accepts the key as a Bearer header' do
          status, headers, payload = request(build(config), rack_env('GET', '/agent/api/health', headers: { 'Authorization' => 'Bearer secret' }))
          expect(status).to eq(200)
          expect(headers['content-type']).to eq('application/json')
          expect(json_body(payload)).to eq('status' => 'ok', 'agent' => 'ruby-debug-agent')
        end

        it 'accepts the key as an X-API-Key header' do
          status, _, payload = request(build(config), rack_env('GET', '/agent/api/tools', headers: { 'X-API-Key' => 'secret' }))
          expect(status).to eq(200)
          expect(json_body(payload)['tools']).to be_an(Array)
        end

        it 'accepts the key as a query parameter on /api/*' do
          expect(request(build(config), rack_env('GET', '/agent/api/health', query: 'api_key=secret'))[0]).to eq(200)
          expect(request(build(config), rack_env('GET', '/agent/api/health', query: 'a=1&api_key=s%20ecret'))[0]).to eq(401)
        end

        it 'opens the UI as /agent?api_key=<key>' do
          status, headers, payload = request(build(config), rack_env('GET', '/agent', query: 'api_key=secret'))
          expect(status).to eq(200)
          expect(headers['content-type']).to eq('text/html; charset=utf-8')
          expect(payload).to include('Ruby Debug Agent')
        end

        it 'accepts the key on POST /api/clear' do
          status, _, payload = request(build(config), rack_env('POST', '/agent/api/clear', body: '{"sessionId":"nope"}', headers: { 'Authorization' => 'Bearer secret' }))
          expect(status).to eq(200)
          expect(json_body(payload)).to eq('status' => 'cleared')
        end

        it 'prefers X-API-Key over the Authorization header' do
          wrong = rack_env('GET', '/agent/api/health', headers: { 'X-API-Key' => 'wrong', 'Authorization' => 'Bearer secret' })
          expect(request(build(config), wrong)[0]).to eq(401)
          right = rack_env('GET', '/agent/api/health', headers: { 'X-API-Key' => 'secret', 'Authorization' => 'Bearer wrong' })
          expect(request(build(config), right)[0]).to eq(200)
        end
      end

      describe 'no key configured' do
        let(:config) { hardening_config(api_key: '') }

        it 'requires no authentication (legacy behaviour)' do
          handler = build(config)
          expect(request(handler, rack_env('GET', '/agent'))[0]).to eq(200)
          expect(request(handler, rack_env('GET', '/agent/api/health'))[0]).to eq(200)
          status, _, payload = request(handler, rack_env('POST', '/agent/api/clear', body: '{"sessionId":"x"}'))
          expect(status).to eq(200)
          expect(json_body(payload)).to eq('status' => 'cleared')
          expect(calls).to be_empty
        end

        it 'works for a config built before the hardening fields existed' do
          legacy = DebugAgent::Config.new(enabled: true, base_path: '/agent', llm: DebugAgent::LLMConfig.new.defaults!)
          status, headers, = request(build(legacy), rack_env('GET', '/agent/api/health'))
          expect(status).to eq(200)
          expect(headers['access-control-allow-origin']).to eq('*')
        end
      end

      describe 'CORS policy' do
        it 'keeps the legacy wildcard when there is no auth' do
          _, headers, = request(build(hardening_config), rack_env('GET', '/agent/api/health'))
          expect(headers['access-control-allow-origin']).to eq('*')
          expect(headers['access-control-allow-methods']).to eq('GET, POST, OPTIONS')
          expect(headers['access-control-allow-headers']).to include('Content-Type', 'Authorization', 'X-API-Key')
          expect(headers['vary']).to be_nil
          expect(request(build(hardening_config), rack_env('GET', '/agent'))[1]['access-control-allow-origin']).to eq('*')
        end

        it 'drops the wildcard once auth is enabled (same-origin only)' do
          handler = build(hardening_config(api_key: 'secret'))
          authorized = request(handler, rack_env('GET', '/agent/api/health', headers: { 'X-API-Key' => 'secret' }))[1]
          expect(authorized).not_to have_key('access-control-allow-origin')
          expect(authorized['vary']).to be_nil

          unauthorized = request(handler, rack_env('GET', '/agent/api/health'))[1]
          expect(unauthorized).not_to have_key('access-control-allow-origin')
          expect(unauthorized).not_to have_key('access-control-allow-methods')
        end

        it 'echoes an explicit origin with Vary: Origin' do
          config = hardening_config(api_key: 'secret', cors_origin: 'https://ops.example.com')
          _, headers, = request(build(config), rack_env('GET', '/agent/api/health', headers: { 'X-API-Key' => 'secret' }))
          expect(headers['access-control-allow-origin']).to eq('https://ops.example.com')
          expect(headers['vary']).to include('Origin')
          expect(headers['access-control-allow-headers']).to eq('Content-Type, Authorization, X-API-Key')

          _, unauth_headers, = request(build(hardening_config(cors_origin: 'https://ops.example.com')), rack_env('GET', '/agent/api/health'))
          expect(unauth_headers['access-control-allow-origin']).to eq('https://ops.example.com')
          expect(unauth_headers['vary']).to include('Origin')
        end

        it 'answers preflight with 204 without credentials' do
          handler = build(hardening_config(api_key: 'secret'))
          expect(request(handler, rack_env('OPTIONS', '/agent/api/chat'))).to eq([204, {}, ''])
          expect(request(handler, rack_env('OPTIONS', '/agent/api/clear', headers: { 'Access-Control-Request-Headers' => 'authorization' }))[0]).to eq(204)

          preflight = build(hardening_config(api_key: 'secret', cors_origin: 'https://ops.example.com'))
          expect(request(preflight, rack_env('OPTIONS', '/agent/api/chat'))).to eq(
            [204, {
              'access-control-allow-origin' => 'https://ops.example.com',
              'access-control-allow-methods' => 'GET, POST, OPTIONS',
              'access-control-allow-headers' => 'Content-Type, Authorization, X-API-Key',
              'vary' => 'Origin'
            }, '']
          )
        end
      end

      describe 'body limits' do
        let(:big) { '{"sessionId":"' + ('x' * 200) + '"}' }

        it 'rejects an oversized body with 413' do
          handler = build(hardening_config) # max_body_bytes = 64
          ['/agent/api/clear', '/agent/api/chat'].each do |path|
            status, _, payload = request(handler, rack_env('POST', path, body: big))
            expect([path, status, json_body(payload)]).to eq([path, 413, { 'error' => 'request body too large' }])
          end
        end

        it 'enforces the limit even without CONTENT_LENGTH' do
          handler = build(hardening_config)
          ['/agent/api/clear', '/agent/api/chat'].each do |path|
            expect(request(handler, rack_env('POST', path, body: big, content_length: false))[0]).to eq(413)
          end
        end

        it 'applies the configured limit' do
          handler = build(hardening_config(max_body_bytes: 10))
          expect(request(handler, rack_env('POST', '/agent/api/clear', body: '{"a":"b"}'))[0]).to eq(200)
          expect(request(handler, rack_env('POST', '/agent/api/clear', body: '{"ab":"b"}'))[0]).to eq(200)
          expect(request(handler, rack_env('POST', '/agent/api/clear', body: '{"abc":"b"}'))[0]).to eq(413)
        end

        it 'does not limit the body when max_body_bytes is 0' do
          handler = build(hardening_config(max_body_bytes: 0))
          expect(request(handler, rack_env('POST', '/agent/api/clear', body: big))[0]).to eq(200)
        end

        it 'rejects malformed JSON with 400' do
          handler = build(hardening_config)
          ['{not json', '', '[1,2]', '"string"'].each do |bad|
            ['/agent/api/clear', '/agent/api/chat'].each do |path|
              status, _, payload = request(handler, rack_env('POST', path, body: bad))
              expect([bad.inspect, path, status, json_body(payload)]).to eq([bad.inspect, path, 400, { 'error' => 'invalid JSON body' }])
            end
          end
        end
      end

      describe 'rate limiting' do
        let(:config) { hardening_config(rate_limit_per_minute: 2) }

        it 'limits POST /api/chat per client IP (rejected bodies still count)' do
          handler = build(config)
          big = '{"sessionId":"' + ('x' * 200) + '"}'
          statuses = 3.times.map { request(handler, rack_env('POST', '/agent/api/chat', body: big))[0] }
          expect(statuses).to eq([413, 413, 429])
          status, _, payload = request(handler, rack_env('POST', '/agent/api/chat', body: big))
          expect([status, json_body(payload)]).to eq([429, { 'error' => 'rate limit exceeded, retry later' }])
        end

        it 'gives another client IP its own budget' do
          handler = build(config)
          3.times { request(handler, rack_env('POST', '/agent/api/chat', body: '{}')) }
          expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{}', remote_addr: '10.0.0.2:4444', headers: { 'X-Forwarded-For' => '203.0.113.9, 10.0.0.1' }))[0]).to eq(200)
          expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{}', remote_addr: '192.0.2.5:9999'))[0]).to eq(200)
        end

        it 'only limits /api/chat' do
          handler = build(hardening_config(rate_limit_per_minute: 1))
          5.times { expect(request(handler, rack_env('POST', '/agent/api/clear', body: '{"sessionId":"x"}'))[0]).to eq(200) }
        end

        it 'is unlimited when rate_limit_per_minute is 0' do
          handler = build(hardening_config(rate_limit_per_minute: 0))
          5.times { expect(request(handler, rack_env('POST', '/agent/api/clear', body: '{}'))[0]).to eq(200) }
          expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{}'))[0]).to eq(200)
        end

        it 'does not count requests rejected before the handler (401)' do
          handler = build(hardening_config(api_key: 'secret', rate_limit_per_minute: 2))
          3.times { expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{}'))[0]).to eq(401) }
          headers = { 'X-API-Key' => 'secret' }
          2.times { expect(request(handler, rack_env('POST', '/agent/api/clear', body: '{}', headers: headers))[0]).to eq(200) }
          2.times { expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{}', headers: headers))[0]).to eq(200) }
          expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{}', headers: headers))[0]).to eq(429)
        end
      end

      describe 'method checks' do
        it 'answers 405 for non-POST /api/chat and /api/clear before rate limiting' do
          handler = build(hardening_config(rate_limit_per_minute: 1))
          expect(request(handler, rack_env('GET', '/agent/api/chat'))[0]).to eq(405)
          expect(request(handler, rack_env('GET', '/agent/api/clear'))[0]).to eq(405)
          expect(request(handler, rack_env('DELETE', '/agent/api/chat'))[0]).to eq(405)
          # The rejected methods did not consume the budget.
          expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{}'))[0]).to eq(200)
          expect(request(handler, rack_env('POST', '/agent/api/chat', body: '{}'))[0]).to eq(429)
        end

        it 'still requires auth on rejected methods' do
          handler = build(hardening_config(api_key: 'secret'))
          expect(request(handler, rack_env('GET', '/agent/api/chat'))[0]).to eq(401)
        end
      end

      describe 'pass-through outside the agent routes' do
        it 'leaves unrelated paths to the wrapped app' do
          handler = build(hardening_config)
          ['/agent/other', '/agent/api/unknown', '/agents', '/agentfoo/api/health', '/'].each do |path|
            expect(request(handler, rack_env('GET', path))).to eq([200, { 'content-type' => 'text/plain' }, 'downstream'])
          end
          expect(calls).to eq(['/agent/other', '/agent/api/unknown', '/agents', '/agentfoo/api/health', '/'])
        end

        it 'requires the key for every path under the mount point' do
          handler = build(hardening_config(api_key: 'secret'))
          # Outside the mount point the app is served regardless of the key.
          expect(request(handler, rack_env('GET', '/agents'))[0]).to eq(200)
          # Beneath it, auth runs before routing.
          ['/agent/other', '/agent/api/unknown'].each do |path|
            expect(request(handler, rack_env('GET', path))[0]).to eq(401)
            expect(request(handler, rack_env('GET', path, headers: { 'X-API-Key' => 'secret' }))[0]).to eq(200)
          end
          expect(calls).to eq(['/agents', '/agent/other', '/agent/api/unknown'])
        end

        it 'answers 404 for unrelated paths when there is no wrapped app' do
          expect(request(build(hardening_config, nil), rack_env('GET', '/agent/other'))[0]).to eq(404)
        end
      end
    end
  end

  describe 'chat handler order (method → rate limit → body → engine)' do
    let(:engine) { HardeningSpecHelpers::FakeEngine.new }
    let(:app) { nil }

    def call_core(env, config, limiter = nil)
      described_class.call(env, app, engine, config, limiter)
    end

    it 'streams engine events for an accepted message' do
      config = hardening_config
      status, headers, payload = request(->(env) { call_core(env, config) }, rack_env('POST', '/agent/api/chat', body: '{"message":"hi","sessionId":"s-1"}'))
      expect(status).to eq(200)
      expect(headers['content-type']).to eq('text/event-stream')
      expect(headers['cache-control']).to eq('no-cache')
      expect(payload).to include('event: content', 'event: done')
      expect(engine.chats).to eq([['hi', 's-1']])
    end

    it 'generates a session id when none is given' do
      config = hardening_config
      request(->(env) { call_core(env, config) }, rack_env('POST', '/agent/api/chat', body: '{"message":"hi"}'))
      expect(engine.chats.first.last).to start_with('session-')
    end

    it 'does not reach the engine once the rate limit is hit' do
      config = hardening_config(rate_limit_per_minute: 1)
      limiter = DebugAgent::RateLimiter.new(1)
      expect(request(->(env) { call_core(env, config, limiter) }, rack_env('POST', '/agent/api/chat', body: '{"a":"b"}'))[0]).to eq(200)
      expect(call_core(rack_env('POST', '/agent/api/chat', body: '{"a":"b"}'), config, limiter)[0]).to eq(429)
      expect(engine.chats.length).to eq(1)
    end

    it 'checks the method before the rate limiter' do
      config = hardening_config(rate_limit_per_minute: 1)
      limiter = DebugAgent::RateLimiter.new(1)
      expect(call_core(rack_env('GET', '/agent/api/chat'), config, limiter)[0]).to eq(405)
      expect(request(->(env) { call_core(env, config, limiter) }, rack_env('POST', '/agent/api/chat', body: '{}'))[0]).to eq(200)
      expect(call_core(rack_env('POST', '/agent/api/chat', body: '{}'), config, limiter)[0]).to eq(429)
    end

    context 'when the engine raises' do
      let(:engine) { HardeningSpecHelpers::ExplodingEngine.new }

      it 'reports the failure as an SSE error event' do
        config = hardening_config
        _, _, payload = request(->(env) { call_core(env, config) }, rack_env('POST', '/agent/api/chat', body: '{"message":"hi"}'))
        expect(payload).to include('event: error', 'Internal error: kaboom')
      end
    end
  end

  describe 'Sinatra register helper' do
    def fake_sinatra_app
      Class.new do
        attr_reader :used

        def initialize
          @used = []
        end

        def use(*args)
          @used << args
        end
      end.new
    end

    it 'mounts the Rack middleware when enabled' do
      app = fake_sinatra_app
      stub_env('DEBUG_AGENT_ENABLED' => 'true') { DebugAgent::Middleware.registered(app) }
      expect(app.used.length).to eq(1)
      expect(app.used.first.first).to eq(DebugAgent::RackMiddleware)
    end

    it 'mounts nothing when disabled' do
      app = fake_sinatra_app
      stub_env('DEBUG_AGENT_ENABLED' => 'false') { DebugAgent::Middleware.registered(app) }
      expect(app.used).to be_empty
    end
  end

  describe '.client_ip' do
    it 'strips the port from REMOTE_ADDR' do
      expect(described_class.client_ip(rack_env('GET', '/', remote_addr: '198.51.100.7:4444'))).to eq('198.51.100.7')
      expect(described_class.client_ip(rack_env('GET', '/', remote_addr: '198.51.100.7'))).to eq('198.51.100.7')
    end

    it 'honours X-Forwarded-For right-to-left only from trusted peers' do
      trusted_env = rack_env('GET', '/', remote_addr: '10.0.0.2:4444', headers: { 'X-Forwarded-For' => '203.0.113.5, 10.0.0.1' })
      expect(described_class.client_ip(trusted_env)).to eq('203.0.113.5')

      untrusted_env = rack_env('GET', '/', remote_addr: '198.51.100.7:4444', headers: { 'X-Forwarded-For' => '203.0.113.5, 10.0.0.1' })
      expect(described_class.client_ip(untrusted_env)).to eq('198.51.100.7')
    end

    it 'handles IPv6 remotes' do
      expect(described_class.client_ip(rack_env('GET', '/', remote_addr: '[::1]:4444'))).to eq('::1')
      expect(described_class.client_ip(rack_env('GET', '/', remote_addr: '[2001:db8::1]:8443'))).to eq('2001:db8::1')
      expect(described_class.client_ip(rack_env('GET', '/', remote_addr: '2001:db8::1'))).to eq('2001:db8::1')
    end

    it 'is empty when unknown' do
      expect(described_class.client_ip(rack_env('GET', '/', remote_addr: ''))).to eq('')
    end
  end

  describe '.secure_compare' do
    it 'accepts equal strings' do
      expect(described_class.secure_compare('secret', 'secret')).to be true
    end

    it 'rejects different strings' do
      expect(described_class.secure_compare('secret', 'secreT')).to be false
      expect(described_class.secure_compare('秘secret', 'secret')).to be false
    end

    it 'rejects different lengths without raising' do
      expect(described_class.secure_compare('secret', 'secrets')).to be false
      expect(described_class.secure_compare('', 'secret')).to be false
    end

    it 'works without rack (manual constant-time loop)' do
      allow(described_class).to receive(:rack_secure_compare).and_return(nil)
      expect(described_class.secure_compare('abc', 'abc')).to be true
      expect(described_class.secure_compare('abc', 'abd')).to be false
      expect(described_class.secure_compare('abc', 'abcd')).to be false
      env = rack_env('GET', '/agent/api/health', headers: { 'X-API-Key' => 'abc' })
      expect(described_class.authorized?(env, 'abc')).to be true
      expect(described_class.authorized?(env, 'abd')).to be false
    end

    it 'constant_time_equal? never bails out early on length' do
      expect(described_class.constant_time_equal?('a', 'a')).to be true
      expect(described_class.constant_time_equal?('a', 'b')).to be false
      expect(described_class.constant_time_equal?('a', 'aa')).to be false
      expect(described_class.constant_time_equal?('', '')).to be true
    end
  end

  describe DebugAgent::RateLimiter do
    it 'resets the window after a minute' do
      limiter = described_class.new(1)
      expect(limiter.allow?('1.1.1.1')).to be true
      expect(limiter.allow?('1.1.1.1')).to be false
      limiter.instance_variable_get(:@hits)['1.1.1.1'][0] = Time.now - 61
      expect(limiter.allow?('1.1.1.1')).to be true
    end

    it 'resets the table beyond 10000 tracked addresses' do
      limiter = described_class.new(1)
      hits = limiter.instance_variable_get(:@hits)
      10_001.times { |i| hits[i.to_s] = [Time.now, 1] }
      expect(limiter.allow?('9.9.9.9')).to be true
      expect(limiter.instance_variable_get(:@hits).length).to eq(1)
    end
  end

  describe 'Rack SPEC response shape' do
    it 'uses lowercase header names and no content-length on 204' do
      key = { 'X-API-Key' => 'secret' }
      handler = DebugAgent::RackMiddleware.new(downstream_app[0], hardening_config(api_key: 'secret', cors_origin: 'https://ops.example.com'))
      envs = [
        rack_env('OPTIONS', '/agent/api/chat'),
        rack_env('GET', '/agent'),
        rack_env('GET', '/agent', headers: key),
        rack_env('GET', '/agent/api/health', headers: key),
        rack_env('GET', '/agent/api/tools', headers: key),
        rack_env('GET', '/agent/api/chat', headers: key),
        rack_env('POST', '/agent/api/clear', body: '{bad', headers: key),
        rack_env('POST', '/agent/api/clear', body: '{"sessionId":"' + ('x' * 200) + '"}', headers: key),
        rack_env('POST', '/agent/api/clear', body: '{"sessionId":"s"}', headers: key)
      ]
      statuses = envs.map do |env|
        status, headers, = handler.call(env)
        expect(headers.keys.reject { |name| name == name.downcase }).to be_empty
        expect(headers).not_to have_key('content-length') if status == 204
        status
      end
      expect(statuses).to eq([204, 401, 200, 200, 200, 405, 400, 413, 200])
    end
  end

  if RACK_AVAILABLE
    describe 'with Rack::MockRequest' do
      it 'authenticates requests on Rack-generated env' do
        handler = DebugAgent::RackMiddleware.new(nil, hardening_config(api_key: 'secret', max_body_bytes: 64))
        expect(handler.call(Rack::MockRequest.env_for('/agent/api/health'))[0]).to eq(401)
        expect(handler.call(Rack::MockRequest.env_for('/agent/api/health', 'HTTP_X_API_KEY' => 'secret'))[0]).to eq(200)
        clear = Rack::MockRequest.env_for('/agent/api/clear', method: 'POST', input: '{"sessionId":"x"}', 'HTTP_AUTHORIZATION' => 'Bearer secret')
        expect(handler.call(clear)[0]).to eq(200)
        big = Rack::MockRequest.env_for('/agent/api/clear', method: 'POST', input: '{"sessionId":"' + ('x' * 200) + '"}', 'HTTP_AUTHORIZATION' => 'Bearer secret')
        expect(handler.call(big)[0]).to eq(413)
      end

      it 'uses Rack::Utils.secure_compare when rack is loaded' do
        expect(described_class.rack_secure_compare).not_to be_nil
        expect(described_class.secure_compare('a', 'a')).to be true
        expect(described_class.secure_compare('a', 'ab')).to be false
      end

      it 'passes Rack::Lint (rackup / development default) on Rack-generated env' do
        key = { 'HTTP_X_API_KEY' => 'secret' }
        app = Rack::Lint.new(DebugAgent::RackMiddleware.new(nil, hardening_config(api_key: 'secret', cors_origin: 'https://ops.example.com')))
        statuses = [
          Rack::MockRequest.env_for('/agent/api/chat', method: 'OPTIONS'),
          Rack::MockRequest.env_for('/agent'),
          Rack::MockRequest.env_for('/agent', **key),
          Rack::MockRequest.env_for('/agent/api/health', **key),
          Rack::MockRequest.env_for('/agent/api/tools', **key),
          Rack::MockRequest.env_for('/agent/api/chat', method: 'POST', input: '{bad', **key),
          Rack::MockRequest.env_for('/agent/api/clear', method: 'POST', input: '{"sessionId":"s"}', **key)
        ].map do |env|
          status, _headers, body = app.call(env)
          body.close if body.respond_to?(:close)
          status
        end
        expect(statuses).to eq([204, 401, 200, 200, 200, 400, 200])
      end
    end
  end
end

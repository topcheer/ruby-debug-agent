require 'json'
require 'digest'
require 'uri'
require_relative 'chat_page'

module DebugAgent
  # Default interval (seconds) between SSE heartbeat comments (`: ping`) while
  # generating (C1.5). Overridable via MiddlewareCore.sse_heartbeat_seconds in tests.
  DEFAULT_SSE_HEARTBEAT_SECONDS = 15.0

  # Rack-compatible streaming response body for SSE responses (Rack 2 / Rack 3).
  # Implements #each (yielding SSE frames and periodic `: ping` comments) and
  # #close (C1.4). Closing the body, breaking out of #each early, or hitting a
  # write error (C1.5) sets the per-request cancel signal and wakes the stream.
  class SseBody
    include Enumerable

    def initialize(callback, cancel_signal:, heartbeat_interval: DEFAULT_SSE_HEARTBEAT_SECONDS)
      @callback = callback
      @cancel_signal = cancel_signal
      @heartbeat_interval = heartbeat_interval
    end

    def each
      return enum_for(:each) unless block_given?

      @callback.each_chunk(heartbeat_interval: @heartbeat_interval) do |chunk|
        yield chunk
      end
    rescue Exception
      cancel_and_close!
      raise
    ensure
      cancel_and_close! unless @callback.finished?
    end

    def close
      cancel_and_close!
    end

    private

    def cancel_and_close!
      @cancel_signal.cancel! if @cancel_signal && !@callback.finished?
      @callback.close_stream!
    end
  end

  # SSE callback that collects events for both buffered and streaming modes.
  # In streaming mode, events and periodic `: ping` heartbeats are yielded in
  # real-time through SseBody (which also implements Rack's #close).
  class SseCallback < ChatCallback
    attr_reader :cancel_signal

    def initialize(cancel_signal: nil, heartbeat_interval: DEFAULT_SSE_HEARTBEAT_SECONDS)
      @events = []
      @pending = []
      @mutex = Mutex.new
      @cv = ConditionVariable.new
      @finished = false
      @closed = false
      @cancel_signal = cancel_signal
      @heartbeat_interval = heartbeat_interval
    end

    def events
      @mutex.synchronize { @events.dup }
    end

    def finished?
      @mutex.synchronize { @finished }
    end

    def on_content(chunk)
      push_event('content', JSON.generate(chunk))
    end

    def on_tool_start(tool_name, args)
      push_event('tool_start', tool_name)
    end

    def on_tool_result(tool_name, result)
      push_event('tool_result', "#{tool_name}: #{result}")
    end

    def on_complete
      push_event('done', '', finish: true)
    end

    def on_error(message)
      push_event('error', message, finish: true)
    end

    def on_context_compressed(original, compressed, removed_rounds)
      info = JSON.generate({ originalTokens: original, compressedTokens: compressed, removedRounds: removed_rounds })
      push_event('context_compressed', info)
    end

    # Marks the producer side done so any blocked reader exits even when the
    # engine returned early after cancellation without emitting `done`.
    def finish_stream!
      @mutex.synchronize do
        return if @finished

        @finished = true
        @cv.broadcast
      end
    end

    # Marks the consumer side closed (disconnect / Rack body#close) and wakes
    # any reader waiting for events or heartbeats.
    def close_stream!
      @mutex.synchronize do
        @closed = true
        @cv.broadcast
      end
    end

    # Yields SSE-formatted chunks until finished or closed, writing `: ping\n\n`
    # every +heartbeat_interval+ seconds while idle (C1.5).
    def each_chunk(heartbeat_interval: @heartbeat_interval)
      interval = heartbeat_interval.to_f
      use_heartbeat = interval.finite? && interval > 0.0
      next_ping_at = use_heartbeat ? Process.clock_gettime(Process::CLOCK_MONOTONIC) + interval : nil

      loop do
        chunk = nil
        @mutex.synchronize do
          loop do
            return if @closed

            unless @pending.empty?
              event_type, data = @pending.shift
              chunk = "event: #{event_type}\ndata: #{data}\n\n"
              next_ping_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + interval if use_heartbeat
              break
            end

            return if @finished

            if use_heartbeat
              now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              remaining = next_ping_at - now
              if remaining <= 0.0
                chunk = ": ping\n\n"
                next_ping_at = now + interval
                break
              end
              @cv.wait(@mutex, remaining)
            else
              @cv.wait(@mutex)
            end
          end
        end

        yield chunk if chunk
      end
    end

    # Real-time streaming Rack response body responding to #each and #close.
    def streaming_body
      SseBody.new(self, cancel_signal: @cancel_signal, heartbeat_interval: @heartbeat_interval)
    end

    alias streaming_enum streaming_body

    private

    def push_event(event_type, data, finish: false)
      @mutex.synchronize do
        return if @finished

        item = [event_type, data]
        @events << item
        @pending << item unless @closed
        @finished = true if finish
        @cv.broadcast
      end
    end
  end

  # Rack-compatible middleware class (use with Sinatra: `use DebugAgent::RackMiddleware`)
  class RackMiddleware
    def initialize(app, config = nil)
      @app = app
      @config = config || Config.from_env
      if @config.enabled
        RuntimeSwitch.configure(@config)
        @engine = DebugEngine.new(@config)
        @limiter = RateLimiter.new(@config.rate_limit_per_minute)
      else
        # Hardening: DEBUG_AGENT_ENABLED=false is enforced at mount time. Nothing
        # is built and the wrapped app is served as if the agent were not mounted.
        @engine = nil
        @limiter = nil
      end
      DebugAgent.app = app
    end

    def call(env)
      return MiddlewareCore.pass_through(env, @app) unless @engine

      MiddlewareCore.call(env, @app, @engine, @config, @limiter)
    end
  end

  module Middleware
    # Create a lambda-based middleware (for non-Sinatra Rack apps)
    def self.new(app = nil, config = nil)
      config_obj = config || Config.from_env
      unless config_obj.enabled
        # Disabled at mount time: pass through to the app as if not mounted.
        return lambda { |env| MiddlewareCore.pass_through(env, app) }
      end

      RuntimeSwitch.configure(config_obj)
      engine = DebugEngine.new(config_obj)
      limiter = RateLimiter.new(config_obj.rate_limit_per_minute)
      DebugAgent.app = app

      lambda do |env|
        MiddlewareCore.call(env, app, engine, config_obj, limiter)
      end
    end

    # Sinatra helper: `register DebugAgent::Middleware` mounts the Rack middleware
    # (equivalent to `use DebugAgent::RackMiddleware`). A disabled agent is never mounted.
    def self.registered(app)
      return unless Config.from_env.enabled

      app.use DebugAgent::RackMiddleware
    end
  end

  # Fixed-window per-IP rate limiter (requests per minute) for POST /api/chat.
  class RateLimiter
    WINDOW_SECONDS = 60
    MAX_TRACKED_IPS = 10_000

    def initialize(limit)
      @limit = limit.nil? ? 0 : limit
      @mutex = Mutex.new
      @hits = {}
    end

    def allow?(ip)
      return true if @limit <= 0

      now = Time.now
      @mutex.synchronize do
        # Bound memory: reset the table if an attacker sprays source addresses.
        @hits = {} if @hits.length > MAX_TRACKED_IPS
        window = @hits[ip]
        if window.nil? || now - window[0] >= WINDOW_SECONDS
          @hits[ip] = [now, 1]
          true
        else
          window[1] += 1
          window[1] <= @limit
        end
      end
    end
  end

  # Shared routing logic used by both RackMiddleware class and Middleware lambda
  module MiddlewareCore
    CORS_METHODS = 'GET, POST, OPTIONS'
    CORS_ALLOW_HEADERS = 'Content-Type, Authorization, X-API-Key'

    @sse_heartbeat_seconds = DEFAULT_SSE_HEARTBEAT_SECONDS

    class << self
      attr_accessor :sse_heartbeat_seconds
    end

    BodyResult = Struct.new(:status, :error, :body, keyword_init: true) do
      def ok?
        status.nil?
      end
    end

    # Hardening, all controlled through Config (see config.rb):
    #   - runtime toggle   → DebugAgent.set_enabled / the switch file close the
    #     gate while the process runs; closed = every agent route is passed
    #     through as if not mounted (the first check, before CORS and auth), and
    #     the flight recorder pauses.
    #   - enabled=false → the agent is not mounted (pass-through / 404).
    #   - api_key set   → UI and /api/* require the key (Bearer / X-API-Key /
    #     ?api_key=); otherwise 401. With a key set, CORS is same-origin only
    #     unless cors_origin is configured explicitly.
    #   - max_body_bytes → oversized POST bodies answer 413, malformed JSON 400.
    #   - rate_limit_per_minute → POST /api/chat is limited per client IP (429).
    def self.call(env, app, engine, config, limiter = nil)
      base = config.base_path.to_s.sub(%r{/+\z}, '')
      path = env['PATH_INFO'].to_s
      method = env['REQUEST_METHOD'].to_s.upcase
      # The runtime gate comes first: a closed agent looks exactly like one that
      # is not mounted (no CORS headers, no auth challenge, nothing consumed).
      return pass_through(env, app) unless DebugAgent.enabled?

      return pass_through(env, app) unless agent_path?(path, base)

      headers = cors_headers(config)

      # CORS preflight for all agent routes. Never requires auth: browsers send
      # no custom headers here. (204 carries no body and no Content-Length.)
      return [204, headers, []] if method == 'OPTIONS'

      unless authorized?(env, config.api_key)
        return json_response(401, { 'error' => 'unauthorized' }, headers)
      end

      # Chat UI
      if path == base || path == "#{base}/"
        if method == 'GET'
          html = ChatPage.render(base)
          return [200, { 'content-type' => 'text/html; charset=utf-8' }.merge(headers), [html]]
        end
      end

      # SSE streaming chat — real-time streaming via Rack response body
      if path == "#{base}/api/chat"
        return json_response(405, { 'error' => 'method not allowed' }, headers) unless method == 'POST'

        (limiter ||= RateLimiter.new(config.rate_limit_per_minute))
        proxies = config.respond_to?(:parsed_trusted_proxies) ? config.parsed_trusted_proxies : nil
        unless limiter.allow?(client_ip(env, proxies))
          return json_response(429, { 'error' => 'rate limit exceeded, retry later' }, headers)
        end

        parsed = read_json_body(env, config.max_body_bytes)
        return json_response(parsed.status, { 'error' => parsed.error }, headers) unless parsed.ok?

        body = parsed.body
        message = body['message'] || ''
        session_id = body['sessionId'] || "session-#{Time.now.to_i}"

        cancel_signal = ToolTimeout::CancelSignal.new
        cb = SseCallback.new(
          cancel_signal: cancel_signal,
          heartbeat_interval: sse_heartbeat_seconds
        )

        # Run engine in a background thread for real-time streaming.
        # The per-request cancel_signal rides on SseCallback so 3-arg engine
        # stand-ins keep working while DebugEngine#chat checks it at every
        # checkpoint (C1.4, C1.6, C1.7).
        Thread.new do
          begin
            engine.chat(message, session_id, cb)
          rescue => e
            cb.on_error("Internal error: #{e.message}") unless cancel_signal.cancelled?
          ensure
            cb.finish_stream!
          end
        end

        # Return a closeable streaming response body (Rack 2+ / Rack 3 compatible)
        streaming_body = cb.streaming_body

        return [200, {
          'content-type' => 'text/event-stream',
          'cache-control' => 'no-cache',
          'connection' => 'keep-alive',
        }.merge(headers), streaming_body]
      end

      # Clear conversation
      if path == "#{base}/api/clear"
        return json_response(405, { 'error' => 'method not allowed' }, headers) unless method == 'POST'

        parsed = read_json_body(env, config.max_body_bytes)
        return json_response(parsed.status, { 'error' => parsed.error }, headers) unless parsed.ok?

        session_id = parsed.body['sessionId'] || ''
        engine.clear_session(session_id) if session_id && !session_id.empty?
        return [200, { 'content-type' => 'application/json' }.merge(headers), [JSON.generate({ status: 'cleared' })]]
      end

      # Health check
      if path == "#{base}/api/health" && method == 'GET'
        return [200, { 'content-type' => 'application/json' }.merge(headers), [JSON.generate({ status: 'ok', agent: 'ruby-debug-agent' })]]
      end

      # List tools
      if path == "#{base}/api/tools" && method == 'GET'
        return [200, { 'content-type' => 'application/json' }.merge(headers), [JSON.generate({ tools: engine.tools.all_schemas })]]
      end

      pass_through(env, app)
    end

    # Hand the request to the wrapped app as if the agent were not mounted.
    def self.pass_through(env, app)
      if app
        app.call(env)
      else
        [404, { 'content-type' => 'text/plain' }, ['Not Found']]
      end
    end

    # Only the mount path itself and everything beneath it belong to the agent.
    def self.agent_path?(path, base)
      return true if base.empty?

      path == base || path.start_with?("#{base}/")
    end

    # authorized? reports whether the request carries the configured API key.
    # An empty configured key disables auth entirely.
    def self.authorized?(env, api_key)
      return true if api_key.nil? || api_key.empty?

      presented = env['HTTP_X_API_KEY'].to_s
      if presented.empty?
        auth = env['HTTP_AUTHORIZATION'].to_s
        presented = auth.delete_prefix('Bearer ').strip if auth.start_with?('Bearer ')
      end
      presented = query_param(env, 'api_key').to_s if presented.empty?
      return false if presented.empty?

      secure_compare(presented, api_key)
    end

    # Constant-time comparison. Both sides are hashed first so the compare runs
    # over a fixed 32-byte length - a different-length key never bails out early.
    # Uses Rack::Utils.secure_compare when rack is loadable, else a manual
    # constant-time byte loop.
    def self.secure_compare(presented, expected)
      left = Digest::SHA256.digest(presented.to_s)
      right = Digest::SHA256.digest(expected.to_s)
      rack_compare = rack_secure_compare
      return rack_compare.call(left, right) if rack_compare

      constant_time_equal?(left, right)
    end

    # => Rack::Utils.secure_compare (when rack is loadable), else nil.
    # Resolved lazily, once per thread; `false` caches "not available".
    def self.rack_secure_compare
      cached = Thread.current[:debug_agent_rack_compare]
      return nil if cached == false
      return cached unless cached.nil?

      begin
        require 'rack'
        rack_compare = Rack::Utils.respond_to?(:secure_compare) ? Rack::Utils.method(:secure_compare) : false
      rescue LoadError, StandardError
        rack_compare = false
      end
      Thread.current[:debug_agent_rack_compare] = rack_compare
      rack_compare == false ? nil : rack_compare
    end

    def self.constant_time_equal?(left, right)
      a = left.to_s.unpack('C*')
      b = right.to_s.unpack('C*')
      result = a.length ^ b.length
      [a.length, b.length].max.times { |i| result |= (a[i] || 0) ^ (b[i] || 0) }
      result.zero?
    end

    # cors_headers applies the configured CORS policy. With auth enabled and the
    # default wildcard origin, no CORS headers are emitted (same-origin only),
    # because a wildcard origin must never be combined with a bearer-protected endpoint.
    def self.cors_headers(config)
      origin = config.cors_origin.to_s
      origin = '*' if origin.empty?
      return {} if origin == '*' && !config.api_key.to_s.empty?

      headers = {
        'access-control-allow-origin' => origin,
        'access-control-allow-methods' => CORS_METHODS,
        'access-control-allow-headers' => CORS_ALLOW_HEADERS,
      }
      headers['vary'] = 'Origin' if origin != '*'
      headers
    end

    # read_json_body reads a JSON object with the configured size limit.
    # Returns a BodyResult carrying either the parsed body or the 413/400 to write.
    def self.read_json_body(env, max_bytes)
      raw, error = read_limited_body(env, max_bytes)
      return BodyResult.new(status: 413, error: error) if raw.nil?

      begin
        body = JSON.parse(raw)
      rescue JSON::ParserError, TypeError
        return BodyResult.new(status: 400, error: 'invalid JSON body')
      end
      return BodyResult.new(status: 400, error: 'invalid JSON body') unless body.is_a?(Hash)

      BodyResult.new(body: body)
    end

    def self.read_limited_body(env, max_bytes)
      limited = !max_bytes.nil? && max_bytes.positive?
      if limited
        declared = env['CONTENT_LENGTH'].to_s
        return [nil, 'request body too large'] if declared.match?(/\A\d+\z/) && declared.to_i > max_bytes
      end

      input = env['rack.input']
      raw = if input.respond_to?(:read)
        limited ? input.read(max_bytes + 1) : input.read
      else
        ''
      end
      raw = raw.to_s
      return [nil, 'request body too large'] if limited && raw.bytesize > max_bytes

      [raw, nil]
    end

    def self.query_param(env, name)
      env['QUERY_STRING'].to_s.split('&').each do |pair|
        key, value = pair.split('=', 2)
        next if decode_component(key) != name

        return decode_component(value.to_s)
      end
      nil
    end

    def self.decode_component(value)
      URI.decode_www_form_component(value.to_s)
    rescue ArgumentError
      value.to_s
    end

    def self.client_ip(env, trusted_proxies = nil)
      DebugAgent.client_ip(env['REMOTE_ADDR'], env, trusted_proxies: trusted_proxies)
    end

    def self.json_response(status, payload, extra_headers = {})
      [status, { 'content-type' => 'application/json' }.merge(extra_headers), [JSON.generate(payload)]]
    end
  end
end

require 'spec_helper'
require 'logger'
require 'socket'

# Defense wave 2: troubleshooting is read-only by default. Mutating tools are
# hidden from the LLM and refused until DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true,
# endpoint testing refuses non-safe HTTP methods while they are off, and the
# endpoint path can never move the request off the app's own host.
#
# No real LLM. The endpoint specs talk to a throwaway HTTP server started on
# localhost for the example, so the real Net::HTTP path is exercised.
RSpec.describe 'mutating tools (built-in registry)' do
  let(:mutating_tools) { %w[trigger_gc force_gc set_log_level clear_cache] }
  let(:read_only_tools) { %w[get_gc_stats get_log_buffer get_cache_stats test_endpoint batch_test_endpoints] }

  def registry
    DebugAgent::REGISTRY
  end

  def execute(name, args = {})
    JSON.parse(JSON.generate(registry.execute(name, args)))
  end

  def schema_names
    registry.all_schemas.map { |schema| schema['function']['name'] }
  end

  after do
    DebugAgent.loggers.delete('spec_logger')
    DebugAgent.caches.delete('spec_cache')
  end

  describe 'default (mutating tools off)' do
    before { DebugAgent.set_allow_mutating_tools(false) }

    it 'marks exactly the side-effecting built-in tools as mutating' do
      marked = registry.instance_variable_get(:@tools).values.select(&:mutating).map(&:name)
      expect(marked).to match_array(mutating_tools)
      expect(mutating_tools.map { |t| registry.mutating?(t) }).to all(be(true))
      expect(read_only_tools.map { |t| registry.mutating?(t) }).to all(be(false))
    end

    it 'omits mutating tools from names, schemas and the system prompt' do
      expect(registry.names).not_to include(*mutating_tools)
      expect(schema_names).not_to include(*mutating_tools)
      expect(registry.names).to include(*read_only_tools)
      # Same count and floor as CI's "Verify tool registry" step: 101 read-only
      # tools are offered by default (105 registered, 4 mutating hidden).
      expect(registry.names.length).to be >= 101
      expect(DebugAgent::SystemPromptBuilder.new.build).not_to include(*mutating_tools)
    end

    it 'refuses each mutating tool with a disabled error' do
      mutating_tools.each do |tool|
        args = tool == 'set_log_level' ? { logger_name: 'spec_logger', level: 'debug' } : { name: 'spec_cache' }
        result = execute(tool, args)
        expect(result.keys).to eq(['error'])
        expect(result['error']).to include('disabled')
        expect(result['error']).to eq(
          "#{tool} is disabled: this tool changes state and mutating tools are off (set DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true)"
        )
      end
    end

    it 'refuses without touching state (log level, cache contents)' do
      logger = Logger.new(IO::NULL)
      logger.level = Logger::WARN
      cache = { 'a' => 1 }
      DebugAgent.register_logger(:spec_logger, logger)
      DebugAgent.register_cache(:spec_cache, cache)

      execute('set_log_level', logger_name: 'spec_logger', level: 'debug')
      execute('clear_cache', name: 'spec_cache')

      expect(logger.level).to eq(Logger::WARN)
      expect(cache).to eq('a' => 1)
    end

    it 'still runs read-only tools' do
      expect(execute('get_log_buffer')).to have_key('entries')
      expect(execute('get_memory_summary')).to include('rss_mb', 'total_objects')
    end
  end

  describe 'opt-in (mutating tools on)' do
    before { DebugAgent.set_allow_mutating_tools(true) }

    it 'offers the mutating tools and runs trigger_gc' do
      expect(registry.names).to include(*mutating_tools)
      expect(schema_names).to include(*mutating_tools)
      result = execute('trigger_gc')
      expect(result).to include('objects_before', 'objects_after', 'freed', 'gc_count')
      expect(result).not_to have_key('error')
    end

    it 'runs force_gc, set_log_level and clear_cache' do
      expect(execute('force_gc')).to include('triggered' => true)

      logger = Logger.new(IO::NULL)
      logger.level = Logger::WARN
      DebugAgent.register_logger(:spec_logger, logger)
      expect(execute('set_log_level', logger_name: 'spec_logger', level: 'debug'))
        .to include('success' => true, 'previous_level' => 'WARN', 'new_level' => 'debug')
      expect(logger.level).to eq(Logger::DEBUG)

      cache = { 'a' => 1 }
      DebugAgent.register_cache(:spec_cache, cache)
      expect(execute('clear_cache', name: 'spec_cache')).to include('cleared' => true, 'size_before' => 1, 'size_after' => 0)
      expect(cache).to be_empty
    end
  end

  describe 'GET /api/tools' do
    it 'omits mutating tools while off' do
      handler = build_handler(:class, nil, hardening_config)
      status, headers, body = request(handler, rack_env('GET', '/agent/api/tools'))
      expect(status).to eq(200)
      expect(headers.keys).to all(satisfy { |k| k == k.downcase })
      names = json_body(body)['tools'].map { |s| s['function']['name'] }
      expect(names).not_to include(*mutating_tools)
      expect(names).to include(*read_only_tools)
    end

    it 'lists mutating tools after the opt-in (engine start applies the config flag)' do
      handler = build_handler(:class, nil, hardening_config(allow_mutating_tools: true))
      expect(DebugAgent.mutating_tools_allowed?).to be(true)
      _, _, body = request(handler, rack_env('GET', '/agent/api/tools'))
      names = json_body(body)['tools'].map { |s| s['function']['name'] }
      expect(names).to include(*mutating_tools)
      expect(names).to include(*read_only_tools)
    end
  end
end

# Minimal HTTP server standing in for the host app: records every request line
# and body, always answers "200 {}".
class DummyHostApp
  attr_reader :port, :requests

  def initialize
    @servers = Socket.tcp_server_sockets('localhost', 0)
    @port = @servers.first.local_address.ip_port
    @requests = []
    @lock = Mutex.new
    @stop = false
    @acceptors = @servers.map { |server| Thread.new { accept_loop(server) } }
  end

  def accept_loop(server)
    until @stop
      begin
        # Socket#accept (not TCPServer#accept) returns [socket, addrinfo].
        socket, = server.accept
      rescue IOError, Errno::EBADF, Errno::EINVAL
        break
      end
      Thread.new(socket) { |s| handle(s) }
    end
  end

  def handle(socket)
    request_line = socket.gets.to_s.strip
    headers = {}
    while (line = socket.gets) && line != "\r\n"
      name, value = line.chomp.split(': ', 2)
      headers[name.to_s.downcase] = value.to_s
    end
    body = socket.read(headers['content-length'].to_i) if headers['content-length']
    method, path = request_line.split(' ')
    @lock.synchronize { @requests << { method: method, path: path, body: body } }
    socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
  rescue StandardError
    nil
  ensure
    socket.close unless socket.closed?
  end

  def stop
    @stop = true
    @servers.each { |s| s.close unless s.closed? }
    @acceptors.each { |t| t.kill if t.alive? }
    @acceptors.each { |t| t.join(1) }
  end
end

RSpec.describe 'endpoint testing guard' do
  def path_error
    'path must be relative and start with /'
  end

  def disabled_error(method, path)
    "#{method} #{path} is disabled: this tool changes state and mutating tools are off (set DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true)"
  end

  def execute(name, args)
    JSON.parse(JSON.generate(DebugAgent::REGISTRY.execute(name, args)))
  end

  # Starts the stand-in host app on a free port (exposed to the tool via PORT,
  # the same way a real app is) for the block, then stops it.
  def with_host_app
    app = DummyHostApp.new
    stub_env('PORT' => app.port.to_s) { yield app }
  ensure
    app&.stop
  end

  def request_lines(app)
    app.requests.map { |r| "#{r[:method]} #{r[:path]}" }
  end

  describe 'mutating tools off (default)' do
    before { DebugAgent.set_allow_mutating_tools(false) }

    it 'refuses POST on test_endpoint with a disabled error and sends nothing' do
      with_host_app do |app|
        result = execute('test_endpoint', method: 'POST', path: '/api/orders', body: '{}')
        expect(result).to eq('error' => disabled_error('POST', '/api/orders'))
        expect(app.requests).to be_empty
      end
    end

    it 'refuses PUT, PATCH and DELETE on test_endpoint' do
      with_host_app do |app|
        %w[PUT PATCH DELETE].each do |method|
          expect(execute('test_endpoint', method: method, path: '/api/orders')).to eq('error' => disabled_error(method, '/api/orders'))
        end
        expect(app.requests).to be_empty
      end
    end

    it 'allows GET, HEAD and OPTIONS (and an empty method = GET)' do
      with_host_app do |app|
        expect(execute('test_endpoint', method: 'GET', path: '/api/orders?x=1')).to include('status' => 200)
        expect(execute('test_endpoint', method: 'HEAD', path: '/api/orders')).to include('status' => 200)
        expect(execute('test_endpoint', method: 'OPTIONS', path: '/api/orders')).to include('status' => 200)
        expect(execute('test_endpoint', method: '', path: '/api/orders')).to include('status' => 200)
      end
    end

    it 'refuses non-safe methods per entry in batch_test_endpoints and keeps going' do
      with_host_app do |app|
        result = execute('batch_test_endpoints', tests: [
                           { 'method' => 'POST', 'path' => '/api/orders' },
                           { 'method' => 'GET', 'path' => '/api/orders' },
                           { 'method' => 'DELETE', 'path' => '/api/orders/1' },
                           { 'path' => '/api/orders/2' }
                         ])
        expect(result).to include('total' => 4, 'passed' => 2, 'failed' => 2)
        expect(result['results'][0]).to include('method' => 'POST', 'path' => '/api/orders', 'passed' => false)
        expect(result['results'][0]['error']).to eq(disabled_error('POST', '/api/orders'))
        expect(result['results'][1]).to include('passed' => true, 'status' => 200)
        expect(result['results'][2]).to include('method' => 'DELETE', 'passed' => false)
        expect(result['results'][2]['error']).to eq(disabled_error('DELETE', '/api/orders/1'))
        expect(result['results'][3]).to include('method' => 'GET', 'passed' => true)
        expect(request_lines(app)).to eq(['GET /api/orders', 'GET /api/orders/2'])
      end
    end
  end

  describe 'mutating tools on (opt-in)' do
    before { DebugAgent.set_allow_mutating_tools(true) }

    it 'allows POST on test_endpoint with the body forwarded' do
      with_host_app do |app|
        result = execute('test_endpoint', method: 'POST', path: '/api/orders', body: '{"sku":"x"}')
        expect(result).to include('status' => 200, 'method' => 'POST', 'path' => '/api/orders')
        expect(result).not_to have_key('error')
        expect(app.requests).to eq([{ method: 'POST', path: '/api/orders', body: '{"sku":"x"}' }])
      end
    end

    it 'allows non-safe methods in batch_test_endpoints' do
      with_host_app do |app|
        result = execute('batch_test_endpoints', tests: [
                           { 'method' => 'PUT', 'path' => '/api/orders/1', 'expected_status' => 200 },
                           { 'method' => 'DELETE', 'path' => '/api/orders/1' }
                         ])
        expect(result).to include('passed' => 2, 'failed' => 0)
        expect(result['results']).to all(include('passed' => true))
        expect(request_lines(app)).to eq(['PUT /api/orders/1', 'DELETE /api/orders/1'])
      end
    end
  end

  describe 'path guard (always on, both flag states)' do
    HOST_ESCAPING_PATHS = [
      '@evil.com/x',        # userinfo trick
      '//evil.com',         # scheme-relative
      '//evil.com/x',
      'http://evil.com/x',  # absolute URL
      'https://evil.com',
      'evil.com/x',         # not rooted
      'api/orders',
      '/\\evil.com/x',      # backslash variants
      '\\\\evil.com/x',
      "/x HTTP/1.1",        # request-line injection
      "/x\r\nHost: evil.com",
      "/x\t"
    ].freeze

    [false, true].each do |allowed|
      context "with mutating tools #{allowed ? 'on' : 'off'}" do
        before { DebugAgent.set_allow_mutating_tools(allowed) }

        it 'rejects host-escaping paths on test_endpoint before any request is sent' do
          with_host_app do |app|
            HOST_ESCAPING_PATHS.each do |path|
              expect(execute('test_endpoint', method: 'GET', path: path)).to eq('error' => path_error), path.inspect
            end
            expect(app.requests).to be_empty
          end
        end

        it 'rejects non-string and control-character paths' do
          with_host_app do |app|
            [nil, 123, "/x\x00", ''].each do |path|
              expect(execute('test_endpoint', method: 'GET', path: path)).to eq('error' => path_error), path.inspect
            end
            expect(app.requests).to be_empty
          end
        end

        it 'rejects host-escaping paths per entry on batch_test_endpoints and keeps going' do
          with_host_app do |app|
            tests = HOST_ESCAPING_PATHS.map { |path| { 'method' => 'GET', 'path' => path } } + [{ 'method' => 'GET', 'path' => '/ok' }]
            result = execute('batch_test_endpoints', tests: tests)
            result['results'][0, HOST_ESCAPING_PATHS.length].each_with_index do |entry, i|
              expect(entry).to include('method' => 'GET', 'path' => HOST_ESCAPING_PATHS[i], 'error' => path_error, 'passed' => false)
            end
            expect(result['results'].last).to include('passed' => true)
            expect(result['failed']).to eq(HOST_ESCAPING_PATHS.length)
            expect(request_lines(app)).to eq(['GET /ok'])
          end
        end
      end
    end

    it 'still accepts ordinary absolute paths with a query string' do
      with_host_app do |app|
        expect(execute('test_endpoint', method: 'GET', path: '/a/b?c=d&e=f')).to include('status' => 200)
      end
    end
  end
end

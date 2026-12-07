require 'spec_helper'

# Rails integration of the route tools. Rails itself is not part of the unit
# suite, so stand-ins mimic exactly what the tools touch. The shapes mirror a
# real Rails 8.1 application, where route.verb is a String and the stack lives
# on Rails.application.middleware (verified against a real application).
RSpec.describe 'Rails-aware route tools' do
  def execute(name, args = {})
    JSON.parse(JSON.generate(DebugAgent.registry.execute(name, args)))
  end

  Path = Struct.new(:spec)
  Route = Struct.new(:name, :verb, :path, :defaults, :internal, keyword_init: true) do
    def internal?
      internal
    end
  end
  RouteSet = Struct.new(:routes)
  StackEntry = Struct.new(:klass, :args, keyword_init: true)
  # Stand-ins for Rack/Rails middleware classes (Rack itself is optional here).
  class StubETagMiddleware; end
  class StubSendfileMiddleware; end

  let(:rails_routes) do
    [
      Route.new(name: 'users', verb: 'GET', path: Path.new('/users(.:format)'),
                defaults: { controller: 'users', action: 'index' }, internal: false),
      Route.new(name: 'user', verb: /^POST$/, path: Path.new('/users/:id(.:format)'),
                defaults: { controller: 'users', action: 'show' }, internal: false),
      Route.new(name: 'rails_health', verb: 'GET', path: Path.new('/up(.:format)'),
                defaults: { controller: 'rails/health', action: 'show' }, internal: true)
    ]
  end
  let(:rails_stack) do
    [
      StackEntry.new(klass: StubETagMiddleware, args: []),
      StackEntry.new(klass: DebugAgent::RackMiddleware, args: []),
      StackEntry.new(klass: StubSendfileMiddleware, args: ['some/path'])
    ]
  end
  let(:application) do
    app = Object.new
    routes = rails_routes
    stack = rails_stack
    app.define_singleton_method(:routes) { RouteSet.new(routes) }
    app.define_singleton_method(:middleware) { stack }
    app
  end

  before do
    rails = Object.new
    app = application
    rails.define_singleton_method(:application) { app }
    stub_const('Rails', rails)
    stub_const('ActionDispatch', Module.new)
    # In Rails the middleware is handed the engine RouteSet, which offers no
    # Sinatra-style routes: the Sinatra branches must find nothing.
    DebugAgent.app = RouteSet.new(rails_routes)
  end

  after { DebugAgent.app = nil }

  describe 'get_rails_routes' do
    it 'lists routes with String verbs (Rails >= 7.1) and Regexp verbs (older Rails)' do
      result = execute('get_rails_routes')

      expect(result).not_to have_key('error')
      expect(result['total']).to eq(3)
      expect(result['routes'].map { |r| r['verb'] }).to eq(%w[GET POST GET])
      expect(result['routes'].first).to include('controller' => 'users', 'action' => 'index', 'internal' => false)
    end

    it 'answers with a plain message when Rails is not loaded' do
      hide_const('Rails')

      expect(execute('get_rails_routes')['error']).to match(/Rails is not loaded/)
    end
  end

  describe 'get_routes' do
    it 'falls back to the Rails application when the mounted app is the engine RouteSet' do
      result = execute('get_routes')

      expect(result).not_to have_key('error')
      expect(result['total']).to eq(3)
      expect(result['routes'].map { |r| r['method'] }).to eq(%w[GET POST GET])
      expect(result['routes'][1]).to include('pattern' => '/users/:id(.:format)', 'controller' => 'users', 'action' => 'show')
    end
  end

  describe 'get_middleware_stack' do
    it 'reads the stack from Rails.application.middleware' do
      result = execute('get_middleware_stack')

      expect(result).not_to have_key('error')
      expect(result['total']).to eq(3)
      expect(result['middleware'].map { |m| m['name'] }).to eq(['StubETagMiddleware', 'DebugAgent::RackMiddleware', 'StubSendfileMiddleware'])
      expect(result['middleware'].last).to include('index' => 2, 'arguments' => ['some/path'])
    end
  end
  describe 'when Rails provides ActionDispatch::Routing::RouteWrapper (the `rails routes` API)' do
    # Stands in for the real wrapper, which normalises verb/path/internal across
    # Rails versions (Journey::Route#verb and #internal changed over time).
    class StubRouteWrapper
      def initialize(route)
        @route = route
      end

      def name = "wrapped_#{@route.name}"
      def verb = 'PATCH'
      def path = "/wrapped#{@route.path.spec}"
      def controller = 'wrapped/controller'
      def action = 'wrapped_action'
      def internal? = true
    end

    before { stub_const('ActionDispatch::Routing::RouteWrapper', StubRouteWrapper) }

    it 'get_rails_routes reads every field through the wrapper' do
      result = execute('get_rails_routes')

      expect(result).not_to have_key('error')
      expect(result['routes'].map { |r| r['verb'] }).to eq(%w[PATCH PATCH PATCH])
      expect(result['routes']).to all(include('internal' => true, 'controller' => 'wrapped/controller', 'action' => 'wrapped_action'))
      expect(result['routes'].first['path']).to eq('/wrapped/users(.:format)')
    end

    it 'get_routes reads the Rails branch through the wrapper too' do
      result = execute('get_routes')

      expect(result['routes'].map { |r| r['method'] }).to eq(%w[PATCH PATCH PATCH])
      expect(result['routes'][1]['pattern']).to eq('/wrapped/users/:id(.:format)')
    end
  end

  describe 'before the middleware is instantiated (DebugAgent.app is still nil)' do
    before { DebugAgent.app = nil }

    it 'get_routes still lists the Rails routes' do
      result = execute('get_routes')

      expect(result['total']).to eq(3)
      expect(result['routes'].map { |r| r['method'] }).to eq(%w[GET POST GET])
    end

    it 'get_middleware_stack still lists the Rails stack' do
      expect(execute('get_middleware_stack')['total']).to eq(3)
    end
  end

  describe 'without Rails' do
    before do
      hide_const('Rails')
      DebugAgent.app = nil
    end

    it 'keeps the plain "no application" answers' do
      expect(execute('get_routes')['message']).to match(/No application registered/)
      expect(execute('get_middleware_stack')['message']).to match(/No application registered/)
    end
  end
end

RSpec.describe 'gem entry point' do
  it 'ships lib/debug-agent.rb so Bundler can auto-require the gem by name' do
    root = File.expand_path('..', __dir__)
    expect(File.exist?(File.join(root, 'lib', 'debug-agent.rb'))).to be true

    files = Dir.chdir(root) { Gem::Specification.load('debug-agent.gemspec').files }
    expect(files).to include('lib/debug-agent.rb')
  end

  it 'loads the library through its gem name' do
    root = File.expand_path('..', __dir__)
    loaded = system(
      RbConfig.ruby, '-I', File.join(root, 'lib'), '-e',
      "require 'debug-agent' or exit 1; exit(defined?(DebugAgent::RackMiddleware) ? 0 : 1)"
    )

    expect(loaded).to be true
  end
end

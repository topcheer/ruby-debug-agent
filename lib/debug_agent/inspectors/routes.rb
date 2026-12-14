require 'json'

module DebugAgent
  # The running Rails application when the middleware is mounted inside Rails,
  # nil otherwise. In Rails the Rack middleware receives the engine RouteSet, not
  # the application, so the Sinatra-style discovery below finds nothing.
  def self.rails_application
    return nil unless defined?(::Rails) && ::Rails.respond_to?(:application)

    application = ::Rails.application
    application.respond_to?(:routes) ? application : nil
  rescue StandardError
    nil
  end

  # Route verb as plain text: Rails >= 7.1 returns a String ("GET"), older
  # versions a Regexp (/^GET$/).
  def self.route_verb(route)
    verb = route.verb
    verb.is_a?(Regexp) ? verb.source.gsub(/[$^]/, '') : verb.to_s
  end

  # Wraps a Rails route in ActionDispatch::Routing::RouteWrapper - the stable
  # API behind `rails routes`. Falls back to the raw route when Rails does not
  # provide the wrapper.
  def self.wrap_rails_route(route)
    return route unless defined?(::ActionDispatch::Routing::RouteWrapper)

    ::ActionDispatch::Routing::RouteWrapper.new(route)
  rescue StandardError
    route
  end

  # Path pattern of a (wrapped) Rails route, e.g. "/users/:id(.:format)".
  def self.rails_route_path(route)
    path = route.path
    path.respond_to?(:spec) ? path.spec.to_s : path.to_s
  end

  # Controller or action of a (wrapped) Rails route, as a string or nil.
  def self.rails_route_target(route, key)
    value = if route.respond_to?(key)
              route.public_send(key)
            else
              route.defaults[key]
            end
    value&.to_s
  end

  register_tool('get_routes',
                'Discover Sinatra/Rack/Rails routes from the running application',
                framework: { type: 'string', description: 'Only this framework (sinatra or rails). Omitted: every framework', required: false }) do |framework: nil|
    routes = []
    app = DebugAgent.app
    application = DebugAgent.rails_application

    # In Rails the middleware is only instantiated on the first request; the
    # application itself is enough to list routes.
    if app.nil? && application.nil?
      return {
        framework: nil,
        route_count: 0,
        routes: [],
        total: 0,
        message: 'No application registered with DebugAgent. ' \
          'Ensure the middleware is properly installed.'
      }
    end

    app_class = app.is_a?(Class) ? app : app&.class

    # Try Sinatra routes
    if app_class.respond_to?(:routes)
      app_class.routes.each do |method, route_list|
        route_list.each do |route|
          pattern = route[0]
          pattern_str = case pattern
                        when Regexp then pattern.source
                        else pattern.to_s
                        end
          routes << {
            framework: 'sinatra',
            method: method.to_s.upcase,
            methods: [method.to_s.upcase],
            pattern: pattern_str,
            path: pattern_str,
            name: nil,
            file: route[1],
            line: route[2]
          }
        end
      end
    end

    # Fallback: check Sinatra::Base if nothing found
    if routes.empty? && defined?(Sinatra) && defined?(Sinatra::Base)
      Sinatra::Base.routes.each do |method, route_list|
        route_list.each do |route|
          pattern = route[0]
          pattern_str = case pattern
                        when Regexp then pattern.source
                        else pattern.to_s
                        end
          routes << {
            framework: 'sinatra',
            method: method.to_s.upcase,
            methods: [method.to_s.upcase],
            pattern: pattern_str,
            path: pattern_str,
            name: nil,
            file: route[1],
            line: route[2]
          }
        end
      end
    end

    # Rails: ask the application, the middleware only sees the engine RouteSet.
    if routes.empty? && application
      application.routes.routes.each do |route|
        wrapper = DebugAgent.wrap_rails_route(route)
        verb = DebugAgent.route_verb(wrapper).upcase
        controller = DebugAgent.rails_route_target(wrapper, :controller)
        action = DebugAgent.rails_route_target(wrapper, :action)
        routes << {
          framework: 'rails',
          method: verb,
          methods: [verb],
          pattern: DebugAgent.rails_route_path(wrapper),
          path: DebugAgent.rails_route_path(wrapper),
          name: controller && action ? "#{controller}##{action}" : nil,
          controller: controller,
          action: action
        }
      end
    end

    message = nil
    if framework && !framework.to_s.empty?
      wanted = framework.to_s.downcase
      available = routes.map { |r| r[:framework] }.uniq
      routes = routes.select { |r| r[:framework] == wanted }
      message = "No #{wanted} routes found; the application reports #{available.join(', ')} routes." if routes.empty? && available.any?
    end
    message ||= 'No routes found in the application (no Sinatra or Rails routes discovered).' if routes.empty?

    frameworks = routes.map { |r| r[:framework] }.uniq
    {
      framework: frameworks.size == 1 ? frameworks.first : nil,
      route_count: routes.size,
      routes: routes,
      total: routes.size,
      message: message
    }
  rescue => e
    { error: e.message, total: 0, routes: [] }
  end

  register_tool('get_middleware_stack',
                'List Rack/Rails middleware stack from the running application') do
    stack = []
    app = DebugAgent.app
    application = DebugAgent.rails_application

    if app.nil? && application.nil?
      return {
        total: 0,
        middleware: [],
        message: 'No application registered with DebugAgent.'
      }
    end

    app_class = app.is_a?(Class) ? app : app&.class

    # Try Sinatra/Rack middleware stack
    if app_class.respond_to?(:middleware)
      app_class.middleware.each_with_index do |mw, i|
        klass = mw[0]
        args = mw[1..-1]
        stack << {
          index: i,
          name: klass.respond_to?(:name) ? klass.name : klass.to_s,
          arguments: args.map { |a| a.is_a?(String) ? a : a.inspect }
        }
      end
    end

    # Also try Sinatra::Base
    if stack.empty? && defined?(Sinatra) && defined?(Sinatra::Base)
      Sinatra::Base.middleware.each_with_index do |mw, i|
        klass = mw[0]
        args = mw[1..-1]
        stack << {
          index: i,
          name: klass.respond_to?(:name) ? klass.name : klass.to_s,
          arguments: args.map { |a| a.is_a?(String) ? a : a.inspect }
        }
      end
    end

    # Rails keeps its stack on the application, not on the RouteSet the
    # middleware receives.
    if stack.empty? && application
      application.middleware.each_with_index do |middleware, i|
        klass = middleware.respond_to?(:klass) ? middleware.klass : middleware
        args = middleware.respond_to?(:args) ? Array(middleware.args) : []
        stack << {
          index: i,
          name: klass.respond_to?(:name) ? klass.name : klass.to_s,
          arguments: args.map { |a| a.is_a?(String) ? a : a.inspect }
        }
      end
    end

    {
      total: stack.size,
      middleware: stack
    }
  rescue => e
    { error: e.message, total: 0, middleware: [] }
  end
end

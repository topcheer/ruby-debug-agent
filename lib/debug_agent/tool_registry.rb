require 'json'

module DebugAgent
  ToolParam = Struct.new(:description, :required, keyword_init: true) do
    def initialize(description:, required: true)
      super
    end
  end

  # ToolDefinition.mutating marks tools that change runtime state, affect
  # business data, or call the host app with a non-safe HTTP method (see
  # DebugAgent.safe_http_method?). Mutating tools are hidden from the LLM and
  # from /api/tools and refused by ToolRegistry#execute unless
  # DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true.
  ToolDefinition = Struct.new(:name, :description, :func, :params, :mutating, :timeout_seconds, keyword_init: true)

  class ToolRegistry
    def initialize
      @tools = {}
      @lock = Mutex.new
      @version = 0
      @cached_schemas = nil
      @cached_schemas_key = nil
    end

    def register(tool)
      @lock.synchronize do
        @tools[tool.name] = tool
        @version += 1
        @cached_schemas = nil
        @cached_schemas_key = nil
        tool
      end
    end

    def get(name)
      @lock.synchronize { @tools[name] }
    end

    # Snapshot key that changes whenever tool definitions or mutating visibility change.
    def cache_key
      @lock.synchronize { current_cache_key_locked }
    end

    # Schemas for every tool the LLM may call, sorted by tool name for a stable
    # request prefix and cached until the registry or mutating flag changes.
    def all_schemas
      @lock.synchronize do
        key = current_cache_key_locked
        return @cached_schemas if @cached_schemas && @cached_schemas_key == key

        schemas = visible_tools_locked(key[1]).map { |t| deep_freeze(t.to_schema) }.freeze
        @cached_schemas = schemas
        @cached_schemas_key = key
        schemas
      end
    end

    # Runs a registered tool by name on the bounded worker pool with a hard
    # deadline. Mutating tools are refused while they are disabled; parameters
    # the tool declares as required are validated before the call (an omitted
    # one yields {error: "<name> is required"} instead of an ArgumentError from
    # the keyword list); timeouts and other tool errors are returned as a
    # structured {error: ...} hash.
    def execute(name, args = {}, timeout_seconds: nil, cancel_signal: nil, **extra_args)
      tool = get(name)
      return { error: "Unknown tool: #{name}" } unless tool

      if tool.mutating && !DebugAgent.mutating_tools_allowed?
        return { error: "#{name} is #{MUTATING_DISABLED}" }
      end

      args = {} unless args.is_a?(Hash)
      args = args.merge(extra_args) unless extra_args.empty?
      missing = missing_required_params(tool, args)
      unless missing.empty?
        return { error: "#{missing.join(', ')} #{missing.length == 1 ? 'is' : 'are'} required" }
      end

      limit = resolve_timeout(tool, timeout_seconds)
      sym_args = args.transform_keys(&:to_sym)

      result =
        begin
          ToolTimeout.run_in_tool_pool(name, timeout_seconds: limit, cancel_signal: cancel_signal) do |_ctx|
            # The engine hands over parsed JSON, whose keys are Strings; tools declare
            # keyword parameters, so symbolize first or every parameterised tool fails with
            # "unknown keyword" when called from the LLM path.
            tool.func.call(**sym_args)
          end
        rescue ToolTimeout::ToolTimeoutError, ToolTimeout::ToolSaturatedError => e
          { error: e.message }
        rescue => e
          { error: e.message }
        end

      Sanitizer.sanitize(result)
    end

    # Names of the tools the LLM may call, sorted by name (mutating tools omitted while off).
    def names
      @lock.synchronize do
        visible_tools_locked(DebugAgent.mutating_tools_allowed?).map(&:name)
      end
    end

    def mutating?(name)
      tool = get(name)
      tool ? tool.mutating == true : false
    end

    private

    def resolve_timeout(tool, override_seconds)
      if !override_seconds.nil?
        val = override_seconds.to_f
        return val if val.finite? && val > 0.0
      end
      if tool.timeout_seconds
        val = tool.timeout_seconds.to_f
        return val if val.finite? && val > 0.0
      end
      DebugAgent.default_tool_timeout_seconds
    end

    def current_cache_key_locked
      [@version, DebugAgent.mutating_tools_allowed?, @tools.size]
    end

    def deep_freeze(obj)
      case obj
      when Hash
        obj.each do |k, v|
          deep_freeze(k)
          deep_freeze(v)
        end
        obj.freeze
      when Array
        obj.each { |v| deep_freeze(v) }
        obj.freeze
      when String
        obj.freeze
      else
        obj
      end
    end

    # Declared parameters (required unless their schema says required: false)
    # whose key the caller omitted entirely (Symbol or String key). A key that
    # is present keeps the tool's own validation in charge (nil, false and '' are
    # passed through, so the endpoint path guard still answers nil paths).
    def missing_required_params(tool, args)
      (tool.params || {}).filter_map do |pname, pmeta|
        next if param_optional?(pmeta)

        pname unless args.key?(pname.to_sym) || args.key?(pname.to_s)
      end
    end

    # Param metadata is a Hash ({type:, description:, required:}) or a
    # ToolParam; both are indexed with [].
    def param_optional?(pmeta)
      flag = pmeta[:required] if pmeta.respond_to?(:[])
      flag = pmeta['required'] if flag.nil? && pmeta.is_a?(Hash) && pmeta.key?('required')
      flag == false
    end

    def visible_tools_locked(allowed)
      @tools.values
            .reject { |tool| tool.mutating && !allowed }
            .sort_by { |tool| tool.name.to_s }
    end
  end

  module ToolDefinitionExt
    def to_schema
      properties = {}
      required = []

      (params || {}).each do |pname, pmeta|
        properties[pname.to_s] = {
          'type' => pmeta[:type] || 'string',
          'description' => pmeta[:description] || ''
        }
        required << pname.to_s if pmeta[:required] != false
      end

      {
        'type' => 'function',
        'function' => {
          'name' => name,
          'description' => description,
          'parameters' => {
            'type' => 'object',
            'properties' => properties,
            'required' => required
          }
        }
      }
    end
  end

  # Patch Struct to include schema method
  ToolDefinition.prepend(ToolDefinitionExt)

  # Refusal message for a mutating tool while mutating tools are off.
  MUTATING_DISABLED = 'disabled: this tool changes state and mutating tools are off ' \
                      '(set DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true)'.freeze

  # Tool blocks are installed as methods of this name on DebugAgent, so that
  # `return` inside a tool body is legal (see ClassMethods#callable_from_block).
  TOOL_METHOD_PREFIX = '__debug_agent_tool_'.freeze

  # Global registry singleton
  REGISTRY = ToolRegistry.new

  SAFE_HTTP_METHODS = ['', 'GET', 'HEAD', 'OPTIONS'].freeze

  module ClassMethods
    def registry
      REGISTRY
    end

    # Registers a read-only tool. Pass mutating: true for a tool with side
    # effects (or use mutating_tool): it is then hidden and refused until
    # set_allow_mutating_tools(true) / DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true.
    # The block is installed as a method of DebugAgent, so it may use +return+
    # or +next+ for early exits; parameters declared with required: true (the
    # default) are validated before the block runs.
    #
    #   DebugAgent.register_tool('purge_tmp', 'Remove tmp files', mutating: true) { ... }
    def register_tool(name, description, params = nil, mutating: false, timeout_seconds: nil, **extra_params, &block)
      REGISTRY.register(build_tool(name, description, params, extra_params, mutating, timeout_seconds, block))
    end

    # Registers a tool with side effects (GC, log level, cache clears,
    # non-safe HTTP to the host app) - see ToolDefinition.mutating.
    def mutating_tool(name, description, params = nil, timeout_seconds: nil, **extra_params, &block)
      REGISTRY.register(build_tool(name, description, params, extra_params, true, timeout_seconds, block))
    end

    # Sets the default per-tool timeout in seconds (nil restores env/30s fallback).
    def set_default_tool_timeout(seconds)
      @default_tool_timeout_seconds = seconds.nil? ? nil : ToolTimeout.parse_timeout_seconds(seconds)
    end

    # Effective default per-tool timeout in seconds.
    def default_tool_timeout_seconds
      @default_tool_timeout_seconds || ToolTimeout.tool_timeout_from_env
    end

    # Sets the default tool-result budget in characters (nil restores the
    # env/12000 fallback). Integers are clamped to 1000..100000.
    def set_default_tool_result_max_chars(chars)
      @default_tool_result_max_chars = chars.nil? ? nil : ResultFormatter.parse_budget(chars)
    end

    # Effective default tool-result budget in characters.
    def default_tool_result_max_chars
      @default_tool_result_max_chars || ResultFormatter.budget_from_env
    end

    # Enables or disables mutating tools for the global registry.
    def set_allow_mutating_tools(allowed)
      @allow_mutating_tools = allowed ? true : false
    end

    # Whether mutating tools are currently enabled (default: false).
    def mutating_tools_allowed?
      @allow_mutating_tools == true
    end

    # Whether an HTTP method is read-only (GET/HEAD/OPTIONS; empty = GET).
    def safe_http_method?(method)
      SAFE_HTTP_METHODS.include?(method.to_s.strip.upcase)
    end

    private

    def build_tool(name, description, params, extra_params, mutating, timeout_seconds, block)
      params = (params || {}).merge(extra_params || {})
      ToolDefinition.new(
        name: name,
        description: description,
        func: callable_from_block(name, block),
        params: params,
        mutating: mutating ? true : false,
        timeout_seconds: timeout_seconds
      )
    end

    # Tool bodies are written like methods and use +return+ for early exits
    # (dependency-missing branches). Run as a plain Proc through func.call, a
    # +return+ raises LocalJumpError "unexpected return" once the defining frame
    # is gone - 17 tools failed exactly when a dependency was absent. Defining
    # the block as a method makes +return+ (and +next+) behave as in a method
    # while keeping the block's keyword parameters, its lexical scope and
    # self == DebugAgent, so bare calls of module helpers (redis_clients,
    # endpoint_path_error, ...) keep resolving. The prefix keeps tool names
    # from shadowing the module's own methods.
    def callable_from_block(name, block)
      raise ArgumentError, "tool '#{name}' must be registered with a block" unless block

      method_name = "#{TOOL_METHOD_PREFIX}#{name}"
      define_singleton_method(method_name, block)
      method(method_name)
    end
  end

  extend ClassMethods
end

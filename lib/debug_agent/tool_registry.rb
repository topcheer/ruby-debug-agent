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
  ToolDefinition = Struct.new(:name, :description, :func, :params, :mutating, keyword_init: true)

  class ToolRegistry
    def initialize
      @tools = {}
    end

    def register(tool)
      @tools[tool.name] = tool
    end

    def get(name)
      @tools[name]
    end

    # Schemas for every tool the LLM may call. Mutating tools are omitted
    # while they are disabled.
    def all_schemas
      visible_tools.map(&:to_schema)
    end

    # Runs a registered tool by name. Mutating tools are refused while they
    # are disabled; tool errors are returned as a structured {error: ...} hash.
    def execute(name, args)
      tool = @tools[name]
      return { error: "Unknown tool: #{name}" } unless tool

      if tool.mutating && !DebugAgent.mutating_tools_allowed?
        return { error: "#{name} is #{MUTATING_DISABLED}" }
      end

      begin
        # The engine hands over parsed JSON, whose keys are Strings; tools declare
        # keyword parameters, so symbolize first or every parameterised tool fails with
        # "unknown keyword" when called from the LLM path.
        result = tool.func.call(**(args || {}).transform_keys(&:to_sym))
        result
      rescue => e
        { error: e.message }
      end
    end

    # Names of the tools the LLM may call (mutating tools omitted while off).
    def names
      visible_tools.map(&:name)
    end

    def mutating?(name)
      tool = @tools[name]
      tool ? tool.mutating == true : false
    end

    private

    def visible_tools
      allowed = DebugAgent.mutating_tools_allowed?
      @tools.values.reject { |tool| tool.mutating && !allowed }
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
    #
    #   DebugAgent.register_tool('purge_tmp', 'Remove tmp files', mutating: true) { ... }
    def register_tool(name, description, params = nil, mutating: false, **extra_params, &block)
      REGISTRY.register(build_tool(name, description, params, extra_params, mutating, block))
    end

    # Registers a tool with side effects (GC, log level, cache clears,
    # non-safe HTTP to the host app) - see ToolDefinition.mutating.
    def mutating_tool(name, description, params = nil, **extra_params, &block)
      REGISTRY.register(build_tool(name, description, params, extra_params, true, block))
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

    def build_tool(name, description, params, extra_params, mutating, block)
      params = (params || {}).merge(extra_params || {})
      ToolDefinition.new(
        name: name,
        description: description,
        func: block,
        params: params,
        mutating: mutating ? true : false
      )
    end
  end

  extend ClassMethods
end

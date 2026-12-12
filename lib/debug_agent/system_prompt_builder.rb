module DebugAgent
  CATEGORY_MAP = {
    # Memory & GC
    'gc'            => 'Memory & GC',
    'object_space'  => 'Memory & GC',
    'memory'        => 'Memory & GC',
    'object_count'  => 'Memory & GC',
    'allocations'   => 'Memory & GC',
    'force_gc'      => 'Memory & GC',
    'trigger_gc'    => 'Memory & GC',
    'leak'          => 'Memory & GC',
    'heap'          => 'Memory & GC',
    'snapshot'      => 'Memory & Snapshots',
    'compare'       => 'Memory & Snapshots',
    # Process & Runtime
    'process'       => 'Process Info',
    'cpu'           => 'Process Info',
    'uptime'        => 'Process Info',
    'runtime'       => 'Runtime Info',
    'system'        => 'System Info',
    'disk'          => 'System Info',
    'resource'      => 'System Info',   # get_resource_limits
    'environment'   => 'Environment & Config',
    # Threads & Locks
    'thread'        => 'Threads & Locks',
    'lock'          => 'Threads & Locks',
    'deadlock'      => 'Threads & Locks',
    'contention'    => 'Threads & Locks',
    'gvl'           => 'Threads & Locks',
    'mutex'         => 'Threads & Locks',
    'fiber'         => 'Threads & Locks',
    # Framework
    'routes'        => 'Framework & Routes',
    'middleware'    => 'Framework & Routes',
    'rails'         => 'Framework & Routes',
    'sinatra'       => 'Framework & Routes',
    # HTTP
    'recent'        => 'HTTP Requests',
    'slow'          => 'HTTP Requests',
    'error'         => 'Error Tracking',
    'request'       => 'HTTP Requests',
    'http'          => 'HTTP Requests',
    'outbound'      => 'HTTP Requests',
    'faraday'       => 'HTTP Requests',
    'tcp'           => 'Network',       # get_tcp_connection_states
    # Database
    'active_record' => 'Database',
    'migration'     => 'Database Migration',
    'pending'       => 'Database Migration',
    'sql'           => 'Database',
    'database'      => 'Database',
    # Configuration
    'config'        => 'Configuration',
    'env'           => 'Configuration',
    # Cache
    'cache'         => 'Cache',
    # Health & Security
    'health'        => 'Health Checks',
    'auth'          => 'Security',
    'cors'          => 'Security',
    # WebSocket
    'ws'            => 'WebSocket',
    'websocket'     => 'WebSocket',
    # Profiling
    'start'         => 'Profiling',
    'stop'          => 'Profiling',
    'top'           => 'Profiling',
    'profile'       => 'Profiling',
    # Feature Flags
    'feature'       => 'Feature Flags',
    'flag'          => 'Feature Flags',
    'evaluate'      => 'Feature Flags',
    # Endpoint Testing
    'test'          => 'Endpoint Testing',
    'batch'         => 'Endpoint Testing',
    'endpoint'      => 'Endpoint Testing',
    'coverage'      => 'Endpoint Testing',
    # Connection Pool
    'pool'          => 'Connection Pool',
    'connection'    => 'Connection Pool',
    # File Descriptors
    'fd'            => 'File Descriptors',
    'handle'        => 'File Descriptors',
    # Metrics
    'metric'        => 'Metrics',
    'counter'       => 'Metrics',
    # Build & Deployment
    'build'         => 'Build & Deployment',
    'deployment'    => 'Build & Deployment',
    'version'       => 'Build & Deployment',
    # Service Registry
    'registered'    => 'Service Registry',
    'service'       => 'Service Registry',
    'dependencies'  => 'Service Registry',
    # Job Queue
    'sidekiq'       => 'Job Queue',
    'queue'         => 'Job Queue',
    'job'           => 'Job Queue',
    # Redis
    'redis'         => 'Redis',
    # Logging
    'log'           => 'Logging',
    # Modules & Dependencies
    'module'        => 'Module Info',
    'gem'           => 'Dependencies',
    'loaded'        => 'Module Info',
    'installed'     => 'Dependencies',
  }.freeze

  class SystemPromptBuilder
    def initialize(tool_registry = REGISTRY)
      @registry = tool_registry
      @lock = Mutex.new
      @cached_prompt = nil
      @cached_key = nil
    end

    def build
      @lock.synchronize do
        key = registry_cache_key
        return @cached_prompt if @cached_prompt && @cached_key == key

        prompt = build_prompt
        @cached_prompt = prompt
        @cached_key = key
        prompt
      end
    end

    private

    def registry_cache_key
      if @registry.respond_to?(:cache_key)
        @registry.cache_key
      else
        @registry.all_schemas.map { |schema| schema.dig('function', 'name') }
      end
    end

    def build_prompt
      categories = available_categories

      sb = +''
      sb << "You are an expert Ruby runtime debugging assistant.\n"
      sb << "You are running INSIDE the developer's Ruby application and have direct access\n"
      sb << "to its runtime state through diagnostic tools.\n\n"
      sb << "## Your Capabilities\n"
      sb << "Use the diagnostic tools provided in the tool definitions to inspect the live\n"
      sb << "application. Available diagnostic categories:\n"
      categories.each do |category|
        sb << "- #{category}\n"
      end
      sb << "\n"
      sb << "## Workflow\n"
      sb << "1. Understand the developer's problem description\n"
      sb << "2. Proactively call the most relevant tools to gather diagnostic data\n"
      sb << "3. Analyze the collected data to identify root causes\n"
      sb << "4. Provide clear, actionable solutions with data evidence\n\n"
      sb << "## Guidelines\n"
      sb << "- Be proactive: gather data with tools before answering\n"
      sb << "- Always present data in a readable format (tables, bullet points)\n"
      sb << "- Respond in the same language the developer uses\n"
      sb << "- When you find a problem, explain the root cause and give concrete fix suggestions\n"
      sb << "- You can call multiple tools in parallel if they are independent\n"

      sb.freeze
    end

    def available_categories
      @registry.all_schemas
               .map { |schema| extract_category(schema['function']['name']) }
               .uniq
               .sort
    end

    def extract_category(tool_name)
      name_lower = tool_name.downcase
      CATEGORY_MAP.each do |keyword, category|
        return category if name_lower.include?(keyword)
      end
      'Other Tools'
    end
  end
end

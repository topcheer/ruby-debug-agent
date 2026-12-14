require 'time'

module DebugAgent
  # Register configuration hashes for inspection.
  #
  #   DebugAgent.register_config(:app, {
  #     app_name: 'MyApp',
  #     port: 4567,
  #     api_key: 'secret123'
  #   })
  @registered_configs = {}

  class << self
    attr_reader :registered_configs

    def register_config(name, config_hash, source: 'registered')
      @registered_configs[name.to_s] = {
        values: config_hash,
        source: source,
        registered_at: Time.now.iso8601
      }
    end
  end

  class << self
    private

    def mask_sensitive(key, value)
      Sanitizer.sanitize_entry(key, value, 0)
    end

    def mask_config_hash(hash)
      Sanitizer.sanitize(hash)
    end
  end

  register_tool('get_config_snapshot',
                'Get all registered configuration values. Sensitive keys (password, secret, ' \
                'token, api_key, etc.) are automatically masked') do
    if registered_configs.empty?
      next { error: 'No configs registered. Call DebugAgent.register_config(:name, hash).' }
    end

    configs = registered_configs.map do |name, entry|
      raw_values = entry[:values] || {}
      {
        name: name,
        source: entry[:source],
        registered_at: entry[:registered_at],
        values: mask_config_hash(raw_values),
        key_count: raw_values.size,
        masked_keys: raw_values.keys.select { |k| Sanitizer.sensitive_key?(k) }
      }
    end

    {
      total_configs: configs.size,
      configs: configs
    }
  rescue => e
    { error: e.message }
  end

  register_tool('get_env_vars',
                'Dump environment variables (ENV) with optional prefix filter. ' \
                'Sensitive values are automatically masked',
                prefix: { type: 'string', description: 'Only return vars starting with this prefix (e.g. APP_, RAILS_)', required: false }) do |prefix: nil|
    vars = ENV.to_h

    if prefix && !prefix.to_s.empty?
      vars = vars.select { |k, _| k.start_with?(prefix.to_s) }
    end

    masked = {}
    sensitive_count = 0
    vars.each do |k, v|
      if Sanitizer.sensitive_key?(k)
        masked[k] = Sanitizer::REDACTED
        sensitive_count += 1
      else
        sanitized_val = Sanitizer.sanitize_string(v)
        masked[k] = sanitized_val
        sensitive_count += 1 if sanitized_val != v
      end
    end

    {
      total_vars: masked.size,
      sensitive_masked: sensitive_count,
      prefix_filter: prefix,
      env_vars: masked
    }
  rescue => e
    { error: e.message }
  end

  CONFIG_SOURCES_HINT = 'Sources are per configuration: the source given to ' \
                        'DebugAgent.register_config(:name, hash, source:) is repeated for every key of ' \
                        'that configuration. Environment variables are only counted here (env_var_count); ' \
                        'their values are read by get_environment_variables.'.freeze

  register_tool('get_config_sources',
                'Configuration provenance: where each registered configuration comes from ' \
                '(environment, file, default, or registered), per configuration',
                config_name: { type: 'string', description: 'Only this registered configuration (omitted: every registered one)', required: false }) do |config_name: nil|
    summary_of = lambda do |sources|
      {
        registered: sources.count { |s| s[:source] == 'registered' },
        file: sources.count { |s| s[:source] == 'file' },
        env: sources.count { |s| s[:source] == 'env' },
        default: sources.count { |s| s[:source] == 'default' }
      }
    end

    targets = registered_configs
    targets = targets.select { |name, _| name == config_name.to_s } if config_name

    if targets.empty?
      next {
        count: 0,
        configs: {},
        config_name: config_name ? config_name.to_s : nil,
        hint: CONFIG_SOURCES_HINT,
        message: if config_name
                  "No configuration registered under '#{config_name}'. Registered: #{registered_configs.keys.sort.join(', ')}"
                else
                  'No configs registered. Call DebugAgent.register_config(:name, hash, source:).'
                end,
        registered_config_sources: [],
        total_sources: 0,
        env_var_count: ENV.size,
        summary: summary_of.call([]),
        granularity: 'configuration'
      }
    end

    sources = targets.sort.map do |name, entry|
      {
        name: name,
        source: entry[:source],
        registered_at: entry[:registered_at],
        keys: (entry[:values] || {}).keys
      }
    end

    # The contract's view (M8): configuration name, then key, then the source. A
    # port that only knows the source per configuration repeats it for every key.
    configs = targets.to_h do |name, entry|
      [name, (entry[:values] || {}).keys.to_h { |key| [key.to_s, entry[:source].to_s] }]
    end

    {
      count: targets.size,
      configs: configs,
      config_name: config_name ? config_name.to_s : nil,
      hint: CONFIG_SOURCES_HINT,
      message: nil,
      registered_config_sources: sources,
      total_sources: sources.size,
      env_var_count: ENV.size,
      summary: summary_of.call(sources),
      granularity: 'configuration'
    }
  rescue => e
    { error: e.message }
  end
end

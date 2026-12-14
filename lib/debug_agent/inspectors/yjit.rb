module DebugAgent
  # M8 step 3: YJIT statistics (Ruby 3.1+ with YJIT built in). The tool never
  # switches YJIT on: that is a process-wide decision the host makes at start,
  # so with YJIT off it says how to switch it on and reports nothing else.
  YJIT_ENABLE_HINT = 'start the process with --yjit (or RUBY_YJIT_ENABLE=1) to compile Ruby methods with YJIT'.freeze

  # Every figure of RubyVM::YJIT.runtime_stats, with the keys the runtime gives,
  # made JSON-safe: a non-finite float (NaN, Infinity) has no JSON form and
  # becomes null. Returns [stats, number of values replaced].
  def self.yjit_stats_json_safe(raw)
    replaced = 0
    walk = lambda do |value|
      case value
      when Float
        if value.finite?
          value
        else
          replaced += 1
          nil
        end
      when Hash
        value.to_h { |k, v| [k.to_s, walk.call(v)] }
      when Array
        value.map { |v| walk.call(v) }
      else
        value
      end
    end
    [walk.call(raw), replaced]
  end

  register_tool('get_yjit_stats',
                'YJIT statistics (Ruby 3.1+): whether YJIT is enabled in this process and, when it is, ' \
                'every figure of RubyVM::YJIT.runtime_stats (code size, allocations, invalidations, ...)') do
    yjit = defined?(::RubyVM::YJIT) ? ::RubyVM::YJIT : nil
    enabled = !yjit.nil? && yjit.respond_to?(:enabled?) && yjit.enabled? ? true : false

    unless yjit && enabled
      next {
        available: false,
        enabled: enabled,
        stats: nil,
        ruby_version: RUBY_VERSION,
        message: if yjit
                  "YJIT is built into this Ruby but not enabled in this process; #{YJIT_ENABLE_HINT}."
                else
                  "This Ruby has no RubyVM::YJIT (YJIT needs Ruby 3.1+ built with YJIT); #{YJIT_ENABLE_HINT}."
                end,
        error: nil
      }
    end

    raw = yjit.runtime_stats
    stats, non_finite = yjit_stats_json_safe(raw)
    next {
      available: true,
      enabled: true,
      stats: nil,
      ruby_version: RUBY_VERSION,
      message: 'YJIT is enabled but RubyVM::YJIT.runtime_stats returned nothing.',
      error: nil
    } unless stats.is_a?(Hash)

    {
      available: true,
      enabled: true,
      stats: stats,
      ruby_version: RUBY_VERSION,
      message: nil,
      error: nil,
      stat_count: stats.size,
      non_finite_values: non_finite,
      ruby_description: RUBY_DESCRIPTION
    }
  rescue => e
    { available: false, enabled: false, stats: nil, ruby_version: RUBY_VERSION, message: nil, error: e.message }
  end
end

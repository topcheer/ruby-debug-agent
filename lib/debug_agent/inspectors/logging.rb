require 'time'
require 'thread'
require 'logger'

module DebugAgent
  # Ring buffer of recent log entries and a registry of named loggers.
  #
  #   DebugAgent.register_logger(:app, Rails.logger)
  MAX_LOGS = 1000
  MAX_LOG_MESSAGE_CHARS = 2000
  LOG_LEVELS = %w[debug info warn error fatal].freeze
  LOG_LEVEL_INDEX = { 'DEBUG' => 0, 'INFO' => 1, 'WARN' => 2, 'ERROR' => 3, 'FATAL' => 4, 'ANY' => 5, 'UNKNOWN' => 5 }.freeze
  LOG_CAPTURE = 'Logger#add / <<'.freeze

  @log_buffer = []
  @log_buffer_lock = Mutex.new
  @loggers = {}

  class << self
    attr_reader :loggers

    def register_logger(name, logger)
      @loggers[name.to_s] = logger
    end

    # Invoked by the wrapped Logger#add to push an entry into the ring buffer.
    # +logger+ is the logger that wrote the entry (its registered name and
    # progname are recorded); +at+ is the entry time (tests pass an old one).
    def capture_log(severity, args, logger: nil, at: Time.now)
      args = args.is_a?(Array) ? args : [args]
      # Logger passes (message, progname); pick the meaningful value.
      msg = args.compact.first
      exception = nil
      if msg.is_a?(Exception)
        exception = "#{msg.class}: #{msg.message}"
        raw_msg = exception
      else
        raw_msg = msg.respond_to?(:to_str) ? msg.to_s : msg.inspect
      end
      truncated = raw_msg.length > MAX_LOG_MESSAGE_CHARS
      raw_msg = Sanitizer.sanitize_string(truncated ? raw_msg[0, MAX_LOG_MESSAGE_CHARS] : raw_msg)
      raw_msg += '\u2026' if truncated && !raw_msg.end_with?('\u2026')
      label = severity_label(severity)
      registered = logger && loggers.find { |_, l| l.equal?(logger) }&.first
      progname = (logger.respond_to?(:progname) ? logger.progname : nil) if logger
      progname = args[1] if progname.nil? && args[1].respond_to?(:to_str)
      entry = {
        timestamp: at.utc.iso8601,
        severity: label,
        level: label.downcase,
        logger_name: registered,
        progname: progname&.to_s,
        source: registered || (progname&.to_s if progname && !progname.to_s.empty?),
        message: raw_msg,
        exception: exception && Sanitizer.sanitize_string(exception),
        truncated: truncated
      }
      @log_buffer_lock.synchronize do
        @log_buffer << entry
        @log_buffer.shift if @log_buffer.size > MAX_LOGS
      end
    end

    # Wrap the standard Logger#add / << so all log output flows into the ring
    # buffer. Only wraps once — guarded by checking for the aliased method.
    def install_log_capture
      return false unless defined?(::Logger)
      return true if ::Logger.method_defined?(:_original_add)

      ::Logger.class_eval do
        alias_method :_original_add, :add
        alias_method :_original_lshift, :<<

        def add(severity, *args, &block)
          if block
            msg = args[0]
            msg = block.call if msg.nil?
            DebugAgent.capture_log(severity, [msg], logger: self) rescue nil
            _original_add(severity, msg, *args[1..-1])
          else
            DebugAgent.capture_log(severity, args, logger: self) rescue nil
            _original_add(severity, *args)
          end
        end

        def <<(msg)
          DebugAgent.capture_log(nil, [msg], logger: self) rescue nil
          _original_lshift(msg)
        end
      end
      true
    end

    # Map a Logger severity integer to a human-readable label.
    def severity_label(severity)
      labels = %w[DEBUG INFO WARN ERROR FATAL ANY]
      idx = severity.is_a?(Integer) ? severity : (defined?(::Logger) ? ::Logger::UNKNOWN : 5)
      labels[idx] || 'UNKNOWN'
    end
  end

  # Attempt to wrap Logger at load time (no-op if Logger isn't loaded yet).
  install_log_capture

  LEVEL_MAP = {
    'debug' => defined?(::Logger) ? ::Logger::DEBUG : 0,
    'info'  => defined?(::Logger) ? ::Logger::INFO  : 1,
    'warn'  => defined?(::Logger) ? ::Logger::WARN  : 2,
    'error' => defined?(::Logger) ? ::Logger::ERROR : 3,
    'fatal' => defined?(::Logger) ? ::Logger::FATAL : 4
  }.freeze

  register_tool('get_log_buffer',
                'Return recent log entries captured from the built-in ring buffer (last 1000 entries, ' \
                'Logger#add and << are auto-wrapped), newest first, filtered by level, source, text and age',
                limit: { type: 'integer', description: 'Max number of entries to return (1 to 200, default 20)', required: false },
                level: { type: 'string', description: 'The lowest level to return: debug, info, warn, error, fatal', required: false },
                source: { type: 'string', description: 'Only this logger (its registered name or progname)', required: false },
                contains: { type: 'string', description: 'Only entries whose message holds this text (case-insensitive)', required: false },
                since_seconds: { type: 'integer', description: 'Only entries newer than this many seconds', required: false }) do |limit: 20, level: nil, source: nil, contains: nil, since_seconds: nil|
    entries = @log_buffer_lock.synchronize { @log_buffer.dup }
    total = entries.size

    filters = {
      level: level.nil? || level.to_s.empty? ? nil : level.to_s.downcase,
      source: source.nil? || source.to_s.empty? ? nil : source.to_s,
      contains: contains.nil? || contains.to_s.empty? ? nil : contains.to_s,
      since_seconds: since_seconds.nil? || since_seconds.to_s.empty? ? nil : since_seconds.to_i,
      limit: ToolTimeout.clamp_int(limit, 1, 200, 20)
    }

    min_level = filters[:level] ? LOG_LEVEL_INDEX[filters[:level].upcase] : nil
    filters[:level] = nil if filters[:level] && min_level.nil?
    since_at = filters[:since_seconds] ? Time.now - filters[:since_seconds] : nil

    selected = entries.select do |e|
      next false if min_level && (LOG_LEVEL_INDEX[e[:severity]] || 5) < min_level
      next false if filters[:source] && e[:source] != filters[:source] && e[:logger_name] != filters[:source] && e[:progname] != filters[:source]
      next false if filters[:contains] && !e[:message].to_s.downcase.include?(filters[:contains].downcase)
      next false if since_at && (Time.iso8601(e[:timestamp]) rescue nil).to_i < since_at.to_i

      true
    end

    returned = selected.last(filters[:limit]).reverse.map do |e|
      e.reject { |k, _| k == :truncated }.merge(truncated: e[:truncated] || nil)
    end

    {
      total: total,
      returned: returned.size,
      entries: returned,
      filters: filters,
      # The keys the tool always answered (K4).
      total_captured: total,
      capacity: MAX_LOGS,
      capture_active: defined?(::Logger) && ::Logger.method_defined?(:_original_add),
      capture: LOG_CAPTURE,
      registered_logger_count: loggers.size
    }
  rescue => e
    { error: e.message }
  end

  register_tool('get_logger_info',
                'List registered loggers with configuration: level, device, formatter, progname') do
    if loggers.empty?
      next {
        message: 'No loggers registered. Call DebugAgent.register_logger(:name, logger).',
        capture_active: defined?(::Logger) && ::Logger.method_defined?(:_original_add)
      }
    end

    list = loggers.map do |name, logger|
      info = { name: name, class: logger.class.name }
      info[:level] = severity_label(logger.level) if logger.respond_to?(:level)
      info[:progname] = logger.progname if logger.respond_to?(:progname)

      if defined?(::Logger) && logger.is_a?(::Logger)
        logdev = logger.instance_variable_get(:@logdev)
        dev = logdev&.instance_variable_get(:@dev)
        info[:device] =
          case dev
          when IO then dev.inspect
          when String then dev
          when nil then nil
          else dev.inspect
          end
        formatter = logger.instance_variable_get(:@formatter)
        info[:formatter] = formatter ? formatter.class.name : 'default'
      end
      info
    rescue => e
      { name: name, error: e.message }
    end

    { loggers: list }
  rescue => e
    { error: e.message }
  end

  register_tool('set_log_level',
                "Dynamically change a registered logger's level",
                logger_name: { type: 'string', description: 'Registered logger name' },
                level: { type: 'string', description: 'One of: debug, info, warn, error, fatal' },
                mutating: true) do |logger_name:, level:|
    logger = loggers[logger_name.to_s]
    next({ error: "No logger registered under '#{logger_name}'" }) unless logger
    next({ error: 'Logger does not respond to level=' }) unless logger.respond_to?(:level=)

    target = LEVEL_MAP[level.to_s.downcase]
    next({ error: "Invalid level '#{level}'. Use debug/info/warn/error/fatal." }) unless target

    previous = severity_label(logger.level)
    logger.level = target

    {
      logger: logger_name,
      previous_level: previous,
      new_level: level.to_s.downcase,
      success: true
    }
  rescue => e
    { error: e.message }
  end
end

require 'thread'

module DebugAgent
  # RuntimeSwitch is the process-wide on/off gate of the agent.
  #
  # Without the opt-in (Config#runtime_toggle) it is always open and the agent
  # behaves exactly as before: DEBUG_AGENT_ENABLED=false at start-up is a
  # hard-off that nothing can undo while the process runs.
  #
  # With the opt-in the gate can be closed and opened while the process runs,
  # from two sources:
  #
  #   - a switch file (Config#enabled_file) polled once a second - content
  #     true/false, 1/0, yes/no, on/off, enabled/disabled; a missing, unreadable
  #     or unparsable file keeps the last state;
  #   - DebugAgent.set_enabled, for applications that drive the switch from
  #     their own admin UI or config centre. The result sticks until the file
  #     content changes.
  #
  # While the gate is closed every agent route is passed through to the wrapped
  # app as if the agent were not mounted (before CORS, auth, rate limiting and
  # body limits, so nothing of the agent is visible) and the flight recorder
  # pauses. A request that already passed the gate finishes; sessions, history
  # and the ring buffers are kept for when the gate reopens.
  #
  # The gate is per process. A thread does not survive a fork, so each Puma or
  # Unicorn worker restarts the file poller for itself on first use and then
  # follows the switch file on its own; DebugAgent.set_enabled switches only
  # the process that calls it.
  #
  # There is deliberately no HTTP endpoint for the switch: a switched-off agent
  # must offer nothing to probe, and an admin endpoint would need its own auth.
  module RuntimeSwitch
    # How often the switch file is re-read.
    POLL_INTERVAL = 1.0

    ON_WORDS = %w[true 1 yes on enabled].freeze
    OFF_WORDS = %w[false 0 no off disabled].freeze

    @mutex = Mutex.new
    @toggleable = false
    @open = true
    @file = nil # switch file; nil = no file polling
    @last_content = nil # last content applied from the file
    @warned = nil # kind of the last warning (each kind is logged once)
    @thread = nil
    @stop = false
    @wake = ConditionVariable.new
    @pid = nil # process the state belongs to (a fork does not carry threads)
    @fork_guard = Mutex.new # only ever held while repairing the state after a fork

    class << self
      # Applies the opt-in and the switch file. Called when the agent is
      # mounted; it runs once per process: the first configuration wins, like
      # the flight recorder, and an already configured gate is left untouched.
      def configure(config)
        check_fork
        @mutex.synchronize do
          @pid = Process.pid
          return if @toggleable

          @toggleable = config.respond_to?(:runtime_toggle) && config.runtime_toggle == true
          return unless @toggleable

          file = config.respond_to?(:enabled_file) ? config.enabled_file.to_s : ''
          return if file.empty?

          @file = file
          # The file decides the initial state; when it cannot be read or
          # parsed the agent starts open (the operator asked for a toggle, not
          # for "off").
          content, readable = read_switch_file(file)
          if readable && !(state = parse_switch_content(content)).nil?
            @last_content = content
            @open = state
          end
          start_poller
        end
        nil
      end

      # Whether the agent currently serves requests and samples.
      def enabled?
        check_fork
        @mutex.synchronize { @open }
      end

      # Opens or closes the gate and reports whether the call had an effect.
      # It is a no-op (false) unless runtime_toggle was opted into: a hard-off
      # agent (DEBUG_AGENT_ENABLED=false) can then also never be switched on
      # from inside the process.
      def set_enabled(enabled)
        check_fork
        state = enabled == true
        @mutex.synchronize do
          return false unless @toggleable

          apply(state, 'API')
          true
        end
      end

      # One step of the poller: applies the file only when its content changed
      # since the last application, so a programmatic set_enabled is not
      # overwritten every second.
      def poll_switch_file
        file = @mutex.synchronize { @file }
        return if file.nil?

        content, readable = read_switch_file(file) # outside the lock: a slow file must not stall requests
        @mutex.synchronize { apply_file(file, content, readable) }
        nil
      end

      # The poller thread, or nil while no switch file is watched.
      def poller_thread
        @mutex.synchronize { @thread }
      end

      # Restores the start-up state between tests: stops the poller and makes
      # the switch inert and open again.
      def reset(toggleable = false)
        thread = nil
        @mutex.synchronize do
          @stop = true
          thread = @thread
          @thread = nil
          @file = nil
          @last_content = nil
          @warned = nil
          @toggleable = toggleable == true
          @open = true
          @wake.signal if thread
        end
        thread.join(5) if thread && thread != Thread.current
        nil
      end

      private

      # A plain thread does not survive a fork: a Puma or Unicorn worker that
      # was forked after the agent was mounted inherits the gate state but not
      # the poller (nor a usable mutex). The first use in the new process
      # repairs both - each worker then polls the file for itself, while
      # DebugAgent.set_enabled keeps meaning "this process".
      def check_fork
        pid = Process.pid
        return if pid == @pid # unlocked: a stale read only repeats the check

        @fork_guard.synchronize do
          return if pid == @pid

          @pid = pid
          @mutex = Mutex.new # the old one may be locked forever by a thread the fork dropped
          @wake = ConditionVariable.new
          @thread = nil
          start_poller
        end
        nil
      end

      # Under @mutex.
      def start_poller
        return if @file.nil?

        @stop = false
        @thread = Thread.new { run_loop }
        @thread.report_on_exception = false
      end

      # Under @mutex. Logs a state change once.
      def apply(state, source)
        return if @open == state

        @open = state
        warn "[debug-agent] runtime switch: agent #{on_off(state)} (#{source})"
      end

      # Under @mutex.
      def apply_file(file, content, readable)
        unless readable
          warn_once('read', "switch file #{file} cannot be read; the last state is kept")
          return
        end
        return if content == @last_content

        state = parse_switch_content(content)
        if state.nil?
          warn_once('parse', "switch file #{file} holds #{content.inspect} (want true/false); the last state is kept")
          return
        end
        @last_content = content
        @warned = nil
        apply(state, "file #{file}")
      end

      # Logs each kind of problem once until a valid change is applied.
      def warn_once(kind, message)
        return if @warned == kind

        @warned = kind
        warn "[debug-agent] runtime switch: #{message}"
      end

      def run_loop
        Thread.current.report_on_exception = false
        Thread.current.name = 'debug-agent-runtime-switch' if Thread.current.respond_to?(:name=)
        loop do
          @mutex.synchronize { @wake.wait(@mutex, POLL_INTERVAL) unless @stop }
          break if @stop

          poll_switch_file
        end
      end

      # => [trimmed content, readable]
      def read_switch_file(path)
        # Binary mode: a file with bytes that are not valid UTF-8 is still
        # compared and unparsable content is reported, never raised.
        content = File.read(path, mode: 'rb').to_s.strip
        [content, true]
      rescue StandardError
        ['', false]
      end

      # Maps the file content onto true / false; nil when unparsable.
      def parse_switch_content(content)
        word = content.to_s.strip.downcase
        return true if ON_WORDS.include?(word)
        return false if OFF_WORDS.include?(word)

        nil
      end

      def on_off(state)
        state ? 'enabled' : 'disabled'
      end
    end
  end

  class << self
    # Opens or closes the agent's runtime gate; see RuntimeSwitch. Returns
    # whether the call had an effect (false without the opt-in).
    def set_enabled(enabled)
      RuntimeSwitch.set_enabled(enabled)
    end

    # Whether the agent currently serves requests and samples.
    def enabled?
      RuntimeSwitch.enabled?
    end
  end
end

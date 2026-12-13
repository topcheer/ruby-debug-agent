require 'open3'
require 'thread'

module DebugAgent
  # Tool execution timeout backstop, cooperative cancellation, bounded worker
  # pools, and reaped subprocess helper (M5 shared contract).
  #
  # MRI Ruby threads cannot be safely killed asynchronously (and Timeout.timeout
  # injects an asynchronous exception that can break ensure blocks). Instead:
  # - Every tool call runs on a fixed-size reusable worker pool (TOOL_POOL,
  #   max 16 workers) with a monotonic deadline and a cooperative ToolContext.
  # - When the registry deadline expires, the caller returns immediately with
  #   {"error": "tool '<name>' timed out after <N> seconds"} and broadcasts the
  #   timeout signal to the ToolContext.
  # - Once the registry's own deadline fires, that exact timeout error is always
  #   returned regardless of whether the tool raises, returns normally, or never
  #   settles. A caller-initiated CancelSignal before the deadline is NOT a
  #   timeout and preserves the tool's own result or error.
  # - When all worker slots are occupied by hung tools, further calls are
  #   rejected cleanly instead of spawning unbounded threads.
  # - Blocking in-tool I/O and host callbacks run on a separate bounded pool
  #   (IO_POOL, max 16 workers) so a tool on TOOL_POOL can never deadlock.
  module ToolTimeout
    TOOL_TIMEOUT_ENV = 'DEBUG_AGENT_TOOL_TIMEOUT_SECONDS'.freeze
    DEFAULT_TOOL_TIMEOUT_SECONDS = 30.0
    MAX_INFLIGHT_TOOL_WORKERS = 16
    MAX_INFLIGHT_IO_WORKERS = 16
    MAX_CONCURRENT_TOOL_CALLS = 4

    class ToolTimeoutError < StandardError; end
    class ToolSaturatedError < StandardError; end

    # Lightweight cooperative cancellation signal for caller-initiated cancels.
    class CancelSignal
      def initialize
        @mutex = Mutex.new
        @cancelled = false
        @callbacks = []
      end

      def cancelled?
        @mutex.synchronize { @cancelled }
      end

      def cancel!
        cbs = nil
        @mutex.synchronize do
          return if @cancelled

          @cancelled = true
          cbs = @callbacks.dup
          @callbacks.clear
        end
        cbs.each { |cb| cb.call rescue nil }
      end

      def on_cancel(&block)
        return unless block

        already = false
        @mutex.synchronize do
          if @cancelled
            already = true
          else
            @callbacks << block
          end
        end
        block.call if already
      end
    end

    # Deadline and cooperative cancellation context for a single tool invocation.
    class ToolContext
      attr_reader :timeout_seconds, :deadline

      def initialize(timeout_seconds, parent_signal: nil)
        @timeout_seconds = [timeout_seconds.to_f, 0.001].max
        @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout_seconds
        @parent_signal = parent_signal
        @mutex = Mutex.new
        @cv = ConditionVariable.new
        @timed_out = false
        @caller_cancelled = false

        if @parent_signal && @parent_signal.respond_to?(:on_cancel)
          @parent_signal.on_cancel { cancel_by_caller! }
        end
      end

      def remaining_seconds
        rem = @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        rem > 0.0 ? rem : 0.0
      end

      def timed_out?
        @mutex.synchronize { @timed_out }
      end

      def caller_cancelled?
        @mutex.synchronize { @caller_cancelled } ||
          (@parent_signal&.respond_to?(:cancelled?) && @parent_signal.cancelled?) || false
      end

      def cancelled?
        timed_out? || caller_cancelled? || remaining_seconds <= 0.0
      end

      def cancel_for_timeout!
        @mutex.synchronize do
          return if @timed_out

          @timed_out = true
          @cv.broadcast
        end
      end

      def cancel_by_caller!
        @mutex.synchronize do
          return if @caller_cancelled

          @caller_cancelled = true
          @cv.broadcast
        end
      end

      # Sleep up to +seconds+ or until cancelled / deadline expires.
      # Returns true if interrupted by cancellation or deadline, false otherwise.
      def sleep(seconds)
        target = [seconds.to_f, 0.0].max
        end_at = [Process.clock_gettime(Process::CLOCK_MONOTONIC) + target, @deadline].min
        @mutex.synchronize do
          loop do
            return true if @timed_out || @caller_cancelled
            if @parent_signal&.respond_to?(:cancelled?) && @parent_signal.cancelled?
              @caller_cancelled = true
              return true
            end

            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            rem = end_at - now
            return remaining_seconds <= 0.0 if rem <= 0.0

            @cv.wait(@mutex, rem)
          end
        end
      end
    end

    # Fixed-size, fork-safe, reusable worker thread pool with non-blocking
    # saturation rejection.
    class BoundedWorkerPool
      attr_reader :max_workers

      def initialize(max_workers:, name: 'debug-agent-worker')
        @max_workers = [max_workers.to_i, 1].max
        @name = name
        @mutex = Mutex.new
        reset_locked!
      end

      def submit(tool_ctx: nil, on_done:, &block)
        @mutex.synchronize do
          reset_locked! if @pid != Process.pid
          return false if @shutdown
          return false if @in_flight >= @max_workers

          @in_flight += 1
          if @idle_workers == 0 && @workers.size < @max_workers
            spawn_worker_locked!
          end
          @queue << [block, tool_ctx, on_done]
          true
        end
      end

      def in_flight
        @mutex.synchronize do
          reset_locked! if @pid != Process.pid
          @in_flight
        end
      end

      def live_workers
        @mutex.synchronize do
          reset_locked! if @pid != Process.pid
          @workers.count(&:alive?)
        end
      end

      def shutdown
        workers_to_stop = nil
        @mutex.synchronize do
          @shutdown = true
          workers_to_stop = @workers.dup
          workers_to_stop.size.times { @queue << :shutdown }
        end
        workers_to_stop.each { |w| w.join(0.2) }
      end

      private

      def reset_locked!
        @pid = Process.pid
        @queue = Queue.new
        @workers = []
        @in_flight = 0
        @idle_workers = 0
        @shutdown = false
      end

      def spawn_worker_locked!
        idx = @workers.size + 1
        worker_name = "#{@name}-#{idx}"
        queue = @queue
        t = Thread.new do
          Thread.current.report_on_exception = false
          Thread.current.name = worker_name if Thread.current.respond_to?(:name=)
          loop do
            @mutex.synchronize { @idle_workers += 1 }
            job = queue.pop
            @mutex.synchronize { @idle_workers -= 1 }
            break if job == :shutdown

            block, tool_ctx, on_done = job
            val = nil
            err = nil
            prev_ctx = Thread.current[:debug_agent_tool_ctx]
            begin
              Thread.current[:debug_agent_tool_ctx] = tool_ctx
              val = block.call
            rescue StandardError => e
              err = e
            ensure
              Thread.current[:debug_agent_tool_ctx] = prev_ctx
              @mutex.synchronize { @in_flight -= 1 if @in_flight > 0 }
              on_done.call(val, err)
            end
          end
        end
        @workers << t
      end
    end

    TOOL_POOL = BoundedWorkerPool.new(max_workers: MAX_INFLIGHT_TOOL_WORKERS, name: 'debug-agent-tool')
    IO_POOL = BoundedWorkerPool.new(max_workers: MAX_INFLIGHT_IO_WORKERS, name: 'debug-agent-io')

    module_function

    def current_context
      Thread.current[:debug_agent_tool_ctx]
    end

    def remaining_timeout(cap)
      ctx = current_context
      return [cap.to_f, 0.001].max unless ctx

      [[cap.to_f, ctx.remaining_seconds].min, 0.001].max
    end

    def cooperative_sleep(seconds)
      ctx = current_context
      if ctx
        ctx.sleep(seconds)
      else
        Kernel.sleep([seconds.to_f, 0.0].max)
        false
      end
    end

    def format_timeout_seconds(seconds)
      val = seconds.to_f
      if val == val.to_i
        val.to_i.to_s
      else
        format('%g', val)
      end
    end

    def timeout_error_message(name, seconds)
      "tool '#{name}' timed out after #{format_timeout_seconds(seconds)} seconds"
    end

    def tool_timeout_from_env
      parse_timeout_seconds(ENV[TOOL_TIMEOUT_ENV], DEFAULT_TOOL_TIMEOUT_SECONDS)
    end

    def parse_timeout_seconds(raw, default = DEFAULT_TOOL_TIMEOUT_SECONDS)
      return default if raw.nil?

      str = raw.to_s.strip
      return default if str.empty?

      val = Float(str)
      return default unless val.finite? && val > 0.0

      val
    rescue ArgumentError, TypeError
      default
    end

    def clamp_int(raw, min_val, max_val, default_val)
      val = raw.nil? || raw.to_s.strip.empty? ? default_val : raw.to_i
      val = default_val if val <= 0
      [[val, min_val].max, max_val].min
    end

    # Execute +block+ on the bounded tool pool with a hard deadline.
    # Once the registry's own deadline fires, ToolTimeoutError with the exact
    # standardized message is always raised regardless of how the tool reacts.
    def run_in_tool_pool(name, timeout_seconds:, cancel_signal: nil, pool: TOOL_POOL, &block)
      effective = [timeout_seconds.to_f, 0.001].max
      tool_ctx = ToolContext.new(effective, parent_signal: cancel_signal)
      done_mutex = Mutex.new
      done_cv = ConditionVariable.new
      done = false
      value = nil
      error = nil

      on_done = lambda do |val, err|
        done_mutex.synchronize do
          value = val
          error = err
          done = true
          done_cv.broadcast
        end
      end

      submitted = pool.submit(tool_ctx: tool_ctx, on_done: on_done) { block.call(tool_ctx) }
      unless submitted
        raise ToolSaturatedError, "tool '#{name}' rejected: too many timed-out tool calls still running"
      end

      done_mutex.synchronize do
        until done
          rem = tool_ctx.remaining_seconds
          if rem <= 0.0
            tool_ctx.cancel_for_timeout!
            raise ToolTimeoutError, timeout_error_message(name, effective)
          end
          done_cv.wait(done_mutex, rem)
        end
      end

      if tool_ctx.timed_out? || (!tool_ctx.caller_cancelled? && tool_ctx.remaining_seconds <= 0.0)
        tool_ctx.cancel_for_timeout!
        raise ToolTimeoutError, timeout_error_message(name, effective)
      end

      raise error if error

      value
    end

    # Execute a blocking I/O operation or host callback on the separate bounded
    # IO_POOL with a timeout clamped to the active tool deadline.
    def run_io(timeout_seconds, label: 'operation', pool: IO_POOL, &block)
      effective = remaining_timeout(timeout_seconds)
      parent_ctx = current_context
      if parent_ctx && parent_ctx.cancelled?
        raise ToolTimeoutError, "#{label} timed out after #{format_timeout_seconds(effective)}s"
      end

      done_mutex = Mutex.new
      done_cv = ConditionVariable.new
      done = false
      value = nil
      error = nil

      on_done = lambda do |val, err|
        done_mutex.synchronize do
          value = val
          error = err
          done = true
          done_cv.broadcast
        end
      end

      submitted = pool.submit(tool_ctx: parent_ctx, on_done: on_done, &block)
      unless submitted
        raise ToolTimeoutError, "#{label} rejected: too many slow I/O calls still running"
      end

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + effective
      done_mutex.synchronize do
        until done
          rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if rem <= 0.0
            raise ToolTimeoutError, "#{label} timed out after #{format_timeout_seconds(effective)}s"
          end
          done_cv.wait(done_mutex, rem)
        end
      end

      raise error if error

      value
    end

    # Run a fixed argv command with a hard timeout, killing and reaping the child
    # process on expiry. Returns [stdout_string, nil] on success or [nil, error].
    def run_subprocess(command, timeout: 5.0)
      effective = remaining_timeout(timeout)
      Open3.popen3(*command) do |stdin, stdout, stderr, wait_thr|
        stdin.close rescue nil
        out_thr = Thread.new { stdout.read.to_s rescue '' }
        err_thr = Thread.new { stderr.read.to_s rescue '' }
        out_thr.report_on_exception = false
        err_thr.report_on_exception = false

        unless wait_thr.join(effective)
          pid = wait_thr.pid
          Process.kill('TERM', pid) rescue nil
          unless wait_thr.join(0.05)
            Process.kill('KILL', pid) rescue nil
            wait_thr.join
          end
          stdout.close rescue nil
          stderr.close rescue nil
          out_thr.join(0.2)
          err_thr.join(0.2)
          next [nil, "#{command.first} timed out after #{format_timeout_seconds(effective)}s"]
        end

        status = wait_thr.value
        out_text = out_thr.value
        err_text = err_thr.value
        next [out_text, nil] if status.success?

        detail = status.exitstatus ? "exit status #{status.exitstatus}" : status.to_s
        first_err = err_text.strip.lines.first&.strip
        detail += ": #{first_err}" if first_err && !first_err.empty?
        [nil, "#{command.first} failed: #{detail}"]
      end
    rescue StandardError => e
      [nil, "#{command.first} failed: #{e.message}"]
    end
  end
end

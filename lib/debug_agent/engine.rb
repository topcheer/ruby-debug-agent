require 'json'

module DebugAgent
  # StreamHandler implementation used internally by the engine
  class EngineStreamHandler < StreamHandler
    attr_reader :tool_calls, :usage, :had_error, :content

    def initialize(callback)
      @callback = callback
      @tool_calls = []
      @usage = nil
      @had_error = false
      @content = +''
    end

    def on_content(chunk)
      @content << chunk
      @callback.on_content(chunk)
    end

    def on_complete(tool_calls, finish_reason, usage)
      @tool_calls = tool_calls
      @usage = usage
    end

    def on_error(error)
      @had_error = true
      @callback.on_error(Sanitizer.sanitize_string("LLM API error: #{error.message}"))
    end
  end

  class DebugEngine
    CANCELLED_TOOL_RESULT = '{"error":"cancelled by user"}'.freeze

    attr_reader :tools

    def initialize(config = nil)
      @config = config || Config.from_env
      DebugAgent.set_allow_mutating_tools(@config.allow_mutating_tools)
      if @config.respond_to?(:tool_timeout_seconds)
        DebugAgent.set_default_tool_timeout(@config.tool_timeout_seconds)
      end
      if @config.respond_to?(:tool_result_max_chars)
        DebugAgent.set_default_tool_result_max_chars(@config.tool_result_max_chars)
      end
      DebugAgent.warn_if_unauthenticated(@config)
      # Flight recorder: one sampler per process, first start wins (0 disables).
      MetricHistory.start(@config.respond_to?(:metrics_interval_seconds) ? @config.metrics_interval_seconds : nil)
      @llm = LLMClient.new(@config.llm)
      @tools = REGISTRY

      @prompt_builder = SystemPromptBuilder.new(@tools)
      @prompt_builder.build

      @context_compressor = ContextCompressor.new(
        @llm, @config.llm.model, @config.llm.temperature, @config.llm.context_window_tokens
      )

      @sessions = {}
      @mutex = Mutex.new
    end

    def system_prompt
      @prompt_builder.build
    end

    # Runs one user turn. An optional +cancel_signal+ (or a callback exposing
    # #cancel_signal, as SseCallback does for HTTP requests) lets the engine
    # stop at checkpoints without interrupting an in-flight model or tool call
    # (C1.4, C1.6, C1.7). Library callers passing no signal see no change.
    def chat(message, session_id = 'default', callback = nil, cancel_signal: nil)
      callback ||= ChatCallback.new
      signal = cancel_signal || (callback.respond_to?(:cancel_signal) ? callback.cancel_signal : nil)

      session = get_or_create_session(session_id)
      session.add_message({ 'role' => 'user', 'content' => message })

      run_tool_loop(session, callback, signal)
    end

    def clear_session(session_id = 'default')
      @mutex.synchronize do
        session = @sessions[session_id]
        session&.clear
      end
    end

    # Number of live sessions (diagnostics / tests).
    def session_count
      @mutex.synchronize { @sessions.length }
    end

    private

    def get_or_create_session(session_id)
      session_id = 'default' if session_id.nil? || session_id.empty?

      @mutex.synchronize do
        session = @sessions[session_id]
        if session
          if session_expired?(session)
            # Idle beyond the TTL: drop the stale history and start over.
            session = new_session(session_id)
            @sessions[session_id] = session
          end
          return session
        end

        session = new_session(session_id)
        @sessions[session_id] = session
        evict_overflow_sessions
        session
      end
    end

    def new_session(session_id)
      ChatSession.new(session_id, @config.max_history_messages)
    end

    def session_expired?(session)
      ttl = @config.session_ttl_seconds
      return false if ttl.nil? || ttl <= 0

      Time.now - session.last_active_at > ttl
    end

    # Keeps the session table within max_sessions by dropping the
    # least-recently-active sessions. 0 (or nil) disables the cap.
    # Caller holds @mutex.
    def evict_overflow_sessions
      max = @config.max_sessions
      return if max.nil? || max <= 0

      while @sessions.length > max
        oldest_id = @sessions.min_by { |_id, s| s.last_active_at }&.first
        break if oldest_id.nil?

        @sessions.delete(oldest_id)
      end
    end

    def run_tool_loop(session, cb, cancel_signal = nil)
      max_rounds = @config.llm.max_tool_rounds
      prompt = system_prompt
      tool_schemas = @tools.all_schemas

      max_rounds.times do |round_num|
        # Checkpoint 1 (C1.6): before each model call (and before compression).
        return if cancelled?(cancel_signal)

        # Context compression
        if round_num > 0 && @context_compressor.needs_compression?(session.current_context_tokens)
          result = @context_compressor.compress(session)
          if result
            cb.on_content("\n\n> [Context auto-compressed: #{result.original_tokens} -> ~#{result.compressed_tokens} tokens (#{result.strategy})]\n\n")
            cb.on_context_compressed(result.original_tokens, result.compressed_tokens, result.removed_rounds)
          end
          return if cancelled?(cancel_signal)
        end

        messages = [{ 'role' => 'system', 'content' => prompt }] + session.messages

        handler = EngineStreamHandler.new(cb)
        @llm.chat_stream_raw(messages, tool_schemas, 'auto', handler)

        return if handler.had_error

        session.record_token_usage(handler.usage) if handler.usage

        if handler.tool_calls.empty?
          # After tool calls, if LLM returns empty content, prompt it to summarize
          if handler.content.strip.empty? && round_num > 0
            return if cancelled?(cancel_signal)

            session.add_message({ 'role' => 'assistant', 'content' => '' })
            session.add_message({
              'role' => 'user',
              'content' => 'You called tools but did not provide any analysis. ' \
                'Please summarize the key findings from the tool results above and ' \
                'provide actionable recommendations.'
            })
            next
          end

          # Final answer: keep produced text even if the client left mid-stream (C1.7).
          unless cancelled?(cancel_signal) && handler.content.empty?
            session.add_message({ 'role' => 'assistant', 'content' => handler.content })
          end
          return if cancelled?(cancel_signal)

          cb.on_complete
          return
        end

        # Execute tool calls (contiguous read-only calls run concurrently up to
        # MAX_CONCURRENT_TOOL_CALLS while mutating calls stay strictly serial).
        session.add_message({
          'role' => 'assistant',
          'content' => handler.content,
          'tool_calls' => handler.tool_calls
        })

        execute_tool_calls(handler.tool_calls, session, cb, cancel_signal)
        return if cancelled?(cancel_signal)
      end

      # Checkpoint 3 (C1.6): before the forced final summary.
      return if cancelled?(cancel_signal)

      # Max rounds — force final summary
      final_messages = [{ 'role' => 'system', 'content' => prompt }] + session.messages
      final_messages << {
        'role' => 'system',
        'content' => 'You have reached the maximum number of tool-calling rounds. ' \
          'Based on all the diagnostic data you have gathered so far, ' \
          'provide a comprehensive analysis and actionable recommendations NOW. ' \
          'Do not attempt to call more tools.'
      }

      handler = EngineStreamHandler.new(cb)
      @llm.chat_stream_raw(final_messages, [], 'none', handler)
      return if handler.had_error || cancelled?(cancel_signal)

      cb.on_complete
    end

    def cancelled?(cancel_signal)
      !cancel_signal.nil? && cancel_signal.cancelled?
    end

    def append_cancelled_tool_result(tc, session)
      session.add_message({
        'role' => 'tool',
        'tool_call_id' => tc['id'],
        'content' => CANCELLED_TOOL_RESULT
      })
    end

    def execute_tool_calls(tool_calls, session, cb, cancel_signal = nil)
      partition_tool_batches(tool_calls).each do |mode, batch|
        if cancelled?(cancel_signal)
          batch.each { |tc| append_cancelled_tool_result(tc, session) }
          next
        end

        if mode == :concurrent && batch.size > 1
          execute_concurrent_batch(batch, session, cb, cancel_signal)
        else
          execute_serial_batch(batch, session, cb, cancel_signal)
        end
      end
    end

    def execute_serial_batch(batch, session, cb, cancel_signal)
      batch.each do |tc|
        if cancelled?(cancel_signal)
          append_cancelled_tool_result(tc, session)
          next
        end

        tool_name = tc['function']['name']
        raw_args = tc['function']['arguments']
        cb.on_tool_start(tool_name, raw_args)
        result_str = run_single_tool_call(tool_name, raw_args)
        cb.on_tool_result(tool_name, result_str)
        session.add_message({
          'role' => 'tool',
          'tool_call_id' => tc['id'],
          'content' => result_str
        })
      end
    end

    def partition_tool_batches(tool_calls)
      batches = []
      tool_calls.each do |tc|
        tool_name = tc.dig('function', 'name')
        is_mutating = @tools.respond_to?(:mutating?) && @tools.mutating?(tool_name)
        if is_mutating
          batches << [:serial, [tc]]
        elsif batches.last && batches.last[0] == :concurrent
          batches.last[1] << tc
        else
          batches << [:concurrent, [tc]]
        end
      end
      batches
    end

    def execute_concurrent_batch(batch, session, cb, cancel_signal = nil)
      results = Array.new(batch.size)
      work = Queue.new
      batch.each_with_index { |tc, idx| work << [idx, tc] }

      cb_mutex = Mutex.new
      worker_count = [batch.size, ToolTimeout::MAX_CONCURRENT_TOOL_CALLS].min
      workers = Array.new(worker_count) do
        Thread.new do
          Thread.current.report_on_exception = false
          loop do
            break if cancelled?(cancel_signal)

            item = begin
              work.pop(true)
            rescue ThreadError
              nil
            end
            break unless item

            idx, tc = item
            tool_name = tc['function']['name']
            raw_args = tc['function']['arguments']
            cb_mutex.synchronize { cb.on_tool_start(tool_name, raw_args) }
            result_str = run_single_tool_call(tool_name, raw_args)
            results[idx] = result_str
            cb_mutex.synchronize { cb.on_tool_result(tool_name, result_str) }

            # Checkpoint 2 (C1.6): after each tool call ends, stop taking new work.
            break if cancelled?(cancel_signal)
          end
        end
      end
      workers.each(&:join)

      batch.each_with_index do |tc, idx|
        result_str = results[idx]
        if result_str.nil?
          append_cancelled_tool_result(tc, session)
        else
          session.add_message({
            'role' => 'tool',
            'tool_call_id' => tc['id'],
            'content' => result_str
          })
        end
      end
    end

    def run_single_tool_call(tool_name, raw_args)
      args = {}
      begin
        args = JSON.parse(raw_args || '{}')
      rescue JSON::ParserError
      end

      # The M3 sanitizer runs first; the M6 budget is measured on the redacted
      # string. This is the single place a tool result is written (the serial,
      # mutating and concurrent read-only paths all come through here).
      result = Sanitizer.sanitize(@tools.execute(tool_name, args))
      ResultFormatter.format(result, budget: DebugAgent.default_tool_result_max_chars)
    end
  end

  UNAUTHENTICATED_WARNING = '[debug-agent] WARNING: DEBUG_AGENT_API_KEY is not set - the agent UI and API ' \
                            'are unauthenticated; anyone who can reach this port can drive the LLM and ' \
                            'diagnostic tools (safe on localhost only).'.freeze

  class << self
    # Emits a one-line startup warning (stderr only) the first time an engine
    # is created without an API key: anyone who can reach the port can then
    # drive the LLM and every diagnostic tool. Does not change behaviour - only
    # the operator can decide whether the port is reachable. Nothing is printed
    # when a key is configured.
    def warn_if_unauthenticated(config)
      key = config.respond_to?(:api_key) ? config.api_key.to_s : ''
      return unless key.empty?
      return if @unauthenticated_warned

      @unauthenticated_warned = true
      warn UNAUTHENTICATED_WARNING
    end
  end
end

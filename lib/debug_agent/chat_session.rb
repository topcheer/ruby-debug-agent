require 'time'

module DebugAgent
  # defaultMaxHistory is the per-session message cap unless configured otherwise.
  DEFAULT_MAX_HISTORY = 100

  class ChatSession
    attr_accessor :session_id, :messages, :last_token_usage,
                  :cumulative_prompt_tokens, :cumulative_completion_tokens,
                  :last_active_at
    attr_reader :created_at

    # MaxHistory caps messages.length; 0 means unlimited.
    attr_accessor :max_history

    def initialize(session_id, max_history = DEFAULT_MAX_HISTORY)
      @session_id = session_id
      @messages = []
      @created_at = Time.now
      @last_active_at = @created_at
      @last_token_usage = nil
      @cumulative_prompt_tokens = 0
      @cumulative_completion_tokens = 0
      @max_history = max_history.nil? ? DEFAULT_MAX_HISTORY : max_history
    end

    def add_message(msg)
      @messages << msg
      trim_history
      @last_active_at = Time.now
    end

    def replace_messages(msgs)
      @messages = msgs
      @last_active_at = Time.now
    end

    # trimHistory drops the oldest whole rounds until messages.length <= max_history.
    # Cuts only happen at a `user` message boundary so the remaining history never
    # starts with an assistant tool_call or an orphaned tool result (which the LLM
    # API rejects). If no safe cut point exists the history is left untouched.
    def trim_history
      return if @max_history.nil? || @max_history <= 0 || @messages.length <= @max_history

      while @messages.length > @max_history
        cut = nil
        (1...@messages.length).each do |i|
          if @messages[i]['role'] == 'user'
            cut = i
            break
          end
        end
        return if cut.nil?

        @messages = @messages[cut..-1]
      end
    end

    def record_token_usage(usage)
      return unless usage
      @last_token_usage = usage
      @cumulative_prompt_tokens = usage['prompt_tokens'] || 0
      @cumulative_completion_tokens += usage['completion_tokens'] || 0
    end

    def current_context_tokens
      @cumulative_prompt_tokens
    end

    def clear
      @messages = []
      @last_token_usage = nil
      @cumulative_prompt_tokens = 0
      @cumulative_completion_tokens = 0
      @last_active_at = Time.now
    end
  end
end

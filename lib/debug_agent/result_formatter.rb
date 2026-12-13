require 'json'

module DebugAgent
  # Budgeted, shape-aware tool-result formatter (M6 shared contract).
  #
  # The engine serializes every tool result (after M3 redaction) and measures
  # the final string in characters. Within the budget the string is returned
  # exactly as serialized. Over budget, the ORIGINAL result is trimmed by shape
  # in rounds (arrays keep 20, then 10, 5, 2 items; string values keep 2000
  # characters; containers at depth 7 or deeper become a placeholder) until a
  # round fits; if nothing can be trimmed or the last round still does not fit,
  # a small fallback object is returned instead of half a JSON document.
  #
  # Budget: DEBUG_AGENT_TOOL_RESULT_MAX_CHARS, default 12000 characters, clamped
  # to 1000..100000 (unset, empty or not an integer -> 12000).
  module ResultFormatter
    ENV_NAME = 'DEBUG_AGENT_TOOL_RESULT_MAX_CHARS'.freeze
    DEFAULT_BUDGET = 12_000
    MIN_BUDGET = 1_000
    MAX_BUDGET = 100_000

    ARRAY_LIMIT = 50
    STRING_LIMIT = 2_000
    # The top-level container is level 1; objects and arrays both count.
    DEPTH_LIMIT = 6
    KEEPS = [20, 10, 5, 2].freeze

    DEPTH_MARK = '[object, depth limit]'.freeze
    # U+2026 (horizontal ellipsis) followed by the fixed suffix.
    ELLIPSIS = "\u2026".freeze
    SUFFIX = "#{ELLIPSIS} [truncated, total %d chars]".freeze

    # The fallback preview keeps 2000 characters when the budget is at least
    # 2400, otherwise budget - 400, so the fallback object itself stays small.
    FALLBACK_PREVIEW = 2_000
    FALLBACK_FULL_PREVIEW_BUDGET = 2_400
    FALLBACK_RESERVE = 400
    RESULT_TOO_LARGE = 'result too large'.freeze

    # The environment value must be exactly an optional + or - followed by ASCII
    # digits (no trimming; no underscores, floats, exponents or non-ASCII digits).
    INTEGER_PATTERN = /\A[+-]?[0-9]+\z/.freeze

    module_function

    # Budget from DEBUG_AGENT_TOOL_RESULT_MAX_CHARS: unset, empty or not an
    # integer (floats, surrounding whitespace, underscores and non-ASCII digits
    # included) -> DEFAULT_BUDGET; integers (an optional sign + ASCII digits,
    # e.g. "+500" or "0500") are clamped to MIN_BUDGET..MAX_BUDGET (0 and
    # negatives become MIN_BUDGET). Integer objects are clamped the same way.
    def parse_budget(raw)
      number =
        if raw.is_a?(Integer)
          raw
        else
          text = raw.to_s
          return DEFAULT_BUDGET unless INTEGER_PATTERN.match?(text)

          Integer(text, 10)
        end
      [[number, MIN_BUDGET].max, MAX_BUDGET].min
    rescue ArgumentError, TypeError
      DEFAULT_BUDGET
    end

    def budget_from_env
      parse_budget(ENV[ENV_NAME])
    end

    # Returns the final string the engine writes into the tool message.
    # Within the budget this is exactly JSON.generate(result); it is never
    # rebuilt or re-serialized through the trimming code.
    def format(result, budget: DEFAULT_BUDGET)
      limit = parse_budget(budget)
      original = JSON.generate(result)
      return original if original.length <= limit

      KEEPS.each do |keep|
        trimmed, changed = trim(result, keep)
        # A round that changes nothing means there is nothing to trim: the
        # later rounds would change nothing either.
        break unless changed

        text = JSON.generate(trimmed)
        return text if text.length <= limit
      end

      fallback_text(original, limit)
    end

    # One trimming round. Returns [new_value, changed].
    def trim(result, keep)
      state = [false]
      case result
      when Hash
        out = trim_value(result, 1, keep, state)
        out['truncated'] = true if state[0]
        [out, state[0]]
      when Array
        if result.size > ARRAY_LIMIT
          items = result.first(keep).map { |item| trim_value(item, 2, keep, state) }
          [{ 'items' => items, 'items_truncated' => result.size - keep, 'truncated' => true }, true]
        else
          items = result.map { |item| trim_value(item, 2, keep, state) }
          state[0] ? [{ 'items' => items, 'truncated' => true }, true] : [result, false]
        end
      when String
        return [result, false] unless result.length > STRING_LIMIT

        [{ 'result' => truncate_string(result), 'truncated' => true }, true]
      else
        [result, false]
      end
    end

    # Trims +value+ in place of its parent. +level+ is the level the value sits
    # at (the top-level container is level 1). Keys are never trimmed, only
    # values; new containers are built, the input is never mutated. Keys become
    # strings so a tool-owned `truncated` / `<field>_truncated` key is replaced
    # by the formatter's value when trimming.
    def trim_value(value, level, keep, state)
      case value
      when Hash
        if level > DEPTH_LIMIT
          state[0] = true
          return DEPTH_MARK
        end

        out = {}
        # Names of `<field>_truncated` siblings this round produced. A key of the
        # tool's own result with such a name is skipped, so the formatter's value
        # wins whatever the key order (rule 13).
        generated = {}
        value.each do |key, child|
          name = key.to_s
          next if generated.key?(name)

          if child.is_a?(Array)
            child_level = level + 1
            if child_level > DEPTH_LIMIT
              out[name] = DEPTH_MARK
              state[0] = true
            elsif child.size > ARRAY_LIMIT
              out[name] = child.first(keep).map { |item| trim_value(item, child_level + 1, keep, state) }
              out["#{name}_truncated"] = child.size - keep
              generated["#{name}_truncated"] = true
              state[0] = true
            else
              out[name] = child.map { |item| trim_value(item, child_level + 1, keep, state) }
            end
          else
            out[name] = trim_value(child, level + 1, keep, state)
          end
        end
        out
      when Array
        # An array with no containing object has no field name: it becomes
        # items and items_truncated.
        if level > DEPTH_LIMIT
          state[0] = true
          DEPTH_MARK
        elsif value.size > ARRAY_LIMIT
          state[0] = true
          {
            'items' => value.first(keep).map { |item| trim_value(item, level + 1, keep, state) },
            'items_truncated' => value.size - keep
          }
        else
          value.map { |item| trim_value(item, level + 1, keep, state) }
        end
      when String
        return value unless value.length > STRING_LIMIT

        state[0] = true
        truncate_string(value)
      else
        value
      end
    end

    # First STRING_LIMIT characters (characters, never bytes) plus the suffix
    # carrying the original character count.
    def truncate_string(value)
      value[0, STRING_LIMIT] + Kernel.format(SUFFIX, value.length)
    end

    def fallback_text(original, budget)
      preview_len = budget >= FALLBACK_FULL_PREVIEW_BUDGET ? FALLBACK_PREVIEW : budget - FALLBACK_RESERVE
      # The fallback object itself must honour the budget: when JSON escaping
      # expands the preview, halve its length and rebuild until it fits.
      loop do
        preview_len = [preview_len, 0].max
        fallback = {
          'error' => RESULT_TOO_LARGE,
          'chars' => original.length,
          'preview' => original[0, preview_len] + ELLIPSIS
        }
        text = JSON.generate(fallback)
        return text if text.length <= budget || preview_len.zero?

        preview_len /= 2
      end
    end
  end
end

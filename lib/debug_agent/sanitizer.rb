require 'digest'
require 'json'

module DebugAgent
  # Unified egress and source secret sanitizer (M3 contract).
  # Always enabled: there is intentionally no configuration option, tool
  # parameter, or environment variable to disable or bypass redaction.
  module Sanitizer
    REDACTED = '[REDACTED]'.freeze
    MAX_DEPTH = 16

    # Metadata words that describe a secret/credential rather than holding the
    # secret value itself (e.g. password_policy, token_count, has_secret).
    METADATA_WORDS = %w[
      count size length enabled present type name ttl expiry
      max min limit timeout age status policy algorithm
      configured required rotation
    ].freeze

    METADATA_PREFIXES = %w[has is].freeze

    # Token-level sensitive roots (single word, matched as exact token or simple plural).
    SINGLE_WORD_ROOTS = %w[
      password passwords
      passwd
      pwd
      secret secrets
      token tokens
      credential credentials
      authorization
      cookie cookies
      jwt jwts
      bearer
      dsn dsns
    ].freeze

    # Unambiguous roots matched against the separator-stripped lowercased key
    # (covers camelCase, hyphens, underscores, spaces, and concatenated forms
    # like apikey, clientsecret, connectionstring, sharedaccesskey, dbpassword).
    COMPACT_ROOTS = %w[
      password
      passwd
      secret
      token
      credential
      authorization
      cookie
      setcookie
      apikey
      accesskey
      privatekey
      signingkey
      encryptionkey
      sessionid
      connectionstring
      clientsecret
      accountkey
      sharedaccesskey
    ].freeze

    HASHED_SESSION_ID_RE = /\Asha256:[0-9a-f]{8}\z/.freeze

    # Value-based patterns (applied to every string regardless of key name).
    PEM_PRIVATE_KEY_RE = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----/m.freeze
    PEM_PRIVATE_KEY_OPEN_RE = /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*/m.freeze
    # A JWT-like token (rule R7, revised 2026-12-14): starts with eyJ, goes on
    # with at least 4 base64url characters and is followed by two or more
    # dot-separated segments. Every further dot-separated segment belongs to the
    # token, so a five-segment encrypted (JWE) token is masked whole, never its
    # first three segments. A segment after the first may be empty (an encrypted
    # token whose key is not carried in it has an empty second segment). The token
    # is not immediately next to a letter, digit or underscore on either side (a
    # hyphen or a dot does not stop the redaction); the second segment need not
    # start with eyJ. Shared vectors: docs/design/probes/m8/jwt-vectors.json,
    # copy in spec/vectors.
    JWT_RE = /(?<![A-Za-z0-9_])eyJ[A-Za-z0-9_-]{4,}(?:\.[A-Za-z0-9_-]*){2,}(?![A-Za-z0-9_])/.freeze

    SECRET_PREFIX_PATTERNS = [
      /(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{6,}/,
      /(?<![A-Za-z0-9_-])ghp_[A-Za-z0-9]{6,}/,
      /(?<![A-Za-z0-9_-])github_pat_[A-Za-z0-9_]{6,}/,
      /(?<![A-Za-z0-9])AKIA[0-9A-Z]{12,}(?![A-Za-z0-9])/,
      /(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{10,}/,
      /(?<![A-Za-z0-9_-])xox[a-zA-Z]-[A-Za-z0-9-]{6,}/,
      /(?<![A-Za-z0-9_-])glpat-[A-Za-z0-9_-]{6,}/,
      /(?<![A-Za-z0-9_-])hvs\.[A-Za-z0-9_.-]{6,}/
    ].freeze

    URL_USERINFO_RE = %r{([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s@:]+):([^/\s@]+)@}.freeze
    CONN_STRING_SECRET_RE = /((?:\A|[;\s,])(?:Password|Pwd|AccountKey|SharedAccessKey)\s*=\s*)(?:"[^"]*"|'[^']*'|[^;\s]+)/i.freeze
    QUERY_PARAM_RE = /([?&])([^=&#\s"']+)=([^&#\s"']*)/.freeze
    SENSITIVE_HEADER_LINE_RE = /(\b(?:Authorization|Cookie|Set-Cookie|X-API-Key)\s*:\s*)([^\r\n]+)/i.freeze
    BEARER_BASIC_RE = /\b(Bearer|Basic)([ \t]+)([A-Za-z0-9\-._~+\/]{4,}=*)/i.freeze

    BEARER_BASIC_NON_SECRET_WORDS = %w[
      auth authentication authorization header headers token tokens
      scheme schemes prefix mode format string value values required
      missing invalid failed error
    ].freeze

    module_function

    def tokenize_key(key)
      s = key.to_s
      s = s.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
           .gsub(/([a-z\d])([A-Z])/, '\1_\2')
           .downcase
      s.split(/[^a-z0-9]+/).reject(&:empty?)
    end

    def metadata_tokens?(tokens)
      return true if tokens.empty?
      return true if METADATA_PREFIXES.include?(tokens.first)

      tokens.any? { |t| METADATA_WORDS.include?(t) }
    end

    def sensitive_key?(key)
      tokens = tokenize_key(key)
      return false if metadata_tokens?(tokens)
      return true if tokens.any? { |t| SINGLE_WORD_ROOTS.include?(t) }

      compacted = tokens.join
      COMPACT_ROOTS.any? { |root| compacted.include?(root) }
    end

    def session_id_key?(key)
      tokens = tokenize_key(key)
      return false if metadata_tokens?(tokens)

      tokens.join.include?('sessionid')
    end

    # Replace a raw session identifier with its 8-hex-character SHA-256 prefix.
    def hash_session_id(raw_id)
      return nil if raw_id.nil?

      str = raw_id.to_s
      return nil if str.empty?
      return str if str.match?(HASHED_SESSION_ID_RE)

      "sha256:#{Digest::SHA256.hexdigest(str)[0, 8]}"
    end

    # Recursively sanitize any Ruby value (Hash, Array, String, Symbol, scalars)
    # without mutating the caller's original structure. When a subtree contains
    # no secrets, the original value and object reference are returned unchanged.
    def sanitize(value, depth = 0)
      return REDACTED if depth > MAX_DEPTH

      case value
      when Hash
        out = nil
        idx = 0
        value.each do |k, v|
          new_v = sanitize_entry(k, v, depth + 1)
          if out
            out[k] = new_v
          elsif !new_v.equal?(v)
            out = {}
            i = 0
            value.each do |prev_k, prev_v|
              break if i == idx

              out[prev_k] = prev_v
              i += 1
            end
            out[k] = new_v
          end
          idx += 1
        end
        out || value
      when Array
        out = nil
        value.each_with_index do |item, idx|
          new_item = sanitize(item, depth + 1)
          if out
            out << new_item
          elsif !new_item.equal?(item)
            out = value[0, idx]
            out << new_item
          end
        end
        out || value
      when String
        sanitize_string(value, depth + 1)
      when Symbol
        sanitized = sanitize_string(value.to_s, depth + 1)
        sanitized == value.to_s ? value : sanitized
      else
        value
      end
    end

    def sanitize_entry(key, value, depth)
      if sensitive_key?(key)
        return value if value.nil? || value == true || value == false
        return value if session_id_key?(key) && value.is_a?(String) && value.match?(HASHED_SESSION_ID_RE)

        return REDACTED if value.is_a?(String) || value.is_a?(Symbol) || value.is_a?(Numeric) ||
                           value.is_a?(Hash) || value.is_a?(Array)
      end

      sanitize(value, depth)
    end

    # Sanitize a string: if it is valid JSON representing an object or array,
    # parse, recursively sanitize, and re-serialize only when a change occurred;
    # otherwise apply value-based secret pattern redaction directly on the string.
    def sanitize_string(str, depth = 0)
      return str unless str.is_a?(String)
      return str if str.empty? || str == REDACTED

      if depth < MAX_DEPTH
        stripped = str.strip
        if (stripped.start_with?('{') && stripped.end_with?('}')) ||
           (stripped.start_with?('[') && stripped.end_with?(']'))
          begin
            parsed = JSON.parse(stripped)
            if parsed.is_a?(Hash) || parsed.is_a?(Array)
              sanitized = sanitize(parsed, depth + 1)
              return sanitized.equal?(parsed) ? str : JSON.generate(sanitized)
            end
          rescue JSON::ParserError
            # Fall through to pattern matching on the raw string.
          end
        end
      end

      s = str.dup
      s.gsub!(PEM_PRIVATE_KEY_RE, REDACTED)
      s.gsub!(PEM_PRIVATE_KEY_OPEN_RE, REDACTED)
      s.gsub!(JWT_RE, REDACTED)

      SECRET_PREFIX_PATTERNS.each do |pattern|
        s.gsub!(pattern, REDACTED)
      end

      s.gsub!(URL_USERINFO_RE, "\\1#{REDACTED}@")
      s.gsub!(CONN_STRING_SECRET_RE, "\\1#{REDACTED}")

      s.gsub!(QUERY_PARAM_RE) do
        prefix = Regexp.last_match(1)
        param = Regexp.last_match(2)
        val = Regexp.last_match(3)
        if !val.empty? && val != REDACTED && sensitive_key?(param)
          "#{prefix}#{param}=#{REDACTED}"
        else
          Regexp.last_match(0)
        end
      end

      s.gsub!(SENSITIVE_HEADER_LINE_RE) do
        header = Regexp.last_match(1)
        val = Regexp.last_match(2).strip
        val == REDACTED ? Regexp.last_match(0) : "#{header}#{REDACTED}"
      end

      s.gsub!(BEARER_BASIC_RE) do
        scheme = Regexp.last_match(1)
        space = Regexp.last_match(2)
        candidate = Regexp.last_match(3)
        if BEARER_BASIC_NON_SECRET_WORDS.include?(candidate.downcase)
          Regexp.last_match(0)
        else
          "#{scheme}#{space}#{REDACTED}"
        end
      end

      s == str ? str : s
    end

    # Sanitize cache keys that may embed tokens, URLs, or session/secret prefixes.
    def sanitize_cache_key(key)
      str = sanitize_string(key.to_s)
      str.gsub(/\A([A-Za-z0-9._-]+?)([:\/=])(.+)\z/) do
        prefix = Regexp.last_match(1)
        sep = Regexp.last_match(2)
        val = Regexp.last_match(3)
        tokens = tokenize_key(prefix)
        if !val.empty? && val != REDACTED &&
           (sensitive_key?(prefix) || (!metadata_tokens?(tokens) && tokens.include?('session')))
          "#{prefix}#{sep}#{REDACTED}"
        else
          Regexp.last_match(0)
        end
      end
    end

    # Scrub SQL string literals and any secret value patterns in slow SQL text.
    def sanitize_sql(sql)
      return sql unless sql.is_a?(String)

      scrubbed = sql.gsub(/'(?:''|[^'])*'/, "'#{REDACTED}'")
      sanitize_string(scrubbed)
    end

    # Sanitize Object#inspect strings (e.g. non-Hash auth config objects).
    def sanitize_inspect(str)
      s = str.to_s.gsub(/(@?[A-Za-z0-9_]+)(\s*=\s*)("[^"]*"|'[^']*'|[^,>\s]+)/) do
        attr = Regexp.last_match(1)
        eq = Regexp.last_match(2)
        if sensitive_key?(attr.delete_prefix('@'))
          "#{attr}#{eq}#{REDACTED}"
        else
          Regexp.last_match(0)
        end
      end
      sanitize_string(s)
    end
  end
end

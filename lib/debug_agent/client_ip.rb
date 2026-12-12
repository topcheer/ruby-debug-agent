require 'ipaddr'

module DebugAgent
  # Trusted-proxy-aware client IP resolution (M4 shared contract).
  #
  # Rules:
  #   1. Default trusted direct peers: loopback + private/link-local networks
  #      (127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16,
  #       ::1/128, fc00::/7, fe80::/10) plus entries from DEBUG_AGENT_TRUSTED_PROXIES.
  #   2. Untrusted direct peer -> ignore all forwarding headers; return peer IP.
  #   3. Trusted direct peer -> inspect only X-Forwarded-For (ignore X-Real-IP,
  #      CF-Connecting-IP, etc.), walk comma-separated hops right-to-left, skip
  #      trusted proxy addresses, and return the first untrusted address. Stop
  #      at the first invalid entry and return the last valid address seen.
  #   4. Strip IPv6 brackets, ports, and zone IDs (e.g. [::1]:1234 -> ::1,
  #      [fe80::1%eth0]:1234 -> fe80::1).
  module ClientIP
    DEFAULT_TRUSTED_NETWORKS = [
      IPAddr.new('127.0.0.0/8'),
      IPAddr.new('10.0.0.0/8'),
      IPAddr.new('172.16.0.0/12'),
      IPAddr.new('192.168.0.0/16'),
      IPAddr.new('::1/128'),
      IPAddr.new('fc00::/7'),
      IPAddr.new('fe80::/10')
    ].freeze

    EMPTY_NETWORKS = [].freeze

    module_function

    # Parse a comma-separated string or Array of IPs / CIDRs into IPAddr objects.
    # Blank and malformed entries are skipped without raising.
    def parse_trusted_proxies(raw)
      entries =
        case raw
        when nil then []
        when String then raw.split(',')
        when Array then raw.flat_map { |item| item.is_a?(IPAddr) ? [item] : item.to_s.split(',') }
        else []
        end

      parsed = []
      entries.each do |entry|
        if entry.is_a?(IPAddr)
          parsed << normalize_ipaddr(entry)
          next
        end

        token = entry.to_s.strip
        next if token.empty?

        begin
          if token.include?('/')
            ip_part, prefix_part = token.split('/', 2)
            host = strip_host(ip_part)
            next if host.empty? || prefix_part.to_s.empty?

            parsed << IPAddr.new("#{host}/#{prefix_part.strip}")
          else
            host = strip_host(token)
            next if host.empty?

            parsed << normalize_ipaddr(IPAddr.new(host))
          end
        rescue IPAddr::InvalidAddressError, IPAddr::InvalidPrefixError
          next
        end
      end

      parsed.freeze
    end

    # Resolve the effective client IP from the direct peer address and request
    # headers (supports both plain HTTP header hashes and Rack env hashes).
    def resolve(remote_addr, headers = nil, trusted_proxies: nil)
      extra_networks =
        if trusted_proxies.nil?
          EMPTY_NETWORKS
        elsif trusted_proxies.is_a?(Array) && trusted_proxies.all? { |n| n.is_a?(IPAddr) }
          trusted_proxies
        elsif trusted_proxies.respond_to?(:parsed_trusted_proxies)
          trusted_proxies.parsed_trusted_proxies
        else
          parse_trusted_proxies(trusted_proxies)
        end

      peer_ip = parse_ip(remote_addr)
      return strip_host(remote_addr) if peer_ip.nil?
      return peer_ip.to_s unless trusted_ip?(peer_ip, extra_networks)

      raw_xff = extract_xff(headers)
      return peer_ip.to_s if raw_xff.nil? || raw_xff.empty?

      last_valid = peer_ip.to_s
      raw_xff.split(',').reverse_each do |raw_hop|
        hop_ip = parse_ip(raw_hop)
        break if hop_ip.nil?

        last_valid = hop_ip.to_s
        return last_valid unless trusted_ip?(hop_ip, extra_networks)
      end

      last_valid
    end

    # Parse a single IP address (no CIDR suffix). Handles IPv4/IPv6, optional
    # brackets, port, and IPv6 zone ID. Returns an IPAddr or nil if invalid.
    def parse_ip(raw)
      host = strip_host(raw)
      return nil if host.empty? || host.include?('/')

      normalize_ipaddr(IPAddr.new(host))
    rescue IPAddr::InvalidAddressError
      nil
    end

    # Strip surrounding whitespace, IPv6 brackets, trailing :port, and %zone_id.
    def strip_host(raw)
      s = raw.to_s.strip
      return '' if s.empty?

      if s.start_with?('[')
        closing = s.index(']')
        return '' unless closing

        rest = s[(closing + 1)..]
        return '' unless rest.empty? || rest.match?(/\A:\d+\z/)

        s = s[1...closing]
      elsif s.count(':') == 1
        host, port = s.split(':', 2)
        return '' unless port.match?(/\A\d+\z/)

        s = host
      end

      if (pct = s.index('%'))
        s = s[0...pct]
      end

      s.strip
    end

    def trusted_ip?(ip, extra_networks = EMPTY_NETWORKS)
      DEFAULT_TRUSTED_NETWORKS.any? { |net| net.family == ip.family && net.include?(ip) } ||
        extra_networks.any? { |net| net.family == ip.family && net.include?(ip) }
    end

    def normalize_ipaddr(ip)
      ip.ipv4_mapped? ? ip.native : ip
    end

    # Extract only X-Forwarded-For from a Rack env or plain HTTP headers hash.
    # Non-XFF headers (X-Real-IP, CF-Connecting-IP, etc.) are ignored.
    def extract_xff(headers)
      return nil unless headers.respond_to?(:each)

      values = []
      headers.each do |k, v|
        key_str = k.to_s
        next unless key_str.casecmp?('x-forwarded-for') || key_str == 'HTTP_X_FORWARDED_FOR'

        if v.is_a?(Array)
          v.each { |item| values << item.to_s unless item.to_s.strip.empty? }
        else
          s = v.to_s
          values << s unless s.strip.empty?
        end
      end

      values.empty? ? nil : values.join(',')
    end
  end

  # Resolve the effective client IP address from a direct peer address and
  # request headers (Rack env or HTTP header hash), honouring X-Forwarded-For
  # right-to-left only when the direct peer is a trusted proxy (loopback,
  # private/link-local networks, or DEBUG_AGENT_TRUSTED_PROXIES).
  #
  # @param remote_addr [String, nil] Direct peer address (e.g. env['REMOTE_ADDR'])
  # @param headers [Hash, nil] Rack env or HTTP headers hash
  # @param trusted_proxies [Array<IPAddr>, Array<String>, String, Config, nil]
  #   Additional trusted proxy IPs/CIDRs beyond loopback and private networks
  # @return [String] Normalized client IP address, or '' when unknown
  def self.client_ip(remote_addr, headers = nil, trusted_proxies: nil)
    ClientIP.resolve(remote_addr, headers, trusted_proxies: trusted_proxies)
  end
end

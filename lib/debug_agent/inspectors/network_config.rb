require 'net/http'
require 'resolv'
require 'timeout'

begin
  require 'openssl'
rescue LoadError
  # A Ruby built without OpenSSL: the TLS defaults are reported as unknown.
end

module DebugAgent
  # /etc/resolv.conf does not exist on Windows; the resolver configuration is
  # not reported there.
  RESOLV_CONF_PATH = RUBY_PLATFORM.match?(/mswin|mingw/) ? nil : '/etc/resolv.conf'
  # Upper bound for the DNS lookup of get_dns_info (seconds).
  DNS_LOOKUP_TIMEOUT = 5

  class << self
    private

    # ---- get_http_client_config ------------------------------------------

    def os_platform
      case RUBY_PLATFORM
      when /darwin/ then 'darwin'
      when /linux/ then 'linux'
      when /mswin|mingw/i then 'windows'
      else RUBY_PLATFORM
      end
    end

    def milliseconds(seconds)
      seconds.nil? ? nil : (seconds * 1000).round
    end

    # Proxy settings a default Net::HTTP instance applies (p_addr = :ENV),
    # mirroring URI::Generic#find_proxy: http_proxy / HTTP_PROXY (ignored in
    # CGI mode, where only CGI_HTTP_PROXY is trusted because HTTP_PROXY may
    # come from a Proxy: header), https_proxy / HTTPS_PROXY and no_proxy /
    # NO_PROXY. Only the environment is read - no lookup, no connection.
    def default_proxy_config(http, notes)
      from_env = http.proxy_from_env?
      cgi = ENV.key?('REQUEST_METHOD')

      http_proxy = if cgi
                     ENV['CGI_HTTP_PROXY']
                   else
                     ENV['http_proxy'].to_s.empty? ? ENV['HTTP_PROXY'] : ENV['http_proxy']
                   end
      https_proxy = ENV['https_proxy'].to_s.empty? ? ENV['HTTPS_PROXY'] : ENV['https_proxy']
      no_proxy = ENV['no_proxy'].to_s.empty? ? ENV['NO_PROXY'] : ENV['no_proxy']
      http_proxy = nil if http_proxy.to_s.empty?
      https_proxy = nil if https_proxy.to_s.empty?
      no_proxy = nil if no_proxy.to_s.empty?
      http_proxy = Sanitizer.sanitize_string(http_proxy) if http_proxy
      https_proxy = Sanitizer.sanitize_string(https_proxy) if https_proxy

      mode =
        if from_env
          http_proxy || https_proxy ? 'env' : 'none'
        else
          http.proxy_address ? 'fixed' : 'none'
        end

      notes << 'Net::HTTP takes its proxy from the environment (http_proxy, https_proxy, no_proxy); none is set, so no proxy is used' if from_env && mode == 'none'
      notes << 'CGI mode detected (REQUEST_METHOD is set): Ruby ignores http_proxy/HTTP_PROXY there and only trusts CGI_HTTP_PROXY' if cgi
      notes << "Net::HTTP matches the target host against no_proxy ('#{no_proxy}') before using a proxy" if mode == 'env' && no_proxy

      { mode: mode, http: http_proxy, https: https_proxy, no_proxy: no_proxy }
    end

    def default_tls_config(notes)
      unless defined?(::OpenSSL::SSL)
        notes << 'OpenSSL is not available in this Ruby: the TLS defaults of Net::HTTP are not introspectable'
        return { min_version: nil, insecure_skip_verify: nil }
      end

      params = ::OpenSSL::SSL::SSLContext::DEFAULT_PARAMS
      min_version = params[:min_version]
      verify_mode = params[:verify_mode]
      insecure = verify_mode.nil? ? nil : verify_mode == ::OpenSSL::SSL::VERIFY_NONE

      notes << 'OpenSSL::SSL::SSLContext::DEFAULT_PARAMS sets no min_version: Net::HTTP leaves the TLS protocol floor to the OpenSSL library default' if min_version.nil?
      if verify_mode == ::OpenSSL::SSL::VERIFY_PEER
        notes << "TLS certificate verification is on by default (verify_mode VERIFY_PEER#{params[:verify_hostname] ? ', verify_hostname true' : ''})"
      end

      { min_version: min_version.nil? ? nil : min_version.to_s.tr('_', '.'), insecure_skip_verify: insecure }
    end

    # Effective defaults of the stdlib HTTP client, read from an unconnected
    # Net::HTTP instance. Never opens a connection.
    def default_http_client_config
      notes = []
      warnings = []

      http = ::Net::HTTP.new('localhost', 80) # never started: no connection is made
      connect_timeout_ms = milliseconds(http.open_timeout)
      read_timeout_ms = milliseconds(http.read_timeout)
      write_timeout_ms = milliseconds(http.write_timeout)
      keep_alive_timeout_ms = milliseconds(http.respond_to?(:keep_alive_timeout) ? http.keep_alive_timeout : nil)
      ssl_timeout_ms = milliseconds(http.ssl_timeout)
      max_retries = http.respond_to?(:max_retries) ? http.max_retries : nil

      notes << "Ruby #{RUBY_VERSION}: Net::HTTP defaults read from an unconnected Net::HTTP.new('localhost', 80). " \
                'Net::HTTP has no connection pool - each instance owns a single connection, so max_idle_connections and ' \
                'max_idle_connections_per_host do not apply'
      notes << 'Net::HTTP has no per-host connection limit: the pool is unbounded (bounded only by the number of Net::HTTP instances the application creates)'
      notes << "Net::HTTP has no separate response-header timeout: read_timeout (#{read_timeout_ms} ms) also bounds the wait for the status line and headers"
      notes << "Net::HTTP has no separate TLS handshake timeout: ssl_timeout is #{ssl_timeout_ms.nil? ? 'unset' : "#{ssl_timeout_ms} ms"}"
      notes << 'read_timeout and write_timeout are per I/O operation: a response that keeps trickling bytes is never cut off (no overall request timeout)'
      notes << "Net::HTTP retries idempotent requests on a stale kept-alive connection up to max_retries=#{max_retries.nil? ? 'unspecified' : max_retries} times"
      notes << 'Net::HTTP does not follow redirects: 3xx responses are returned to the caller'

      warnings << 'No overall request timeout: a hung downstream blocks the caller until the OS gives up'
      warnings << 'No connect timeout' if connect_timeout_ms.nil?
      if read_timeout_ms.nil?
        warnings << 'No response timeout: a server that accepts the connection and never answers hangs the call'
      end

      tls = default_tls_config(notes)
      warnings << 'TLS certificate verification is disabled on the default client' if tls[:insecure_skip_verify] == true

      {
        platform: os_platform,
        client: 'Net::HTTP.new("localhost", 80) defaults (unconnected) + OpenSSL::SSL::SSLContext::DEFAULT_PARAMS',
        connect_timeout_ms: connect_timeout_ms,
        tls_handshake_timeout_ms: nil,
        response_header_timeout_ms: read_timeout_ms,
        read_timeout_ms: read_timeout_ms,
        write_timeout_ms: write_timeout_ms,
        overall_request_timeout_ms: nil,
        keep_alive: true,
        keep_alive_timeout_ms: keep_alive_timeout_ms,
        max_idle_connections: nil,
        max_idle_connections_per_host: nil,
        max_connections_per_host: nil,
        proxy: default_proxy_config(http, notes),
        follows_redirects: false,
        max_redirects: nil,
        tls: tls,
        notes: notes,
        warnings: warnings
      }
    end

    # ---- get_dns_info ------------------------------------------------------

    # nameserver / search / domain / options lines of a resolv.conf file.
    # Comments start with '#' or ';'. Returns nil when the file is missing.
    def parse_resolv_conf(path)
      return nil if path.nil? || !File.readable?(path)

      config = { nameservers: [], search_domains: [], options: {}, path: path }
      File.read(path).each_line do |line|
        line = line.sub(/[#;].*\z/, '').strip
        next if line.empty?

        fields = line.split
        next if fields.length < 2

        case fields[0]
        when 'nameserver'
          config[:nameservers] << fields[1]
        when 'search'
          config[:search_domains].concat(fields[1..])
        when 'domain'
          config[:search_domains] << fields[1]
        when 'options'
          fields[1..].each do |option|
            key, value = option.split(':', 2)
            config[:options][key.to_sym] = value.nil? ? true : (Integer(value, exception: false) || value)
          end
        end
      end
      config
    rescue SystemCallError
      nil
    end

    # The resolver configuration Ruby's Resolv loads itself (nil when unavailable).
    def resolv_runtime_config
      return nil unless defined?(::Resolv::DNS::Config) && ::Resolv::DNS::Config.respond_to?(:default_config_hash)

      ::Resolv::DNS::Config.default_config_hash
    rescue StandardError
      nil
    end

    def humanize_milliseconds(ms)
      ms >= 1000 ? format('%.2f s', ms / 1000.0) : format('%.2f ms', ms)
    end

    # One DNS lookup (no connection) plus the resolver configuration.
    def dns_info(hostname, resolv_conf_path: RESOLV_CONF_PATH)
      notes = []
      warnings = []
      result = {
        hostname: hostname,
        resolved_ips: nil,
        resolution_time_ms: 0.0,
        resolution_time: '0 ms',
        nameservers: nil,
        search_domains: nil,
        resolver_options: nil,
        resolver_config_path: nil,
        error: nil,
        notes: notes,
        warnings: warnings
      }

      file_config = parse_resolv_conf(resolv_conf_path)
      if file_config
        result[:nameservers] = file_config[:nameservers]
        result[:search_domains] = file_config[:search_domains]
        result[:resolver_options] = file_config[:options]
        result[:resolver_config_path] = file_config[:path]
      elsif os_platform == 'windows'
        notes << 'resolv.conf does not exist on Windows; the system resolver configuration is not reported'
      elsif resolv_conf_path
        notes << "#{resolv_conf_path} is not readable; resolver configuration comes from the runtime only"
      end
      notes << 'macOS generates /etc/resolv.conf but most processes do not consult it (scutil --dns shows the effective configuration)' if file_config && os_platform == 'darwin'

      runtime = resolv_runtime_config
      if runtime.nil?
        notes << 'Resolv::DNS::Config.default_config_hash is not available: only the parsed resolv.conf is reported'
      else
        runtime_nameservers = Array(runtime[:nameserver])
        runtime_search = Array(runtime[:search])
        notes << "Resolv::DNS::Config.default_config_hash: nameserver=#{runtime_nameservers.inspect}, " \
                  "search=#{runtime_search.inspect}, ndots=#{runtime[:ndots].inspect}"
        result[:nameservers] = runtime_nameservers if result[:nameservers].nil? || result[:nameservers].empty?
        result[:nameservers] = nil if result[:nameservers] && result[:nameservers].empty?
        result[:search_domains] = runtime_search if runtime_search.any? && (result[:search_domains].nil? || result[:search_domains].empty?)
        unless runtime[:ndots].nil?
          result[:resolver_options] = (result[:resolver_options] || {}).dup
          result[:resolver_options][:ndots] = runtime[:ndots] unless result[:resolver_options].key?(:ndots)
        end
      end

      ndots = result[:resolver_options] && result[:resolver_options][:ndots]
      if ndots.is_a?(Numeric) && ndots >= 3 && result[:search_domains].to_a.length >= 2
        warnings << "ndots=#{ndots} with #{result[:search_domains].length} search domains: every external name may cost " \
                    'several lookups (typical in Kubernetes); consider FQDNs or a smaller ndots'
      end

      notes << 'Resolv.getaddresses consults /etc/hosts (Resolv::Hosts) before DNS, so names listed there resolve without a DNS query'
      notes << "The lookup is bounded to #{DNS_LOOKUP_TIMEOUT}s on the I/O worker pool; no connection is made to the resolved addresses"

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      error = nil
      ips = nil
      begin
        ips = ToolTimeout.run_io(DNS_LOOKUP_TIMEOUT, label: 'DNS resolution') { ::Resolv.getaddresses(hostname) }
        error = "No addresses found for #{hostname}" if ips.empty?
      rescue ToolTimeout::ToolTimeoutError
        error = "DNS resolution timed out after #{DNS_LOOKUP_TIMEOUT} seconds"
      rescue StandardError => e
        error = e.message
      end
      elapsed_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0

      result[:resolved_ips] = ips
      result[:error] = error
      result[:resolution_time_ms] = elapsed_ms.round(3)
      result[:resolution_time] = humanize_milliseconds(elapsed_ms)
      if elapsed_ms > 500
        warnings << "DNS resolution took #{elapsed_ms.round} ms - slow name resolution adds latency to every new connection"
      end

      result
    end
  end

  register_tool('get_http_client_config',
                "Effective defaults of the runtime's default outbound HTTP client (Net::HTTP: open/read/write timeouts, " \
                'keep-alive, proxy, redirects, TLS) with warnings for missing timeouts; no network I/O') do
    default_http_client_config
  rescue => e
    { error: e.message }
  end

  register_tool('get_dns_info',
                'DNS resolver configuration (nameservers, search domains, ndots) and a timed lookup of a hostname; ' \
                'performs a DNS lookup only, no connection',
                hostname: { type: 'string', description: 'Hostname to resolve (default: localhost)', required: false }) do |hostname: nil|
    name = hostname.to_s.strip
    name = 'localhost' if name.empty?
    dns_info(name)
  rescue => e
    { error: e.message }
  end
end

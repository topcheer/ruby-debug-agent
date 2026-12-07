# Contract parts B1 (get_http_client_config) and B2 (get_dns_info).
require 'spec_helper'
require 'tmpdir'

RSpec.describe 'network configuration tools' do
  HTTP_CONFIG_KEYS = %w[
    platform client connect_timeout_ms tls_handshake_timeout_ms response_header_timeout_ms
    read_timeout_ms write_timeout_ms overall_request_timeout_ms keep_alive keep_alive_timeout_ms
    max_idle_connections max_idle_connections_per_host max_connections_per_host
    proxy follows_redirects max_redirects tls notes warnings
  ].freeze

  DNS_INFO_KEYS = %w[
    hostname resolved_ips resolution_time_ms resolution_time nameservers search_domains
    resolver_options resolver_config_path error notes warnings
  ].freeze

  # Proxy URLs below are opaque fixture values for the environment; nothing
  # ever connects to them (the tool only reads ENV).
  PROXY_ENV = %w[http_proxy HTTP_PROXY https_proxy HTTPS_PROXY no_proxy NO_PROXY REQUEST_METHOD CGI_HTTP_PROXY].freeze

  def execute(name, args = {})
    JSON.parse(JSON.generate(DebugAgent.registry.execute(name, args)))
  end

  def with_clean_proxy_env
    saved = PROXY_ENV.each_with_object({}) { |key, h| h[key] = ENV[key] }
    PROXY_ENV.each { |key| ENV.delete(key) }
    yield
  ensure
    PROXY_ENV.each { |key| saved[key].nil? ? ENV.delete(key) : ENV[key] = saved[key] }
  end

  describe 'get_http_client_config' do
    it 'is offered with no parameters and returns the contract keys' do
      schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_http_client_config' }
      expect(schema['function']['parameters']['required']).to eq([])
      result = execute('get_http_client_config')
      expect(result.keys).to match_array(HTTP_CONFIG_KEYS)
      expect(result).not_to have_key('error')
    end

    it 'reads the Net::HTTP defaults from an unconnected instance and never connects' do
      allow_any_instance_of(Net::HTTP).to receive(:connect).and_raise('must not connect')
      http = Net::HTTP.new('localhost', 80)
      result = execute('get_http_client_config')

      expect(result['connect_timeout_ms']).to eq((http.open_timeout * 1000).round)
      expect(result['read_timeout_ms']).to eq((http.read_timeout * 1000).round)
      expect(result['write_timeout_ms']).to eq((http.write_timeout * 1000).round)
      expect(result['keep_alive_timeout_ms']).to eq((http.keep_alive_timeout * 1000).round)
      expect(result['response_header_timeout_ms']).to eq(result['read_timeout_ms'])
      expect(result['platform']).to match(/\A(darwin|linux|windows)\z/)
      expect(result['client']).to include('Net::HTTP')
      expect(result['keep_alive']).to eq(true)
      expect(result['follows_redirects']).to eq(false)
      expect(result['max_redirects']).to be_nil
      expect(result['tls_handshake_timeout_ms']).to be_nil
      expect(result['overall_request_timeout_ms']).to be_nil
      expect(result['max_idle_connections']).to be_nil
      expect(result['max_idle_connections_per_host']).to be_nil
      expect(result['max_connections_per_host']).to be_nil
    end

    it 'warns about the missing overall timeout and notes the unbounded pool' do
      result = execute('get_http_client_config')
      expect(result['warnings']).to include('No overall request timeout: a hung downstream blocks the caller until the OS gives up')
      expect(result['warnings']).not_to include(a_string_matching(/No response timeout/))
      expect(result['warnings']).not_to include(a_string_matching(/TLS certificate verification/))
      expect(result['notes'].join(' ')).to include('no per-host connection limit')
    end

    it 'reports the OpenSSL defaults for TLS' do
      tls = execute('get_http_client_config')['tls']
      expect(tls.keys).to match_array(%w[min_version insecure_skip_verify])
      expect(tls['insecure_skip_verify']).to eq(false)
      expect(tls['min_version']).to be_nil.or(be_a(String))
    end

    it 'reports proxy mode none when no proxy environment is set' do
      with_clean_proxy_env do
        expect(execute('get_http_client_config')['proxy']).to eq('mode' => 'none', 'http' => nil, 'https' => nil, 'no_proxy' => nil)
      end
    end

    it 'reports the proxy environment variables' do
      with_clean_proxy_env do
        ENV['http_proxy'] = 'http://proxy.internal:3128'
        ENV['HTTPS_PROXY'] = 'http://secure-proxy.internal:3129'
        ENV['no_proxy'] = 'localhost,.internal'
        proxy = execute('get_http_client_config')['proxy']
        expect(proxy).to eq('mode' => 'env', 'http' => 'http://proxy.internal:3128',
                            'https' => 'http://secure-proxy.internal:3129', 'no_proxy' => 'localhost,.internal')
      end
    end

    it 'does not read http_proxy in CGI mode (only CGI_HTTP_PROXY is trusted)' do
      with_clean_proxy_env do
        ENV['REQUEST_METHOD'] = 'GET'
        ENV['http_proxy'] = 'http://proxy.internal:3128'
        proxy = execute('get_http_client_config')['proxy']
        expect(proxy['mode']).to eq('none')
        expect(proxy['http']).to be_nil
        expect(DebugAgent.registry.execute('get_http_client_config', {})[:notes].join(' ')).to include('CGI mode')

        ENV['CGI_HTTP_PROXY'] = 'http://cgi-proxy.internal:3130'
        proxy = execute('get_http_client_config')['proxy']
        expect(proxy['mode']).to eq('env')
        expect(proxy['http']).to eq('http://cgi-proxy.internal:3130')
      end
    end
  end

  describe 'get_dns_info' do
    it 'is offered with an optional hostname and returns the contract keys' do
      schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_dns_info' }
      expect(schema['function']['parameters']['required']).to eq([])

      result = execute('get_dns_info')
      expect(result.keys).to match_array(DNS_INFO_KEYS)
      expect(result['hostname']).to eq('localhost')
      expect(result['resolved_ips']).to include('127.0.0.1')
      expect(result['error']).to be_nil
      expect(result['resolution_time_ms']).to be_a(Float)
      expect(result['resolution_time']).to be_a(String)
      expect(result['resolver_config_path']).to eq('/etc/resolv.conf') if File.readable?('/etc/resolv.conf')
      expect(result['nameservers']).to be_nil.or(all(be_a(String)))
      expect(result['search_domains']).to be_nil.or(all(be_a(String)))
      expect(result['resolver_options']).to be_nil.or(be_a(Hash))
    end

    it 'defaults an empty hostname to localhost and resolves through String keys' do
      expect(execute('get_dns_info', 'hostname' => '   ')['hostname']).to eq('localhost')
      expect(execute('get_dns_info', 'hostname' => 'localhost')['resolved_ips']).to include('127.0.0.1')
    end

    it 'turns an empty answer into an error instead of crashing' do
      allow(Resolv).to receive(:getaddresses).and_return([])
      result = execute('get_dns_info', 'hostname' => 'nothing.invalid')
      expect(result['error']).to eq('No addresses found for nothing.invalid')
      expect(result['resolved_ips']).to eq([])
    end

    it 'turns a resolver failure and a timeout into an error instead of crashing' do
      allow(Resolv).to receive(:getaddresses).and_raise(Resolv::ResolvError, 'resolver exploded')
      expect(execute('get_dns_info')['error']).to eq('resolver exploded')

      allow(Resolv).to receive(:getaddresses) do
        sleep(3) # cut short by Timeout.timeout below; well under the default 5 s
        []
      end
      stub_const('DebugAgent::DNS_LOOKUP_TIMEOUT', 0.2)
      result = execute('get_dns_info')
      expect(result['error']).to eq('DNS resolution timed out after 0.2 seconds')
      expect(result['resolved_ips']).to be_nil
    end

    it 'warns when the lookup is slow' do
      allow(Resolv).to receive(:getaddresses) do
        sleep(0.6)
        ['127.0.0.1']
      end
      result = execute('get_dns_info')
      expect(result['error']).to be_nil
      expect(result['warnings']).to include(a_string_matching(/\ADNS resolution took \d+ ms - slow name resolution/))
      expect(result['resolution_time_ms']).to be > 500
    end

    it 'parses resolv.conf (nameserver/search/domain/options) and warns about k8s ndots' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'resolv.conf')
        File.write(path, <<~CONF)
          # generated
          nameserver 10.96.0.10
          nameserver 10.96.0.11 ; inline comment
          search ns.svc.cluster.local svc.cluster.local
          options ndots:5 timeout:2 attempts:3 rotate
        CONF
        allow(Resolv).to receive(:getaddresses).and_return(['127.0.0.1'])
        result = JSON.parse(JSON.generate(DebugAgent.send(:dns_info, 'localhost', resolv_conf_path: path)))

        expect(result['resolver_config_path']).to eq(path)
        expect(result['nameservers']).to eq(['10.96.0.10', '10.96.0.11'])
        expect(result['search_domains']).to eq(['ns.svc.cluster.local', 'svc.cluster.local'])
        expect(result['resolver_options']).to include('ndots' => 5, 'timeout' => 2, 'attempts' => 3, 'rotate' => true)
        expect(result['warnings']).to include('ndots=5 with 2 search domains: every external name may cost several lookups (typical in Kubernetes); consider FQDNs or a smaller ndots')
        expect(result['notes'].join(' ')).to include('Resolv::DNS::Config.default_config_hash')
      end
    end

    it 'falls back to the runtime resolver configuration without a resolv.conf' do
      allow(Resolv).to receive(:getaddresses).and_return(['127.0.0.1'])
      result = JSON.parse(JSON.generate(DebugAgent.send(:dns_info, 'localhost', resolv_conf_path: '/nonexistent/resolv.conf')))
      expect(result['resolver_config_path']).to be_nil
      runtime = Resolv::DNS::Config.default_config_hash
      expect(result['nameservers']).to eq(Array(runtime[:nameserver])) unless Array(runtime[:nameserver]).empty?
      expect(result['notes'].join(' ')).to include('/nonexistent/resolv.conf is not readable')
    end
  end
end

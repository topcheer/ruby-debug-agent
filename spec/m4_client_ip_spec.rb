require 'spec_helper'

RSpec.describe 'M4 client IP resolution and trusted proxies' do
  describe 'DebugAgent::Config.from_env (DEBUG_AGENT_TRUSTED_PROXIES)' do
    it 'defaults trusted_proxies to an empty list and parses comma-separated IPs and CIDRs' do
      with_env({}) do
        cfg = DebugAgent::Config.from_env
        expect(cfg.trusted_proxies).to eq([])
      end

      with_env('DEBUG_AGENT_TRUSTED_PROXIES' => ' 203.0.113.10 , 198.51.100.0/24 , , 2001:db8::/32 ') do
        cfg = DebugAgent::Config.from_env
        expect(cfg.trusted_proxies).to eq(['203.0.113.10', '198.51.100.0/24', '2001:db8::/32'])
      end
    end
  end

  describe 'DebugAgent.client_ip' do
    it 'returns the direct peer address when no forwarding header is present' do
      expect(DebugAgent.client_ip('198.51.100.7:4444', {})).to eq('198.51.100.7')
      expect(DebugAgent.client_ip('198.51.100.7', {})).to eq('198.51.100.7')
      expect(DebugAgent.client_ip('[::1]:1234', {})).to eq('::1')
      expect(DebugAgent.client_ip('[fe80::1%eth0]:1234', {})).to eq('fe80::1')
      expect(DebugAgent.client_ip('fe80::1%en0', {})).to eq('fe80::1')
      expect(DebugAgent.client_ip('', {})).to eq('')
    end

    it 'ignores spoofed X-Forwarded-For when the direct peer is an untrusted public IP' do
      headers = { 'X-Forwarded-For' => '1.2.3.4, 5.6.7.8' }
      expect(DebugAgent.client_ip('198.51.100.7:4444', headers)).to eq('198.51.100.7')
      expect(DebugAgent.client_ip('203.0.113.10', { 'HTTP_X_FORWARDED_FOR' => '198.51.100.7' })).to eq('203.0.113.10')
    end

    it 'picks the rightmost untrusted hop when direct peer is loopback' do
      expect(DebugAgent.client_ip('127.0.0.1:54321', { 'X-Forwarded-For' => '1.2.3.4, 5.6.7.8' })).to eq('5.6.7.8')
      expect(DebugAgent.client_ip('[::1]:1234', { 'X-Forwarded-For' => '1.2.3.4, 5.6.7.8' })).to eq('5.6.7.8')
    end

    it 'walks right-to-left skipping trusted private proxies' do
      expect(DebugAgent.client_ip('10.0.0.2', { 'X-Forwarded-For' => '1.2.3.4, 10.0.0.1' })).to eq('1.2.3.4')
      expect(DebugAgent.client_ip('172.16.5.4', { 'X-Forwarded-For' => '1.2.3.4, 192.168.1.1' })).to eq('1.2.3.4')
      expect(DebugAgent.client_ip('[fc00::1]:8080', { 'X-Forwarded-For' => '2001:db8::9, [fe80::1%eth0]:443' })).to eq('2001:db8::9')
    end

    it 'stops on invalid X-Forwarded-For entries and keeps the last valid address' do
      expect(DebugAgent.client_ip('10.0.0.2', { 'X-Forwarded-For' => 'garbage, 10.0.0.1' })).to eq('10.0.0.1')
      expect(DebugAgent.client_ip('10.0.0.2', { 'X-Forwarded-For' => '1.2.3.4, not-an-ip' })).to eq('10.0.0.2')
    end

    it 'ignores non-X-Forwarded-For headers (X-Real-IP, CF-Connecting-IP) even from trusted peers' do
      headers = { 'X-Real-IP' => '9.9.9.9', 'CF-Connecting-IP' => '8.8.8.8', 'HTTP_X_REAL_IP' => '9.9.9.9' }
      expect(DebugAgent.client_ip('127.0.0.1', headers)).to eq('127.0.0.1')
    end

    it 'handles multi-value headers and comma-separated values identically' do
      expect(DebugAgent.client_ip('10.0.0.2', { 'X-Forwarded-For' => ['1.2.3.4', '10.0.0.1'] })).to eq('1.2.3.4')
      expect(DebugAgent.client_ip('10.0.0.2', { 'X-Forwarded-For' => ['9.9.9.9, 1.2.3.4', '10.0.0.1'] })).to eq('1.2.3.4')
    end

    it 'honours DEBUG_AGENT_TRUSTED_PROXIES for single IPs and CIDRs and ignores XFF when list is empty' do
      with_env('DEBUG_AGENT_TRUSTED_PROXIES' => '203.0.113.10') do
        cfg = DebugAgent::Config.from_env
        expect(
          DebugAgent.client_ip('203.0.113.10', { 'X-Forwarded-For' => '198.51.100.7' }, trusted_proxies: cfg.parsed_trusted_proxies)
        ).to eq('198.51.100.7')
      end

      with_env({}) do
        cfg = DebugAgent::Config.from_env
        expect(
          DebugAgent.client_ip('203.0.113.10', { 'X-Forwarded-For' => '198.51.100.7' }, trusted_proxies: cfg.parsed_trusted_proxies)
        ).to eq('203.0.113.10')
      end

      with_env('DEBUG_AGENT_TRUSTED_PROXIES' => '203.0.113.0/24') do
        cfg = DebugAgent::Config.from_env
        expect(
          DebugAgent.client_ip('203.0.113.42', { 'X-Forwarded-For' => '198.51.100.7, 203.0.113.1' }, trusted_proxies: cfg.parsed_trusted_proxies)
        ).to eq('198.51.100.7')
      end
    end
  end

  describe 'rate limiting through MiddlewareCore with trusted proxies' do
    def build_handler_with_fake_engine(kind, config)
      app = lambda { |_env| [200, { 'content-type' => 'text/plain' }, ['downstream']] }
      engine = HardeningSpecHelpers::FakeEngine.new
      limiter = DebugAgent::RateLimiter.new(config.rate_limit_per_minute)
      if kind == :class
        mw = DebugAgent::RackMiddleware.allocate
        mw.instance_variable_set(:@app, app)
        mw.instance_variable_set(:@config, config)
        mw.instance_variable_set(:@engine, engine)
        mw.instance_variable_set(:@limiter, limiter)
        mw
      else
        lambda { |env| DebugAgent::MiddlewareCore.call(env, app, engine, config, limiter) }
      end
    end

    HardeningSpecHelpers::MOUNT_KINDS.each do |kind|
      context "mounted via #{kind}" do
        it 'gives two distinct clients behind the same trusted proxy separate rate-limit budgets' do
          config = hardening_config(rate_limit_per_minute: 2, trusted_proxies: ['203.0.113.10'])
          handler = build_handler_with_fake_engine(kind, config)

          # Client A exhausts its budget of 2 through trusted proxy 203.0.113.10.
          statuses_a = 3.times.map do
            env = rack_env('POST', '/agent/api/chat', body: '{}', remote_addr: '203.0.113.10:5000',
                                                      headers: { 'X-Forwarded-For' => '198.51.100.1' })
            request(handler, env)[0]
          end
          expect(statuses_a).to eq([200, 200, 429])

          # Client B through the same trusted proxy still has its own budget of 2.
          statuses_b = 3.times.map do
            env = rack_env('POST', '/agent/api/chat', body: '{}', remote_addr: '203.0.113.10:5001',
                                                      headers: { 'X-Forwarded-For' => '198.51.100.2' })
            request(handler, env)[0]
          end
          expect(statuses_b).to eq([200, 200, 429])
        end

        it 'prevents a direct public client from bypassing rate limits by spoofing X-Forwarded-For' do
          config = hardening_config(rate_limit_per_minute: 2)
          handler = build_handler_with_fake_engine(kind, config)

          statuses = %w[1.1.1.1 2.2.2.2 3.3.3.3].map do |spoofed|
            env = rack_env('POST', '/agent/api/chat', body: '{}', remote_addr: '198.51.100.7:4444',
                                                      headers: { 'X-Forwarded-For' => spoofed })
            request(handler, env)[0]
          end
          expect(statuses).to eq([200, 200, 429])
        end

        it 'prevents a client behind a single trusted proxy from bypassing rate limits by spoofing left XFF hops' do
          config = hardening_config(rate_limit_per_minute: 2)
          handler = build_handler_with_fake_engine(kind, config)

          statuses = %w[1.1.1.1 2.2.2.2 3.3.3.3].map do |spoofed|
            env = rack_env('POST', '/agent/api/chat', body: '{}', remote_addr: '10.0.0.2:4444',
                                                      headers: { 'X-Forwarded-For' => "#{spoofed}, 198.51.100.7" })
            request(handler, env)[0]
          end
          expect(statuses).to eq([200, 200, 429])
        end
      end
    end
  end
end

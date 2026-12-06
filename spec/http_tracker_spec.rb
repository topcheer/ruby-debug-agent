require 'spec_helper'

RSpec::Matchers.define :be_in_descending_order do
  match { |actual| actual.each_cons(2).all? { |a, b| a >= b } }
end

# HTTP tracker: the begin/end in-flight tracking API behind get_active_requests,
# get_slow_requests over the ring buffer, and the existing buffer tools.
RSpec.describe 'HTTP tracker' do
  def active_table
    DebugAgent.instance_variable_get(:@active_requests)
  end

  def request_buffer
    DebugAgent.instance_variable_get(:@request_buffer)
  end

  def reset_tracker
    DebugAgent.instance_variable_get(:@active_lock).synchronize { active_table.clear }
    DebugAgent.instance_variable_get(:@buffer_lock).synchronize { request_buffer.clear }
  end

  # Executes through the registry with JSON string keys, exactly like the engine.
  def tool(name, args = {})
    JSON.parse(JSON.generate(DebugAgent::REGISTRY.execute(name, args)))
  end

  before { reset_tracker }
  after { reset_tracker }

  describe 'DebugAgent.begin_request / get_active_requests' do
    it 'tracks in-flight requests until the end callback runs' do
      end_a = DebugAgent.begin_request('GET', '/slow', '10.0.0.1')
      end_b = DebugAgent.begin_request('POST', '/fast', '10.0.0.2')
      sleep 0.02
      end_b.call(200)

      res = tool('get_active_requests')
      expect(res['total']).to eq(1)
      expect(res['requests'].size).to eq(1)
      entry = res['requests'][0]
      expect(entry).to include('method' => 'GET', 'path' => '/slow', 'client' => '10.0.0.1')
      expect(entry['age_ms']).to be >= 10
      expect(res['oldest_age_ms']).to be >= 10
      expect(entry['started_at']).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/)
      expect(res['tracking_hint']).to eq('in-flight tracking needs handlers wrapped with DebugAgent.begin_request')
      expect(res['warnings']).to eq([])

      # min_duration_ms filters the list but keeps the real total.
      filtered = tool('get_active_requests', 'min_duration_ms' => 3_600_000)
      expect(filtered['requests']).to eq([])
      expect(filtered['total']).to eq(1)
      expect(filtered['oldest_age_ms']).to be >= 10

      # Ending twice records once, with the real duration.
      before = request_buffer.size
      end_a.call(500)
      end_a.call(500)
      expect(request_buffer.size).to eq(before + 1)
      last = request_buffer.last
      expect(last).to include(method: 'GET', path: '/slow', status: 500, client: '10.0.0.1')
      expect(last[:duration_ms]).to be >= 10
      expect(last[:timestamp]).to be_a(String)

      empty = tool('get_active_requests')
      expect(empty['total']).to eq(0)
      expect(empty['oldest_age_ms']).to eq(0.0)
      expect(empty['requests']).to eq([])
      expect(empty['warnings']).to eq([])
    end

    it 'lists the oldest requests first and truncates to limit' do
      %w[/first /second /third].each do |path|
        DebugAgent.begin_request('GET', path)
        sleep 0.01
      end

      res = tool('get_active_requests')
      expect(res['total']).to eq(3)
      expect(res['requests'].map { |r| r['path'] }).to eq(%w[/first /second /third])
      expect(res['requests'].map { |r| r['age_ms'] }).to be_in_descending_order
      expect(res['oldest_age_ms']).to eq(res['requests'][0]['age_ms'])

      limited = tool('get_active_requests', 'limit' => 2)
      expect(limited['total']).to eq(3)
      expect(limited['requests'].map { |r| r['path'] }).to eq(%w[/first /second])
    end

    it 'keeps the age advancing between calls' do
      DebugAgent.begin_request('GET', '/ticking')
      first = tool('get_active_requests')['requests'][0]['age_ms']
      sleep 0.02
      second = tool('get_active_requests')['requests'][0]['age_ms']
      expect(second - first).to be >= 15
    end

    it 'warns about requests in flight for more than 30 s' do
      DebugAgent.begin_request('GET', '/hung', '10.0.0.9')
      active_table.values.first[:started] -= 45 # 45 s old, like a stuck handler

      res = tool('get_active_requests')
      expect(res['warnings']).to eq(['1 request(s) in flight for more than 30 s'])
      expect(res['oldest_age_ms']).to be_between(44_900, 45_900)
      expect(res['requests'][0]).to include('path' => '/hung', 'client' => '10.0.0.9')
    end

    it 'is thread-safe: concurrent begin/end pairs never leak or double-record' do
      before = request_buffer.size
      threads = Array.new(20) do |i|
        Thread.new do
          finish = DebugAgent.begin_request('GET', "/t/#{i}", "10.0.0.#{i}")
          sleep(0.001 * (i % 4))
          finish.call(200)
          finish.call(500) # second call is a no-op
        end
      end
      threads.each(&:join)

      expect(active_table).to be_empty
      expect(request_buffer.size).to eq(before + 20)
      expect(request_buffer.last(20).map { |r| r[:status] }).to all(eq(200))
      expect(tool('get_active_requests')['total']).to eq(0)
    end

    it 'is exposed on the tracker module the same way as record' do
      expect(DebugAgent::HttpRequestTracker).to respond_to(:begin_request)
      finish = DebugAgent::HttpRequestTracker.begin_request('GET', '/direct')
      expect(finish).to be_a(Proc)
      expect(tool('get_active_requests')['total']).to eq(1)
      finish.call(204)
      expect(request_buffer.last).to include(path: '/direct', status: 204)
    end
  end

  describe 'get_slow_requests' do
    before do
      {
        '/fast' => 5.0, '/medium' => 120.5, '/slow' => 900.25, '/slower' => 1500.0, '/idle' => 30.0
      }.each do |path, duration|
        DebugAgent::HttpRequestTracker.record('GET', path, 200, duration, '10.0.0.1')
      end
    end

    it 'returns the slowest requests first using the existing record shape' do
      res = tool('get_slow_requests')
      expect(res['count']).to eq(5)
      expect(res['requests'].map { |r| r['path'] }).to eq(%w[/slower /slow /medium /idle /fast])
      expect(res['requests'][0]).to include('duration_ms' => 1500.0, 'method' => 'GET', 'status' => 200, 'client' => '10.0.0.1')
      expect(res['requests'][0].keys).to match_array(%w[timestamp method path status duration_ms client])
    end

    it 'filters by threshold_ms' do
      res = tool('get_slow_requests', 'threshold_ms' => 100)
      expect(res['count']).to eq(3)
      expect(res['requests'].map { |r| r['path'] }).to eq(%w[/slower /slow /medium])

      res = tool('get_slow_requests', 'threshold_ms' => '900.25')
      expect(res['requests'].map { |r| r['path'] }).to eq(%w[/slower /slow])

      expect(tool('get_slow_requests', 'threshold_ms' => 99_999)['requests']).to eq([])
    end

    it 'caps the result at 20 requests' do
      25.times { |i| DebugAgent::HttpRequestTracker.record('GET', "/bulk/#{i}", 200, i.to_f) }
      res = tool('get_slow_requests')
      expect(res['count']).to eq(20)
      expect(res['requests'].size).to eq(20)
      expect(res['requests'].first['path']).to eq('/slower')
      expect(res['requests'].last['path']).to eq('/bulk/9')
      expect(res['requests'].map { |r| r['duration_ms'] }).to be_in_descending_order
    end
  end

  describe 'existing buffer tools' do
    it 'lists recent requests newest first and reports errors' do
      DebugAgent::HttpRequestTracker.record('GET', '/ok', 200, 1.5)
      DebugAgent::HttpRequestTracker.record('POST', '/bad', 422, 2.5)
      recent = tool('get_recent_requests')
      expect(recent['total']).to eq(2)
      expect(recent['requests'].map { |r| r['path'] }).to eq(%w[/bad /ok])
      expect(tool('get_error_requests')['requests'].map { |r| r['status'] }).to eq([422])
      expect(tool('get_request_stats')).to include('total_requests' => 2, 'error_count' => 1)
    end
  end
end

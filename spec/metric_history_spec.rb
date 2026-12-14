# Flight recorder (contract: cross-port metric history).
#
# get_metric_history and get_metric_trends are exercised through the REGISTRY
# path, exactly the way the engine calls them (String-keyed JSON arguments), on
# a synthetic clock: MetricHistory.reset detaches the real sampler for every
# example, samples are fed by hand and the clock is pinned, so nothing here
# depends on wall time beyond the one example that proves the real sampler's
# immediate first sample.
require 'spec_helper'

RSpec.describe 'flight recorder (metric history and trends)' do
  BASE_TS = Time.utc(2026, 12, 8, 12, 0, 0).to_i * 1000

  def sample_at(i, fields = {})
    DebugAgent::MetricHistory::Sample.new(**fields.merge(ts: BASE_TS + i * 10_000))
  end

  def clock_at(i)
    -> { sample_at(i).ts }
  end

  def record(i, fields = {})
    DebugAgent::MetricHistory.record(sample_at(i, fields))
  end

  def history
    DebugAgent::MetricHistory
  end

  # Exactly the way the engine calls a tool: String-keyed arguments.
  def tool(name, args = {})
    DebugAgent::REGISTRY.execute(name, args.transform_keys(&:to_s))
  end

  # JSON round trip (String keys, nulls) - what the model receives.
  def tool_json(name, args = {})
    JSON.parse(JSON.generate(tool(name, args)))
  end

  def snapshot
    history.snapshot.first
  end

  # Detach the real sampler and drive the tools with synthetic samples.
  def reset_recorder(interval = 10, clock_index = 0)
    history.reset(interval)
    history.clock = clock_at(clock_index)
  end

  around do |example|
    saved_clock = history.clock
    saved_collector = history.collector
    reset_recorder
    example.run
  ensure
    history.collector = saved_collector
    history.clock = saved_clock
    # Leave production behaviour behind (a not-started recorder that the next
    # engine start launches), as the Go suite does.
    history.stop
    history.reset(10, started: false)
  end

  describe 'get_metric_history' do
    it 'returns the windowed gauge series, downsampled, with a rising trend and summary numbers' do
      120.times { |i| record(i, rss_bytes: (100 + i).to_f) }
      history.clock = clock_at(120)

      res = tool_json('get_metric_history', metric: 'rss_bytes', last_minutes: 10, max_points: 30)
      expect(res).not_to have_key('error')
      # The window covers the last 10 of the 20 minutes: samples 60..119.
      expect([res['sample_count'], res['total_samples']]).to eq([60, 120])
      expect(res['points'].size).to eq(30)
      timestamps = res['points'].map { |p| p[0] }
      values = res['points'].map { |p| p[1] }
      expect(timestamps).to eq(timestamps.sort)
      expect(timestamps.first).to eq(sample_at(60).ts)
      expect(values.first).to be < values.last
      # First third of the window averages 169.5, last third 209.5: +23.6%.
      summary = res['summary']
      expect(summary['trend']).to eq('rising')
      expect(summary['change_percent']).to eq(23.5988)
      expect(summary['first']).to eq(160.0)
      expect(summary['last']).to eq(219.0)
      expect(summary['min']).to eq(160.0)
      expect(summary['max']).to eq(219.0)
      expect(res['window_minutes']).to eq(10.0)
      expect(res['retention_minutes']).to eq(120.0)
      expect(res['sampling_interval_seconds']).to eq(10)
      expect(res['latest_sample_age_seconds']).to eq(10.0) # the clock sits one tick past the last sample
      expect(res['available']).to be(true)
      expect([res['unit'], res['kind'], res['metric']]).to eq(['bytes', 'gauge', 'rss_bytes'])
      expect(res['description']).to be_a(String)
      expect(res).not_to have_key('message')
    end

    it 'derives interval metrics from the cumulative counters, with a null latency when no request completed' do
      counts = [0.0, 6.0, 6.0, 18.0]
      durations = [0.0, 600.0, 600.0, 5400.0]
      e5 = [0.0, 1.0, 1.0, 1.0]
      errs = [0.0, 0.0, 5.0, 5.0]
      counts.each_index do |i|
        record(i, request_count: counts[i], request_ms_total: durations[i], response_5xx: e5[i], error_count: errs[i])
      end
      history.clock = clock_at(3)

      cases = {
        'request_rate' => [0.6, 0.0, 1.2],
        'request_latency_ms' => [100.0, nil, 400.0], # no request completed in the second interval
        'response_5xx_rate' => [0.1, 0.0, 0.0],
        'error_rate' => [0.0, 0.5, 0.0]
      }
      cases.each do |metric, want|
        res = tool_json('get_metric_history', metric: metric)
        expect(res['kind']).to eq('per_interval'), metric
        pts = res['points']
        expect(pts.size).to eq(3), "#{metric}: a per-interval series omits the first sample"
        expect(pts.map { |p| p[0] }).to eq([1, 2, 3].map { |i| sample_at(i).ts })
        expect(pts.map { |p| p[1] }).to eq(want), metric
      end
    end

    it 'keeps a null inside a series where the platform had no value' do
      record(0, heap_used_bytes: 1.0)
      record(1, heap_used_bytes: nil)
      record(2, heap_used_bytes: 3.0)
      history.clock = clock_at(2)

      res = tool_json('get_metric_history', metric: 'heap_used_bytes')
      expect(res['points']).to eq([[sample_at(0).ts, 1.0], [sample_at(1).ts, nil], [sample_at(2).ts, 3.0]])
      expect(res['available']).to be(true)
      expect(res['summary']).to include('first' => 1.0, 'last' => 3.0, 'min' => 1.0, 'max' => 3.0, 'avg' => 2.0, 'trend' => 'rising')
      expect(res['note']).to include('only 2 sample(s) in the window')
    end

    it 'reports a metric rising from zero as rising without a change percent' do
      record(0, request_count: 0.0)
      record(1, request_count: 0.0)
      record(2, request_count: 5.0)
      record(3, request_count: 10.0)
      history.clock = clock_at(3)

      res = tool_json('get_metric_history', metric: 'request_rate')
      expect(res['summary']).to include('trend' => 'rising', 'change_percent' => nil, 'note' => 'was zero at the start of the window')
      row = tool_json('get_metric_trends')['trends'].find { |t| t['metric'] == 'request_rate' }
      expect(row['trend']).to eq('rising')
      expect(row['change_percent']).to be_nil
      expect(row['note']).to eq('was zero at the start of the window')
    end

    it 'answers a missing or unknown metric with a plain message naming every metric' do
      # metric is a required parameter: the registry answers before the body runs.
      expect(tool('get_metric_history', {})).to eq(error: 'metric is required')
      # A present-but-blank value (nil or whitespace) reaches the body, which
      # names every accepted metric.
      [nil, '', '   '].each do |blank|
        err = tool('get_metric_history', metric: blank)[:error]
        expect(err).to include('metric is required; one of: ', 'rss_bytes')
      end

      err = tool('get_metric_history', metric: 'nope')[:error]
      expect(err).to include('unknown metric "nope"', 'gc_pause_ms')
      expect(err.split('one of: ').last.split(', ')).to eq(history::DEFS.map(&:name))
    end

    it 'reports "No metric samples yet" before the first sample' do
      res = tool_json('get_metric_history', metric: 'heap_used_bytes')
      expect(res['message']).to include('No metric samples yet')
      expect(res['sample_count']).to eq(0)
      expect(res['points']).to eq([])
      expect(res['summary']).to eq('trend' => 'unknown')
      expect(res['total_samples']).to eq(0)

      trends = tool_json('get_metric_trends')
      expect(trends['message']).to include('No metric samples yet')
      expect(trends['sample_count']).to eq(0)
      expect(trends['trends']).to eq([])
      expect(trends).not_to have_key('error')
    end

    it 'reports the disabled message naming the variable when the interval is 0' do
      reset_recorder(0)
      record(0, heap_used_bytes: 1.0)

      %w[get_metric_history get_metric_trends].each do |name|
        args = name == 'get_metric_history' ? { metric: 'rss_bytes' } : {}
        res = tool_json(name, args)
        expect(res['error']).to eq('metric history is disabled: DEBUG_AGENT_METRICS_INTERVAL_SECONDS=0')
        expect(res['sampling_interval_seconds']).to eq(0)
        expect(res['window_minutes']).to eq(0.0)
        expect(res['retention_minutes']).to eq(0.0)
      end
      expect(history.started?).to be(true) # a disabled recorder is "started" and never launches the loop
    end

    it 'marks a metric the platform cannot measure as unavailable' do
      3.times { |i| record(i, heap_used_bytes: 1.0) }
      history.clock = -> { sample_at(3).ts + 120_000 } # old enough for no start-up note

      res = tool_json('get_metric_history', metric: 'rss_bytes')
      expect(res['available']).to be(false)
      expect(res['message']).to eq('rss_bytes is not available on this platform or runtime')
      expect(res['points'].map { |p| p[1] }).to eq([nil, nil, nil])
      expect(res['summary']).to eq('trend' => 'unknown')
      expect(res).not_to have_key('note')
    end

    it 'keeps the last 720 samples and clamps the window to the retention' do
      730.times { |i| record(i, heap_used_bytes: i.to_f) }
      expect(snapshot.size).to eq(720)
      expect([snapshot.first.ts, snapshot.last.ts]).to eq([sample_at(10).ts, sample_at(729).ts])
      history.clock = clock_at(729)

      res = tool_json('get_metric_history', metric: 'heap_used_bytes', last_minutes: 100_000)
      expect(res['window_minutes']).to eq(120.0)
      expect(res['sample_count']).to eq(720)
      expect(res['total_samples']).to eq(720)
      expect(res['points'].size).to eq(60) # the default max_points
      expect(res['points'].first[0]).to eq(sample_at(10).ts)
      expect(res['points'].last[0]).to eq(sample_at(718).ts) # the last of 60 twelve-sample buckets
    end

    it 'caps max_points at 300' do
      400.times { |i| record(i, heap_used_bytes: i.to_f) }
      history.clock = clock_at(399)

      res = tool_json('get_metric_history', metric: 'heap_used_bytes', last_minutes: 120, max_points: 5000)
      expect(res['points'].size).to eq(300)
      expect(res['sample_count']).to eq(400)
    end

    it 'averages a bucket without values into a null at its first timestamp' do
      10.times { |i| record(i, heap_used_bytes: i < 5 ? i.to_f : nil) }
      history.clock = clock_at(9)

      res = tool_json('get_metric_history', metric: 'heap_used_bytes', max_points: 2)
      expect(res['points'].size).to eq(2)
      expect(res['points']).to eq([[sample_at(0).ts, 2.0], [sample_at(5).ts, nil]])
      # The summary is computed over the window BEFORE downsampling.
      expect(res['summary']).to include('first' => 0.0, 'last' => 4.0, 'avg' => 2.0, 'trend' => 'rising')
      expect(res['sample_count']).to eq(10)
    end

    it 'notes a short window, a window without values and a young history' do
      6.times { |i| record(i, heap_used_bytes: i.to_f, rss_bytes: (i < 3 ? i.to_f : nil)) }
      history.clock = clock_at(5) # 50 s after mount

      res = tool_json('get_metric_history', metric: 'heap_used_bytes')
      expect(res['note']).to eq('history covers only 50 s since the agent was mounted: start-up effects can dominate trends')

      # Window with only one value (the last two samples, rss is null there).
      short = tool_json('get_metric_history', metric: 'rss_bytes', last_minutes: 0.5)
      expect(short['sample_count']).to eq(4) # samples 2..5, the cutoff is inclusive
      expect(short['note']).to eq('only 1 sample(s) in the window: trends become meaningful after a few minutes; ' \
                                 'history covers only 50 s since the agent was mounted: start-up effects can dominate trends')

      # Window without any value.
      empty = tool_json('get_metric_history', metric: 'rss_bytes', last_minutes: 0.25)
      expect(empty['available']).to be(true)
      expect(empty['note']).to eq('no value in the window: Resident set size of the process ' \
                                 '(Linux /proc/self/statm; peak resident set size via getrusage ru_maxrss on macOS; null elsewhere); ' \
                                 'history covers only 50 s since the agent was mounted: start-up effects can dominate trends')
      expect(empty['summary']).to eq('trend' => 'unknown')

      # Once the buffer reaches back beyond two minutes the warning disappears.
      history.clock = -> { sample_at(5).ts + 120_000 }
      res = tool_json('get_metric_history', metric: 'heap_used_bytes', last_minutes: 20)
      expect(res['sample_count']).to eq(6)
      expect(res).not_to have_key('note')
    end

    it 'accepts numeric strings and ignores non-numeric or non-positive arguments' do
      120.times { |i| record(i, heap_used_bytes: i.to_f) }
      history.clock = clock_at(119)

      res = tool_json('get_metric_history', { metric: 'heap_used_bytes', last_minutes: '10', max_points: '30' })
      expect(res['sample_count']).to eq(61) # samples 59..119: the cutoff is inclusive
      expect(res['points'].size).to eq(30)
      res = tool_json('get_metric_history', metric: 'heap_used_bytes', last_minutes: -5, max_points: 'abc')
      expect(res['window_minutes']).to eq(10.0)
      expect(res['points'].size).to eq(60)
      res = tool_json('get_metric_history', metric: 'heap_used_bytes', last_minutes: 100_000)
      expect(res['window_minutes']).to eq(120.0)
    end
  end

  describe 'get_metric_trends' do
    it 'orders trends by change, lists unavailable metrics and warns about a short window' do
      6.times { |i| record(i, rss_bytes: (100 + 20 * i).to_f, heap_used_bytes: 50.0) }
      history.clock = clock_at(5)

      res = tool('get_metric_trends', {})
      expect(res.keys).to eq(%i[window_minutes sampling_interval_seconds retention_minutes total_samples trend_threshold_percent trends sample_count latest_sample_age_seconds unavailable_metrics note])
      expect(res[:trends].map { |t| t[:metric] }).to eq(%w[rss_bytes heap_used_bytes])
      top = res[:trends][0]
      expect(top.keys).to eq(%i[metric kind unit description current first last min max avg change_percent trend])
      expect(top[:trend]).to eq('rising')
      # First third of the window averages 110, last third 190: +72.7%.
      expect(top[:change_percent]).to eq(72.7273)
      expect(top[:current]).to eq(200.0)
      expect(top[:min]).to eq(100.0)
      expect(top[:max]).to eq(200.0)
      calm = res[:trends][1]
      expect(calm[:metric]).to eq('heap_used_bytes')
      expect(calm[:trend]).to eq('flat')
      expect(calm[:change_percent]).to eq(0.0)
      expect(calm[:current]).to eq(50.0)
      expect(res[:unavailable_metrics]).to include('cpu_percent', 'request_rate', 'gc_pause_ms', 'heap_live_slots', 'runnable_threads')
      expect(res[:unavailable_metrics]).not_to include('rss_bytes', 'heap_used_bytes')
      expect(res[:sample_count]).to eq(6)
      expect(res[:total_samples]).to eq(6)
      expect(res[:trend_threshold_percent]).to eq(10.0)
      expect(res[:latest_sample_age_seconds]).to eq(0.0)
      expect(res[:note]).to eq('history covers only 50 s since the agent was mounted: start-up effects can dominate trends')

      # A window that only covers the last two samples says so instead of
      # presenting a two-point trend as a finding.
      short = tool('get_metric_trends', last_minutes: 0.25)
      expect(short[:sample_count]).to eq(2)
      expect(short[:note]).to include('only 2 sample(s)')
      expect(short[:trends].map { |t| t[:metric] }).to eq(%w[rss_bytes heap_used_bytes])

      # Beyond two minutes of history the start-up warning disappears.
      history.clock = -> { sample_at(5).ts + 120_000 }
      old = tool('get_metric_trends', {})
      expect(old[:sample_count]).to eq(6)
      expect(old).not_to have_key('note')
    end

    it 'sorts by absolute change and breaks ties by name' do
      6.times do |i|
        record(i, rss_bytes: (100 - 10 * i).to_f, heap_used_bytes: (100 + 40 * i).to_f,
               thread_count: 7.0, gc_count: (i < 3 ? 0.0 : (i - 2) * 3.0))
      end
      history.clock = clock_at(5)

      res = tool('get_metric_trends', {})
      # First vs last third of the window: heap +133.3%, gc_count rises from zero
      # (counts as 100%), rss -42.1%, thread_count flat.
      expect(res[:trends].map { |t| [t[:metric], t[:trend]] }).to eq([
        %w[heap_used_bytes rising], %w[gc_count rising], %w[rss_bytes falling], %w[thread_count flat]
      ])
      expect(res[:trends][0][:change_percent]).to eq(133.3333)
      expect(res[:trends][2][:change_percent]).to eq(-42.1053)
      expect(res[:trends][1][:change_percent]).to be_nil
      expect(res[:trends][1][:note]).to eq('was zero at the start of the window')
      expect(res[:trends][3]).to include(change_percent: 0.0)
    end

    it 'keeps a metric without values in the window as "unknown" and without statistics' do
      6.times { |i| record(i, request_count: 5.0, request_ms_total: 10.0, heap_used_bytes: 1.0) }
      history.clock = clock_at(5)

      # No request completed in any interval: every latency value is null.
      row = tool('get_metric_trends', {})[:trends].find { |t| t[:metric] == 'request_latency_ms' }
      expect(row).to include(metric: 'request_latency_ms', kind: 'per_interval', unit: 'ms', trend: 'unknown')
      expect(row.keys).not_to include(:current, :first, :min, :avg, :change_percent)
    end

    it 'reports "No metric samples yet" before the first sample and the disabled message at interval 0' do
      expect(tool('get_metric_trends', {})[:message]).to include('No metric samples yet')
      reset_recorder(0)
      expect(tool('get_metric_trends', {})[:error]).to eq('metric history is disabled: DEBUG_AGENT_METRICS_INTERVAL_SECONDS=0')
    end
  end

  describe 'sampler' do
    it 'reads the resident set size without spawning a process: procfs first, getrusage on darwin, nil when unavailable' do
      rss = history.resident_set_size
      if RUBY_PLATFORM.include?('darwin')
        expect(rss).to be_a(Float)
        expect(rss).to be_positive # peak RSS from getrusage ru_maxrss, in bytes
        expect(history.getrusage_maxrss).to be_positive
      else
        expect(rss.nil? || (rss.is_a?(Float) && rss.positive?)).to be(true)
      end

      # A Ruby without Fiddle, or a failing getrusage, yields nil instead of raising.
      saved = history.instance_variable_get(:@getrusage_fn)
      begin
        history.instance_variable_set(:@getrusage_fn, ->(*) { raise LoadError, 'no fiddle' })
        expect(history.getrusage_maxrss).to be_nil
        history.instance_variable_set(:@getrusage_fn, ->(*) { -1 })
        expect { history.getrusage_maxrss }.not_to raise_error
        expect(history.getrusage_maxrss).to be_nil
        history.instance_variable_set(:@getrusage_fn, false)
        expect(history.getrusage_maxrss).to be_nil
      ensure
        history.instance_variable_set(:@getrusage_fn, saved)
      end
      sample = history.collect_sample
      expect(sample.rss_bytes.nil? || sample.rss_bytes.positive?).to be(true)
    end

    it 'drops the sample of a failing collector and keeps recording afterwards' do
      history.collector = -> { raise 'collector exploded' }
      expect(history.sample_once).to be(false)
      expect(snapshot).to eq([])

      history.collector = -> { sample_at(0, heap_used_bytes: 1.0) }
      expect(history.sample_once).to be(true)
      expect(snapshot.size).to eq(1)
      expect(snapshot.first.heap_used_bytes).to eq(1.0)
    end

    it 'keeps the loop alive when the collector raises' do
      history.reset(1, started: false)
      history.collector = -> { raise 'collector exploded' }
      history.start(1)
      thread = history.instance_variable_get(:@thread)
      expect(thread).to be_a(Thread)
      expect(thread.report_on_exception).to be(false)
      sleep 0.2 # the first (failing) sample is taken immediately
      expect(thread.alive?).to be(true)
      expect(snapshot).to eq([])
    end

    it 'normalises the interval: 0 disables, anything else outside 1..3600 falls back to 10' do
      expect(history.normalize_interval(0)).to eq(0)
      expect(history.normalize_interval(-5)).to eq(10)
      expect(history.normalize_interval(5)).to eq(5)
      expect(history.normalize_interval(5000)).to eq(10)
      expect(history.normalize_interval(3600)).to eq(3600)
      expect(history.normalize_interval(3601)).to eq(10)
      expect(history.normalize_interval(nil)).to eq(10)
      expect(history.normalize_interval('7')).to eq(7)
      expect(history.normalize_interval('abc')).to eq(10)
    end

    it 'starts once, takes the first sample immediately and lets the first start win' do
      history.reset(10, started: false)
      expect(history.started?).to be(false)

      history.start(3600)
      history.start(1) # ignored: the first start wins

      deadline = Time.now + 5
      until snapshot.size >= 1 || Time.now > deadline
        sleep 0.01
      end
      samples = snapshot
      expect(samples.size).to be >= 1
      expect(history.interval).to eq(3600)
      expect(samples.first.ts).to eq(sample_at(0).ts)
      expect(samples.first.heap_used_bytes).to be_a(Float) # the real collector
      thread = history.instance_variable_get(:@thread)
      expect(thread.report_on_exception).to be(false)
      history.stop
      expect(thread.alive?).to be(false)

      # The disabled recorder never starts a loop and says so through the tools.
      history.reset(10, started: false)
      history.start(0)
      expect(history.started?).to be(true)
      expect(history.interval).to eq(0)
      expect(history.instance_variable_get(:@thread)).to be_nil
      expect(tool('get_metric_trends', {})[:error]).to include('DEBUG_AGENT_METRICS_INTERVAL_SECONDS=0')
    end

    it 'starts lazily with the environment interval when a tool runs without an engine' do
      history.reset(10, started: false)
      with_env('DEBUG_AGENT_METRICS_INTERVAL_SECONDS' => '0') do
        expect(tool('get_metric_trends', {})[:error]).to include('DEBUG_AGENT_METRICS_INTERVAL_SECONDS=0')
      end
      expect(history.started?).to be(true)
      expect(history.interval).to eq(0)
      expect(history.instance_variable_get(:@thread)).to be_nil
    end

    it 'is started by the engine with the configured interval' do
      history.reset(10, started: false)
      DebugAgent::DebugEngine.new(DebugAgent::Config.new(metrics_interval_seconds: 3600, llm: DebugAgent::LLMConfig.new.defaults!))
      expect(history.started?).to be(true)
      expect(history.interval).to eq(3600)
    end
  end

  describe 'counters' do
    it 'advances by the expected deltas in the HTTP tracker and the error recorder' do
      # A moving clock for cpu_percent that lands every sample on a new tick (the
      # real clock has millisecond resolution; two samples in the same millisecond
      # leave the interval at zero and cpu_percent nil).
      tick = [BASE_TS]
      history.clock = -> { tick[0] += 7 }
      before = history.collect_sample
      tracker = DebugAgent::HttpRequestTracker
      tracker.record('GET', '/ok', 200, 5, 'c')
      tracker.record('GET', '/boom', 500, 25, 'c')
      tracker.record('GET', '/nf', 404, 1, 'c')
      DebugAgent.record_error(RuntimeError.new('captured'), path: '/x')
      finish = DebugAgent.begin_request('GET', '/slow', 'c')
      after = history.collect_sample
      finish.call(200)

      expect(after.request_count - before.request_count).to eq(3)
      expect(after.response_5xx - before.response_5xx).to eq(1)
      expect(after.response_4xx - before.response_4xx).to eq(1)
      expect(after.request_ms_total - before.request_ms_total).to eq(31)
      expect(after.error_count - before.error_count).to eq(1)
      expect(after.active_requests - before.active_requests).to eq(1)
      expect(after.heap_used_bytes).to be_a(Float)
      expect(after.gc_count).to be_a(Float)
      # GC.stat[:time] exists from Ruby 3.1; on 3.0 the pause series is reported unavailable (nil).
      if GC.stat.key?(:time)
        expect(after.gc_pause_ms_total).to be_a(Float)
      else
        expect(after.gc_pause_ms_total).to be_nil
      end
      expect(after.thread_count).to be >= 1.0
      expect(after.heap_live_slots).to be_a(Float)
      expect(after.cpu_percent).to be >= 0
      expect(after.gc_count).to be >= before.gc_count

      # The end callback feeds the counters too, and the in-flight gauge drops back.
      later = history.collect_sample
      expect(later.request_count - after.request_count).to eq(1)
      expect(later.active_requests).to eq(after.active_requests - 1)
      expect(later.cpu_percent).to be >= 0

      # The existing tracker tools keep their shape.
      recent = tool_json('get_recent_requests')
      expect(recent['requests'].first.keys).to eq(%w[timestamp method path status duration_ms client])
      expect(recent['requests'].first).to include('path' => '/slow', 'status' => 200) # newest first
      expect(tool_json('get_request_stats')).to include('total_requests' => tracker.all.size)
      expect(tool_json('get_recent_errors')['errors'].first).to include('message' => 'captured')
    end

    it 'exposes the cumulative counters as snapshots' do
      before = DebugAgent::HttpRequestTracker.totals
      DebugAgent::HttpRequestTracker.record('GET', '/a', 503, 2.5)
      DebugAgent::HttpRequestTracker.record('GET', '/b', 404, 1.0)
      DebugAgent::HttpRequestTracker.record('GET', '/c', 204, 0.5)
      after = DebugAgent::HttpRequestTracker.totals
      expect(after[:count] - before[:count]).to eq(3)
      expect(after[:duration_ms] - before[:duration_ms]).to eq(4.0)
      expect(after[:status_5xx] - before[:status_5xx]).to eq(1)
      expect(after[:status_4xx] - before[:status_4xx]).to eq(1)
      expect(before).not_to be_frozen # snapshots are independent copies
      expect(DebugAgent::HttpRequestTracker.active_count).to eq(DebugAgent::HttpRequestTracker.active.size)

      errors = DebugAgent.error_count_total
      DebugAgent.record_error(ArgumentError.new('x'))
      expect(DebugAgent.error_count_total).to eq(errors + 1)
    end
  end

  describe 'registration' do
    it 'offers both tools to the model as read-only with their parameters' do
      %w[get_metric_history get_metric_trends].each do |name|
        expect(DebugAgent.registry.names).to include(name)
        expect(DebugAgent.registry.mutating?(name)).to be(false)
      end
      history_tool = DebugAgent.registry.get('get_metric_history')
      expect(history_tool.mutating).to be(false)
      expect(history_tool.params.keys).to eq(%i[metric last_minutes max_points])
      expect(history_tool.params[:metric][:type]).to eq('string')
      expect(history_tool.params[:metric][:description]).to include('rss_bytes', 'gc_pause_ms')
      expect(history_tool.params[:metric][:required]).not_to be(false) # required, like the Go/Node/.NET schemas
      expect(history_tool.params.values.map { |p| p[:required] }).to eq([nil, false, false])
      schema = history_tool.to_schema
      expect(schema['function']['name']).to eq('get_metric_history')
      expect(schema['function']['parameters']['properties'].keys).to eq(%w[metric last_minutes max_points])
      expect(schema['function']['parameters']['required']).to eq(['metric'])

      trends_tool = DebugAgent.registry.get('get_metric_trends')
      expect(trends_tool.params.keys).to eq([:last_minutes])
      expect(trends_tool.to_schema['function']['parameters']['properties']['last_minutes']['type']).to eq('number')
      offered = DebugAgent.registry.all_schemas.map { |s| s['function']['name'] }
      expect(offered).to include('get_metric_history', 'get_metric_trends')
    end

    it 'lists the thirteen contract metrics first, then the Ruby-specific extras' do
      expect(history::DEFS.first(13).map(&:name)).to eq(
        %w[rss_bytes heap_used_bytes cpu_percent thread_count open_fds active_requests request_rate
           request_latency_ms response_5xx_rate response_4xx_rate error_rate gc_pause_ms gc_count]
      )
      expect(history::DEFS.map(&:name).uniq.size).to eq(history::DEFS.size)
      expect(history::DEFS.map(&:kind).uniq).to eq(%w[gauge per_interval])
      expect(history::DEFS.last(2).map(&:name)).to eq(%w[heap_live_slots runnable_threads])
    end
  end
end

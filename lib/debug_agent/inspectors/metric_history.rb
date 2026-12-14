require 'thread'
require 'etc'
require_relative '../runtime_switch'

begin
  require 'objspace'
rescue LoadError
  nil
end

module DebugAgent
  # ─── Flight recorder ─────────────────────────────────────────────────────────
  #
  # Every other inspector reports the present. The flight recorder samples a
  # fixed set of process metrics every DEBUG_AGENT_METRICS_INTERVAL_SECONDS
  # seconds from the moment the agent is mounted, keeps the last 720 samples in
  # a bounded ring buffer and serves them through get_metric_history and
  # get_metric_trends, so the model can answer "is it growing", "when did it
  # start" and "is it getting worse" instead of only "how is it right now".
  #
  # The recorder only observes: one plain Ruby thread (which never keeps the
  # process alive), a fixed-size buffer, no allocation proportional to the load
  # of the host, and a sample whose collector raises is dropped instead of
  # propagated. Metric names and their meaning are shared verbatim with the
  # other debug-agent ports; keep them aligned.
  module MetricHistory
    INTERVAL_ENV = 'DEBUG_AGENT_METRICS_INTERVAL_SECONDS'.freeze
    DEFAULT_INTERVAL = 10
    MAX_INTERVAL = 3600
    CAPACITY = 720 # samples kept (2 h at the default interval)
    DEFAULT_WINDOW_MIN = 10.0
    MAX_WINDOW_MIN = 1440.0
    DEFAULT_POINTS = 60
    MAX_POINTS = 300
    TREND_THRESHOLD_PCT = 10.0
    YOUNG_SECONDS = 120 # below this age the buffer still reflects start-up

    NO_SAMPLES_MESSAGE =
      'No metric samples yet: the flight recorder takes its first sample when the agent is mounted ' \
      'and then every sampling_interval_seconds.'.freeze
    DISABLED_ERROR = 'metric history is disabled: DEBUG_AGENT_METRICS_INTERVAL_SECONDS=0'.freeze
    FEW_SAMPLES_NOTE = 'only %d sample(s) in the window: trends become meaningful after a few minutes'.freeze
    YOUNG_NOTE =
      'history covers only %.0f s since the agent was mounted: start-up effects can dominate trends'.freeze
    ZERO_START_NOTE = 'was zero at the start of the window'.freeze

    # One tick of the recorder. A nil field is a value the platform cannot
    # provide (reported as null); cpu_percent describes the interval that ended
    # at ts and is nil for the very first sample.
    Sample = Struct.new(
      :ts, :rss_bytes, :heap_used_bytes, :cpu_seconds_total, :cpu_percent,
      :thread_count, :open_fds, :active_requests, :gc_count, :gc_pause_ms_total,
      :request_count, :request_ms_total, :response_5xx, :response_4xx, :error_count,
      :heap_live_slots, :runnable_threads,
      keyword_init: true
    )

    # A metric the tools accept: kind is "gauge" (sampled) or "per_interval"
    # (for the interval ending at the sample); present tells whether the
    # runtime/platform can measure it; at returns the value of sample i
    # (nil = no value).
    MetricDef = Struct.new(:name, :kind, :unit, :desc, :present, :at, keyword_init: true)

    class << self
      def gauge(name, unit, desc, field)
        MetricDef.new(
          name: name, kind: 'gauge', unit: unit, desc: desc,
          present: present(field),
          at: ->(i, samples) { samples[i][field] }
        )
      end

      def present(field)
        ->(sample) { !sample[field].nil? }
      end

      # Derives an interval value from two consecutive samples; the very first
      # sample has no predecessor and therefore no value.
      def since_previous(&derive)
        lambda do |i, samples|
          next nil if i.zero?

          derive.call(samples[i - 1], samples[i])
        end
      end

      # Turns a cumulative counter into a rate over the interval.
      def per_second(field)
        lambda do |prev, cur|
          a, b = prev[field], cur[field]
          secs = (cur.ts - prev.ts) / 1000.0
          next nil if a.nil? || b.nil? || secs <= 0

          [(b - a).to_f, 0.0].max / secs
        end
      end

      # Average duration of the requests completed over the interval; nil when
      # no request completed.
      def request_latency(prev, cur)
        return nil if prev.request_count.nil? || cur.request_count.nil?
        return nil if prev.request_ms_total.nil? || cur.request_ms_total.nil?

        n = cur.request_count - prev.request_count
        return nil if n <= 0

        (cur.request_ms_total - prev.request_ms_total).to_f / n
      end

      # Stop-the-world (in MRI: total) GC time that passed during the interval.
      def gc_pause_delta(prev, cur)
        return nil if prev.gc_pause_ms_total.nil? || cur.gc_pause_ms_total.nil?

        [cur.gc_pause_ms_total - prev.gc_pause_ms_total, 0.0].max
      end
    end

    # Every metric the tools accept, in reporting order. The first thirteen
    # names are the cross-port contract; the entries after them are Ruby-specific.
    DEFS = [
      gauge('rss_bytes', 'bytes',
            'Resident set size of the process (Linux /proc/self/statm; peak resident set size via getrusage ru_maxrss on macOS; null elsewhere)',
            :rss_bytes),
      gauge('heap_used_bytes', 'bytes',
            'Bytes in use by live Ruby object slots, estimated as GC.stat[:heap_live_slots] x slot size ' \
            '(40 bytes) without walking the heap; bytes allocated outside the slots are not included. ' \
            'get_memory_size reports the exact memsize_of_all figure on demand',
            :heap_used_bytes),
      MetricDef.new(
        name: 'cpu_percent', kind: 'per_interval', unit: 'percent_of_one_core',
        desc: 'Process CPU time (user+system) over the interval as a percent of one core; ' \
              '100 = one full core, can exceed 100',
        present: present(:cpu_seconds_total),
        at: ->(i, samples) { samples[i].cpu_percent }
      ),
      gauge('thread_count', 'count',
            'Ruby threads alive at the sample (Thread.list.size; the runtime equivalent of OS threads)',
            :thread_count),
      gauge('open_fds', 'count',
            'Open file descriptors (Linux /proc/self/fd, macOS /dev/fd; null elsewhere)',
            :open_fds),
      gauge('active_requests', 'count',
            'HTTP requests in flight at the sample; only requests wrapped with DebugAgent.begin_request are tracked',
            :active_requests),
      MetricDef.new(
        name: 'request_rate', kind: 'per_interval', unit: 'per_second',
        desc: 'HTTP requests recorded by the tracker per second over the interval',
        present: present(:request_count),
        at: since_previous(&per_second(:request_count))
      ),
      MetricDef.new(
        name: 'request_latency_ms', kind: 'per_interval', unit: 'ms',
        desc: 'Average duration of the requests completed over the interval; null when no request completed',
        present: present(:request_ms_total),
        at: since_previous(&method(:request_latency))
      ),
      MetricDef.new(
        name: 'response_5xx_rate', kind: 'per_interval', unit: 'per_second',
        desc: '5xx responses recorded by the tracker per second over the interval',
        present: present(:response_5xx),
        at: since_previous(&per_second(:response_5xx))
      ),
      MetricDef.new(
        name: 'response_4xx_rate', kind: 'per_interval', unit: 'per_second',
        desc: '4xx responses recorded by the tracker per second over the interval',
        present: present(:response_4xx),
        at: since_previous(&per_second(:response_4xx))
      ),
      MetricDef.new(
        name: 'error_rate', kind: 'per_interval', unit: 'per_second',
        desc: 'Errors captured by DebugAgent.record_error per second over the interval (not 5xx responses)',
        present: present(:error_count),
        at: since_previous(&per_second(:error_count))
      ),
      MetricDef.new(
        name: 'gc_pause_ms', kind: 'per_interval', unit: 'ms',
        desc: 'Total GC time during the interval (GC.stat[:time]; MRI reports total GC time, not only stop-the-world pauses)',
        present: present(:gc_pause_ms_total),
        at: since_previous(&method(:gc_pause_delta))
      ),
      gauge('gc_count', 'count',
            'GC cycles completed since the agent was mounted (cumulative)',
            :gc_count),
      gauge('heap_live_slots', 'count',
            'Live slots on the Ruby heap at the sample (GC.stat[:heap_live_slots]; Ruby-specific)',
            :heap_live_slots),
      gauge('runnable_threads', 'count',
            'Ruby threads in runnable state at the sample (holding or waiting for the GVL; Ruby-specific)',
            :runnable_threads)
    ].freeze

    DEFAULT_CLOCK = -> { (Time.now.to_f * 1000).to_i }
    DEFAULT_COLLECTOR = -> { collect_sample }

    @mutex = Mutex.new
    @ring = Array.new(CAPACITY)
    @len = 0
    @next = 0
    @interval = DEFAULT_INTERVAL # seconds between samples; 0 = disabled
    @started = false             # the sampler was started (or explicitly disabled)
    @thread = nil
    @stop = false
    @wake_mutex = Mutex.new
    @wake = ConditionVariable.new

    # Swapped by tests so the recorder and the tools run on a synthetic clock
    # and feed synthetic samples instead of reading the process.
    @clock = DEFAULT_CLOCK
    @collector = DEFAULT_COLLECTOR

    # Collector state: the previous sample's cumulative CPU time and the GC
    # count at the first sample (gc_count is reported since the agent mounted).
    @prev_cpu = nil
    @gc_count_base = nil

    class << self
      attr_accessor :clock, :collector

      # ─── Sampler ──────────────────────────────────────────────────────────────

      # Maps the configured interval onto a sane value: 0 disables sampling,
      # anything else outside 1..3600 (or unparseable) falls back to the default.
      def normalize_interval(seconds)
        value = seconds.nil? ? DEFAULT_INTERVAL : Integer(seconds)
        return 0 if value.zero?
        return DEFAULT_INTERVAL if value.negative? || value > MAX_INTERVAL

        value
      rescue ArgumentError, TypeError
        DEFAULT_INTERVAL
      end

      # Begins sampling once per process. The first start wins: a later call
      # with another interval neither restarts the loop nor changes the
      # reported cadence. 0 disables the recorder (the tools then say so).
      def start(interval_seconds)
        interval = normalize_interval(interval_seconds)
        @mutex.synchronize do
          break if @started

          @started = true
          @interval = interval
          break if interval.zero?

          @stop = false
          @thread = Thread.new { run_loop(interval) }
          @thread.report_on_exception = false
        end
        nil
      end

      # Ends a running loop (tests; production never stops it). Returns as soon
      # as the loop has left its wait.
      def stop
        thread = nil
        @mutex.synchronize do
          @stop = true
          thread = @thread
          @thread = nil
        end
        @wake_mutex.synchronize { @wake.signal }
        thread.join(5) if thread && thread != Thread.current
        nil
      end

      def started?
        @mutex.synchronize { @started }
      end

      # Seconds between samples (0 = disabled).
      def interval
        @mutex.synchronize { @interval }
      end

      # Covers callers that use the registry without an engine (their own
      # tool loop): the recorder starts lazily with the environment interval.
      # A recorder that was disabled stays disabled.
      def ensure_started
        return if started?

        start(Config.env_int(INTERVAL_ENV, DEFAULT_INTERVAL))
      end

      # Takes one sample. While the runtime gate is closed (DebugAgent.enabled?
      # is false) no sample is taken: the history is kept, not extended. A
      # collector that raises has its sample dropped: the recorder must never
      # change how the host application fails. Returns whether a sample was
      # recorded.
      def sample_once
        return false unless DebugAgent.enabled?

        record(@collector.call)
        true
      rescue Exception # rubocop:disable Lint/RescueException
        false
      end

      # Appends a sample to the ring buffer (oldest sample is dropped first).
      def record(sample)
        @mutex.synchronize do
          @ring[@next] = sample
          @next = (@next + 1) % CAPACITY
          @len += 1 if @len < CAPACITY
        end
        nil
      end

      # => [samples (oldest first), interval]
      def snapshot
        @mutex.synchronize do
          start = (@next - @len + CAPACITY) % CAPACITY
          samples = Array.new(@len) { |i| @ring[(start + i) % CAPACITY] }
          [samples, @interval]
        end
      end

      # Test hook: detaches the real sampler, clears the buffer and pins the
      # cadence so the tools can be driven with synthetic samples on a synthetic
      # clock. started: true keeps the lazy start from launching the real loop.
      def reset(interval = DEFAULT_INTERVAL, started: true)
        stop
        @mutex.synchronize do
          @ring = Array.new(CAPACITY)
          @len = 0
          @next = 0
          @interval = interval
          @started = started
        end
        @prev_cpu = nil
        @gc_count_base = nil
        nil
      end

      def run_loop(interval)
        Thread.current.report_on_exception = false
        Thread.current.name = 'debug-agent-metric-sampler' if Thread.current.respond_to?(:name=)
        # The first sample is taken immediately so there is data right after mount.
        sample_once
        loop do
          break if @stop

          @wake_mutex.synchronize { @wake.wait(@wake_mutex, interval) unless @stop }
          break if @stop

          sample_once
        end
      end
      private :run_loop

      # ─── Collector ────────────────────────────────────────────────────────────

      # Reads the process once. Never spawns a process: platform values that are
      # not cheaply readable are left nil (reported as null).
      def collect_sample
        sample = Sample.new(ts: clock.call)
        sample.rss_bytes = resident_set_size
        sample.heap_used_bytes = heap_used_bytes
        sample.gc_pause_ms_total = gc_time_ms_total

        cpu = cpu_seconds_total
        if cpu
          sample.cpu_seconds_total = cpu
          prev = @prev_cpu
          secs = prev ? (sample.ts - prev[:ts]) / 1000.0 : 0.0
          sample.cpu_percent = ([(cpu - prev[:cpu]), 0.0].max / secs * 100) if prev && secs.positive?
          @prev_cpu = { ts: sample.ts, cpu: cpu }
        end

        threads = Thread.list
        sample.thread_count = threads.size.to_f
        sample.runnable_threads = threads.count { |t| t.status.to_s == 'run' }.to_f
        sample.open_fds = open_fd_count
        sample.active_requests = HttpRequestTracker.active_count.to_f

        @gc_count_base ||= GC.count
        sample.gc_count = (GC.count - @gc_count_base).to_f

        totals = HttpRequestTracker.totals
        sample.request_count = totals[:count].to_f
        sample.request_ms_total = totals[:duration_ms].to_f
        sample.response_5xx = totals[:status_5xx].to_f
        sample.response_4xx = totals[:status_4xx].to_f
        sample.error_count = DebugAgent.error_count_total.to_f

        stats = GC.stat
        sample.heap_live_slots = stats[:heap_live_slots].to_f if stats.key?(:heap_live_slots)
        sample
      end

      # Resident set size: current RSS from procfs on Linux, otherwise the peak
      # RSS from getrusage(2) on macOS; nil where neither is available (never a
      # `ps` on a timer).
      def resident_set_size
        procfs_resident_set_size || getrusage_maxrss
      end

      def procfs_resident_set_size
        return nil unless File.readable?('/proc/self/statm')

        fields = File.read('/proc/self/statm').split
        return nil if fields.size < 2

        (fields[1].to_i * page_size).to_f
      rescue StandardError
        nil
      end

      # Peak resident set size (ru_maxrss) through getrusage(2), reached with
      # Fiddle (a default gem) so no child process is spawned. Darwin layout:
      # timeval ru_utime (16) + timeval ru_stime (16), then long ru_maxrss in
      # bytes. nil on other platforms, on a Ruby built without Fiddle, or when
      # the call fails.
      def getrusage_maxrss
        return nil unless RUBY_PLATFORM.include?('darwin')

        fn = getrusage_fn
        return nil unless fn

        buf = Fiddle::Pointer.malloc(256)
        return nil unless fn.call(0, buf).zero? # RUSAGE_SELF = 0

        maxrss = buf[32, 8].unpack1('q!')
        maxrss.positive? ? maxrss.to_f : nil
      rescue LoadError, StandardError
        nil
      end

      # => Fiddle::Function for getrusage, or nil (cached: `false` = unavailable).
      def getrusage_fn
        cached = @getrusage_fn
        return nil if cached == false
        return cached unless cached.nil?

        @getrusage_fn = begin
          require 'fiddle'
          Fiddle::Function.new(
            Fiddle.dlopen(nil)['getrusage'],
            [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT
          )
        rescue LoadError, StandardError
          false
        end
      end

      def page_size
        @page_size ||= begin
          Etc.sysconf(Etc::SC_PAGESIZE)
        rescue StandardError, LoadError
          4096
        end
      end

      # Bytes in use by live Ruby object slots, estimated from GC.stat without
      # walking the heap. ObjectSpace.memsize_of_all visits every object while
      # holding the GVL (about 126 ms on an 8-million-slot heap, on every tick),
      # so the timer-driven sampler never calls it; get_memory_size still
      # reports the exact figure on demand under its tool timeout. A slot is
      # RVALUE_SIZE bytes (BASE_SLOT_SIZE from Ruby 3.4); bytes allocated
      # outside the slots (string buffers, iv tables) are not included.
      def heap_used_bytes
        stats = GC.stat
        return nil unless stats.key?(:heap_live_slots)

        slot = slot_size
        return nil unless slot

        (stats[:heap_live_slots] * slot).to_f
      rescue StandardError
        nil
      end

      def slot_size
        consts = GC::INTERNAL_CONSTANTS
        consts[:RVALUE_SIZE] || consts[:BASE_SLOT_SIZE]
      rescue StandardError, NameError
        nil
      end

      def gc_time_ms_total
        return nil unless GC.stat.key?(:time)

        GC.stat[:time].to_f
      rescue StandardError
        nil
      end

      # Cumulative user+system CPU time of the process (Process.times).
      def cpu_seconds_total
        times = Process.times
        (times.utime + times.stime).to_f
      rescue StandardError
        nil
      end

      # Open file descriptors: /proc/self/fd on Linux, /dev/fd on macOS (both a
      # directory listing, like procfs); nil elsewhere.
      def open_fd_count
        dir = if RUBY_PLATFORM.include?('linux')
                '/proc/self/fd'
              elsif RUBY_PLATFORM.include?('darwin')
                '/dev/fd'
              end
        return nil unless dir

        Dir.children(dir).size.to_f
      rescue StandardError
        nil
      end

      # ─── Series helpers ───────────────────────────────────────────────────────

      def find(name)
        DEFS.find { |defn| defn.name == name }
      end

      def metric_names
        DEFS.map(&:name).join(', ')
      end

      # => [[ts, value_or_nil], ...] oldest first. A per-interval metric has no
      # value before the second sample; only a platform gap leaves a null inside
      # a series.
      def series_of(defn, samples)
        samples.each_with_index.filter_map do |sample, i|
          next if i.zero? && defn.kind == 'per_interval'

          [sample.ts, defn.at.call(i, samples)]
        end
      end

      def window_of(points, cutoff)
        points.select { |ts, _value| ts >= cutoff }
      end

      def values_of(points)
        points.filter_map { |_ts, value| value }
      end

      # Averages the points into at most max_points time buckets so the model
      # never receives more than a few hundred numbers. A bucket without any
      # value keeps its place on the time axis with a null.
      def downsample(points, max_points)
        return points if points.size <= max_points

        out = []
        t0 = points[0][0]
        span = (points[-1][0] - t0).to_f + 1
        i = 0
        max_points.times do |b|
          break if i >= points.size

          bucket_end = t0 + (span * (b + 1) / max_points).to_i
          first_ts = points[i][0]
          sum = 0.0
          n = 0
          while i < points.size && points[i][0] < bucket_end
            value = points[i][1]
            if value
              sum += value
              n += 1
            end
            i += 1
          end
          out << [first_ts, n.positive? ? sum / n : nil]
        end
        out
      end

      def round4(value)
        (value.to_f * 10_000).round / 10_000.0
      end

      def mean(values)
        return 0.0 if values.empty?

        values.sum.to_f / values.size
      end

      # Describes a series: first, last, min, max, avg and a trend. The trend
      # compares the average of the first third of the window with the average
      # of the last third: "rising" or "falling" once they differ by at least
      # TREND_THRESHOLD_PCT percent, "flat" otherwise, "unknown" without any
      # value. A metric that leaves zero is reported as rising without a change
      # percent.
      def summarize(values)
        out = { trend: 'unknown' }
        return out if values.empty?

        out[:first] = round4(values.first)
        out[:last] = round4(values.last)
        out[:min] = round4(values.min)
        out[:max] = round4(values.max)
        out[:avg] = round4(mean(values))

        k = values.size / 3
        first_mean = values.first
        last_mean = values.last
        if k.positive?
          first_mean = mean(values[0, k])
          last_mean = mean(values[values.size - k, k])
        end
        if first_mean.zero? && last_mean.zero?
          out[:change_percent] = 0.0
          out[:trend] = 'flat'
        elsif first_mean.zero?
          out[:change_percent] = nil
          out[:trend] = 'rising'
          out[:note] = ZERO_START_NOTE
        else
          change = (last_mean - first_mean) / first_mean.abs * 100
          out[:change_percent] = round4(change)
          out[:trend] = if change >= TREND_THRESHOLD_PCT
                          'rising'
                        elsif change <= -TREND_THRESHOLD_PCT
                          'falling'
                        else
                          'flat'
                        end
        end
        out
      end

      # Most changed first; a metric rising from zero counts as a 100% change.
      def sort_key(summary)
        change = summary[:change_percent]
        return change.abs if change.is_a?(Numeric)

        summary[:trend] == 'rising' ? 100.0 : 0.0
      end

      # Numeric tool argument: a number or a numeric string (JSON from the
      # model); nil when absent or not numeric.
      def number_arg(value)
        case value
        when Numeric then value.to_f
        when String then value.strip.match?(/\A-?\d+(\.\d+)?([eE][-+]?\d+)?\z/) ? value.to_f : nil
        end
      end

      # Resolves the requested window (minutes) against the retention.
      def window_minutes(last_minutes, interval)
        retention_min = interval * CAPACITY / 60.0
        window = DEFAULT_WINDOW_MIN
        requested = number_arg(last_minutes)
        window = requested if requested && requested.positive?
        window = MAX_WINDOW_MIN if window > MAX_WINDOW_MIN
        window = retention_min if window > retention_min
        window
      end

      def points_json(points)
        points.map { |ts, value| [ts, value.nil? ? nil : round4(value)] }
      end

      # Warns while the buffer still starts at the agent's mount: booting the
      # app, loading code and warming caches dominate the first minutes.
      def young_history_note(samples, now)
        return '' if samples.empty?

        age = (now - samples.first.ts) / 1000.0
        return '' if age >= YOUNG_SECONDS

        format(YOUNG_NOTE, age)
      end

      def base_fields(interval)
        {
          sampling_interval_seconds: interval,
          retention_minutes: round4(interval * CAPACITY / 60.0)
        }
      end

      # ─── Tools ────────────────────────────────────────────────────────────────

      # get_metric_history: time series of one metric. +args+ carries the
      # symbol-keyed tool arguments (metric, last_minutes, max_points).
      def history(args)
        ensure_started
        name = args[:metric].to_s.strip
        return { error: "metric is required; one of: #{metric_names}" } if name.empty?

        defn = find(name)
        return { error: "unknown metric \"#{name}\"; one of: #{metric_names}" } unless defn

        samples, interval = snapshot
        base = {
          metric: defn.name,
          kind: defn.kind,
          unit: defn.unit,
          description: defn.desc,
          window_minutes: window_minutes(args[:last_minutes], interval)
        }.merge(base_fields(interval))
        base[:total_samples] = samples.size

        if interval.zero?
          base[:error] = DISABLED_ERROR
          return base
        end

        if samples.empty?
          base[:message] = NO_SAMPLES_MESSAGE
          base[:sample_count] = 0
          base[:points] = []
          base[:summary] = summarize([])
          return base
        end

        now = clock.call
        cutoff = now - (base[:window_minutes] * 60_000).to_i
        points = window_of(series_of(defn, samples), cutoff)
        values = values_of(points)
        max_points = DEFAULT_POINTS
        requested = number_arg(args[:max_points])
        max_points = [requested, MAX_POINTS].min.to_i if requested && requested >= 1

        base[:sample_count] = points.size
        base[:latest_sample_age_seconds] = round4((now - samples.last.ts) / 1000.0)
        base[:points] = points_json(downsample(points, max_points))
        base[:summary] = summarize(values)

        available = samples.any? { |sample| defn.present.call(sample) }
        base[:available] = available
        notes = []
        if !available
          base[:message] = "#{defn.name} is not available on this platform or runtime"
        elsif values.empty?
          notes << "no value in the window: #{defn.desc}"
        elsif values.size < 3
          notes << format(FEW_SAMPLES_NOTE, values.size)
        end
        young = young_history_note(samples, now)
        notes << young unless young.empty?
        base[:note] = notes.join('; ') unless notes.empty?
        base
      end

      # get_metric_trends: every metric over a window, most changed first.
      def trends(args)
        ensure_started
        samples, interval = snapshot
        window = window_minutes(args[:last_minutes], interval)
        out = { window_minutes: window }.merge(base_fields(interval))
        out[:total_samples] = samples.size
        out[:trend_threshold_percent] = TREND_THRESHOLD_PCT
        out[:trends] = []

        if interval.zero?
          out[:error] = DISABLED_ERROR
          return out
        end

        if samples.empty?
          out[:message] = NO_SAMPLES_MESSAGE
          out[:sample_count] = 0
          return out
        end

        now = clock.call
        cutoff = now - (out[:window_minutes] * 60_000).to_i
        in_window = samples.count { |sample| sample.ts >= cutoff }
        out[:sample_count] = in_window
        out[:latest_sample_age_seconds] = round4((now - samples.last.ts) / 1000.0)

        rows = []
        unavailable = []
        DEFS.each do |defn|
          available = samples.any? { |sample| defn.present.call(sample) }
          unless available
            unavailable << defn.name
            next
          end

          values = values_of(window_of(series_of(defn, samples), cutoff))
          summary = summarize(values)
          row = { metric: defn.name, kind: defn.kind, unit: defn.unit, description: defn.desc }
          row[:current] = round4(values.last) unless values.empty?
          %i[first last min max avg change_percent trend note].each do |key|
            row[key] = summary[key] if summary.key?(key)
          end
          rows << [sort_key(summary), defn.name, row]
        end
        rows.sort_by! { |key, name, _row| [-key, name] }
        out[:trends] = rows.map { |_key, _name, row| row }
        out[:unavailable_metrics] = unavailable unless unavailable.empty?

        notes = []
        notes << format(FEW_SAMPLES_NOTE, in_window) if in_window < 3
        young = young_history_note(samples, now)
        notes << young unless young.empty?
        out[:note] = notes.join('; ') unless notes.empty?
        out
      end
    end
  end

  register_tool('get_metric_history',
                "Time series of one process metric sampled by the agent's flight recorder every " \
                'DEBUG_AGENT_METRICS_INTERVAL_SECONDS (default 10 s, up to 2 h kept): ' \
                "#{MetricHistory.metric_names}. Returns points (oldest first, averaged when there are more " \
                'than max_points) and a summary with a trend: rising/falling when the last third of the ' \
                'window differs from the first third by 10% or more. Use it to answer "is it growing", ' \
                '"when did it start" and "is it getting worse"; start with get_metric_trends to see which metric changed',
                metric: { type: 'string', description: "Metric name: #{MetricHistory.metric_names}" },
                last_minutes: { type: 'number', description: 'Window ending now, in minutes (default 10, capped at the retention)', required: false },
                max_points: { type: 'integer', description: 'Max points returned; older points are averaged into buckets (default 60, max 300)', required: false }) do |**args|
    MetricHistory.history(args)
  end

  register_tool('get_metric_trends',
                'Trends of every sampled process metric over a window: current, min, max, average, change ' \
                'percent and trend (rising/falling at 10%, flat), most changed first. One call shows what is ' \
                'abnormal before drilling in with get_metric_history. Trends need a few minutes of samples ' \
                'after the agent was mounted',
                last_minutes: { type: 'number', description: 'Window ending now, in minutes (default 10, capped at the retention)', required: false }) do |**args|
    MetricHistory.trends(args)
  end
end

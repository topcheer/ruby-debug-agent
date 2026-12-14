require 'objspace'
require 'thread'

module DebugAgent
  GC_COOLDOWN_SECONDS = 10.0
  @gc_cooldown_lock = Mutex.new
  @gc_last_triggered_at = {}

  class << self
    # Enforce a per-tool cooldown on forced GC calls so repeated invocations
    # cannot stall the host process with back-to-back STW pauses.
    def check_gc_cooldown(tool_key)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @gc_cooldown_lock.synchronize do
        last = @gc_last_triggered_at[tool_key]
        if last && (now - last) < GC_COOLDOWN_SECONDS
          remaining = (GC_COOLDOWN_SECONDS - (now - last)).ceil
          return "GC cooldown active: wait #{remaining}s before triggering again"
        end
        @gc_last_triggered_at[tool_key] = now
        nil
      end
    end

    def reset_gc_cooldowns
      @gc_cooldown_lock.synchronize { @gc_last_triggered_at.clear }
    end
  end

  # get_gc_stats lives in inspectors/gc.rb (the richer definition); this file
  # used to register a second, shadowed one that was never reachable.
  register_tool('get_memory_summary', 'Get process memory usage: RSS, object counts') do
    out, _err = ToolTimeout.run_subprocess(['ps', '-o', 'rss=', '-p', Process.pid.to_s], timeout: 5.0)
    rss = out.to_i / 1024.0
    counts = ObjectSpace.count_objects
    top_types = counts.sort_by { |_, v| -v }.first(15).to_h
    {
      rss_mb: rss.round(2),
      total_objects: counts.values.sum,
      top_object_types: top_types,
      live_strings: counts[:T_STRING] || 0,
      live_arrays: counts[:T_ARRAY] || 0,
      live_hashes: counts[:T_HASH] || 0
    }
  end

  register_tool('trigger_gc', 'Trigger GC and show before/after comparison', mutating: true) do
    if (cooldown_err = check_gc_cooldown(:trigger_gc))
      next { error: cooldown_err }
    end

    before = ObjectSpace.count_objects.values.sum
    GC.start
    after = ObjectSpace.count_objects.values.sum
    {
      objects_before: before,
      objects_after: after,
      freed: before - after,
      gc_count: GC.stat[:count]
    }
  end

  MAX_SUMMARIZED_THREADS = 100

  register_tool('get_thread_summary', 'Get thread count and list (up to 100 threads, with state counts)') do
    threads = Thread.list
    listed = threads.first(MAX_SUMMARIZED_THREADS)

    {
      total_threads: threads.size,
      threads: listed.map do |t|
        {
          name: (t.name || t.to_s),
          id: (t.respond_to?(:native_thread_id) ? t.native_thread_id : t.object_id),
          state: t.status,
          daemon: nil, # Ruby has no daemon threads
          alive: t.alive?,
          status: t.status
        }
      end,
      threads_truncated: threads.size - listed.size,
      thread_states: threads.map(&:status).tally,
      daemon_threads: nil,
      peak_threads: nil
    }
  end

  register_tool('get_runtime_info', 'Get Ruby runtime info: version, platform, PID') do
    {
      ruby_version: RUBY_VERSION,
      ruby_engine: RUBY_ENGINE,
      platform: RUBY_PLATFORM,
      pid: Process.pid,
      process_name: $0,
      load_path_count: $LOAD_PATH.size
    }
  rescue
    {
      ruby_version: RUBY_VERSION,
      ruby_engine: RUBY_ENGINE,
      platform: RUBY_PLATFORM,
      pid: Process.pid
    }
  end

  MAX_ALLOCATION_WINDOW_SECONDS = 30
  MAX_ALLOCATION_TOP_N = 200
  ALLOCATION_TRACING_NOTE = 'Allocation tracing slows every allocation down while it is on; ' \
                            'it runs for the length of the window only and is switched off afterwards.'.freeze

  # Live objects by class, from one walk of the heap.
  def self.live_objects_by_class
    counts = Hash.new(0)
    ObjectSpace.each_object do |obj|
      begin
        klass = obj.class
        counts[(klass.name || klass.to_s)] += 1
      rescue StandardError
        nil
      end
    end
    counts
  end

  # Live objects by slot type (ObjectSpace.count_objects without TOTAL and FREE).
  def self.live_object_count
    counts = ObjectSpace.count_objects
    counts.reject { |k, _| k == :TOTAL || k == :FREE }.values.sum
  end

  # Allocation sites of the objects that carry one (only objects allocated while
  # tracing was on do), aggregated by file, line, class and method. The VM's
  # own allocations (<internal:gc> and the like) and everything under the
  # agent's lib/ are left out: a result must not list allocations the agent
  # itself made. Returns [sites, number of distinct sites left out].
  def self.allocation_sites(limit)
    agent_lib = File.expand_path('../..', __dir__)
    sites = Hash.new(0)
    excluded = {}
    ObjectSpace.each_object do |obj|
      begin
        file = ObjectSpace.allocation_sourcefile(obj)
        next if file.nil?

        if file.start_with?('<internal:') || file.start_with?(agent_lib)
          line = ObjectSpace.allocation_sourceline(obj)
          excluded[[file, line]] = true
          next
        end

        line = ObjectSpace.allocation_sourceline(obj)
        # allocation_class_path names the class whose method allocated, not the
        # allocated object's class: report the object's class and the method.
        klass = obj.class.name
        method = ObjectSpace.allocation_method_id(obj)
        sites[[file, line, klass, method]] += 1
      rescue StandardError
        nil
      end
    end
    top = sites.sort_by { |_, count| -count }.first(limit).map do |(file, line, klass, method), count|
      { file: file, line: line, class: klass, method: method&.to_s, count: count }
    end
    [top, excluded.size]
  end

  register_tool('get_object_allocations',
                'Measure object allocation over a window (window_seconds, 1-30): objects allocated during it, ' \
                'how the live count per class moved, and, with trace_sites, where they were allocated',
                window_seconds: { type: 'integer', description: 'Sampling window in seconds (1 to 30, default 5)', required: false },
                top_n: { type: 'integer', description: 'Classes and sites to return (1 to 200, default 20)', required: false },
                trace_sites: { type: 'boolean', description: 'Trace allocation sites during the window (slows allocation down for the window only)', required: false },
                timeout_seconds: 60) do |window_seconds: 5, top_n: 20, trace_sites: false|
    window = ToolTimeout.clamp_int(window_seconds, 1, MAX_ALLOCATION_WINDOW_SECONDS, 5)
    limit = ToolTimeout.clamp_int(top_n, 1, MAX_ALLOCATION_TOP_N, 20)

    before_allocated = GC.stat[:total_allocated_objects]
    before_classes = live_objects_by_class

    tracing_started = false
    if trace_sites == true && defined?(::ObjectSpace) && ObjectSpace.respond_to?(:trace_object_allocations_start)
      begin
        ObjectSpace.trace_object_allocations_start
        tracing_started = true
      rescue StandardError
        tracing_started = false
      end
    end

    ToolTimeout.cooperative_sleep(window)

    # Off right after the window and BEFORE the runtime counters and the heap
    # walks below: nothing the tool itself allocates may be traced, otherwise the
    # tool's own GC.stat hash would be the only "hot site" on a quiet process.
    sites = nil
    excluded_sites = nil
    if tracing_started
      begin
        ObjectSpace.trace_object_allocations_stop
      rescue StandardError
        nil
      end
      sites, excluded_sites = allocation_sites(limit)
    end

    after_allocated = GC.stat[:total_allocated_objects]
    after_classes = live_objects_by_class
    after_live = live_object_count

    top_classes = after_classes.sort_by { |name, count| -(count - before_classes[name]) }
                               .first(limit)
                               .map { |name, count| { class: name, count: count, count_delta: count - before_classes[name] } }

    counts = ObjectSpace.count_objects
    {
      total_allocated_objects: after_allocated,
      allocated_delta: after_allocated - before_allocated,
      live_objects: after_live,
      top_classes: top_classes,
      top_sites: sites,
      agent_sites_excluded: excluded_sites,
      window_seconds: window,
      tracing_enabled: tracing_started,
      message: nil,
      # The keys the tool always answered (K4).
      total_objects: counts.values.sum,
      by_type: counts.sort_by { |_, v| -v }.first(20).map { |k, v| { type: k, count: v } },
      engine: RUBY_ENGINE,
      ruby_version: RUBY_VERSION,
      tracing_overhead_note: ALLOCATION_TRACING_NOTE,
      slot_estimate_bytes: (GC::INTERNAL_CONSTANTS[:RVALUE_SIZE] || GC::INTERNAL_CONSTANTS[:BASE_SLOT_SIZE])
    }
  rescue => e
    { error: e.message }
  end
end

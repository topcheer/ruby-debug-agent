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

  register_tool('get_thread_summary', 'Get thread count and list') do
    threads = Thread.list
    {
      total_threads: threads.size,
      threads: threads.map do |t|
        { name: t.to_s, alive: t.alive?, status: t.status }
      end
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

  register_tool('get_object_allocations',
                'Get top memory allocation sites using ObjectSpace tracing') do
    # Snapshot current allocation statistics
    stats = ObjectSpace.count_objects
    {
      total_objects: stats.values.sum,
      by_type: stats.sort_by { |_, v| -v }.first(20).map { |k, v| { type: k, count: v } }
    }
  end
end

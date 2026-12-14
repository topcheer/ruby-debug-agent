require 'objspace'

module DebugAgent
  register_tool('get_gc_stats',
                'Get detailed GC statistics: collections by generation, pause time, heap size, slots, ' \
                'allocated and freed objects (the raw GC.stat figures are included)') do
    stats = GC.stat
    # heap_length was renamed to heap_allocated_pages on Ruby 3.x; stay nil-safe.
    pages = stats[:heap_length] || stats[:heap_allocated_pages] || 0
    slot_size = (GC::INTERNAL_CONSTANTS[:RVALUE_SIZE] || GC::INTERNAL_CONSTANTS[:BASE_SLOT_SIZE])
    # GC.stat[:time] (ms spent in GC) exists from Ruby 3.1 on.
    pause_ms = stats[:time] ? stats[:time].to_f : nil

    {
      # The contract's common keys (M8). last_gc is null: Ruby reports no time of
      # the last collection.
      collection_count: stats[:count],
      generation_counts: {
        young: stats[:minor_gc_count],
        old: stats[:major_gc_count],
        major: stats[:major_gc_count]
      },
      pause_total_ms: pause_ms,
      heap_size_bytes: pages * 512 * slot_size,
      last_gc: nil,
      error: nil,
      slot_size_bytes: slot_size,
      message: nil,
      # The sixteen figures the tool always answered (K4).
      count: stats[:count],
      major_gc_count: stats[:major_gc_count],
      minor_gc_count: stats[:minor_gc_count],
      total_allocated_objects: stats[:total_allocated_objects],
      total_freed_objects: stats[:total_freed_objects],
      heap_allocation_pages: stats[:heap_length] || stats[:heap_allocated_pages],
      heap_eden_pages: stats[:heap_eden_pages],
      heap_tomb_pages: stats[:heap_tomb_pages],
      total_slots: pages * 512,
      live_slots: stats[:heap_live_slots],
      free_slots: stats[:heap_free_slots],
      old_objects: stats[:old_objects],
      old_objects_limit: stats[:old_objects_limit],
      malloc_increase_bytes: stats[:malloc_increase_bytes],
      malloc_increase_bytes_limit: stats[:malloc_increase_bytes_limit],
      engine: RUBY_ENGINE,
      ruby_version: RUBY_VERSION
    }
  rescue => e
    { error: e.message }
  end

  register_tool('get_gc_profiler',
                'Get GC::Profiler data if profiling is enabled (GC timing details)') do
    if defined?(GC::Profiler)
      raw_data = GC::Profiler.raw_data
      total_time = GC::Profiler.total_time
      if raw_data && !raw_data.empty?
        {
          enabled: true,
          total_gc_time_seconds: total_time.round(6),
          gc_count: raw_data.size,
          entries: raw_data.map do |entry|
            {
              gc_time: entry[:GC_TIME]&.round(6),
              gc_invoke_time: entry[:GC_INVOKE_TIME]&.round(6),
              heap_use_pages: entry[:HEAP_USE_PAGES],
              heap_live_objects: entry[:HEAP_LIVE_OBJECTS],
              heap_free_objects: entry[:HEAP_FREE_OBJECTS],
              heap_total_objects: entry[:HEAP_TOTAL_OBJECTS],
              gc_mark_time: entry[:GC_MARK_TIME]&.round(6),
              gc_sweep_time: entry[:GC_SWEEP_TIME]&.round(6)
            }
          end
        }
      else
        {
          enabled: true,
          message: 'GC::Profiler is available but has no data. Call GC::Profiler.enable to start collecting.',
          total_gc_time_seconds: 0
        }
      end
    else
      { enabled: false, message: 'GC::Profiler is not available on this Ruby implementation' }
    end
  rescue => e
    { error: e.message }
  end

  register_tool('get_gc_profiler_detail',
                'Get GC::Profiler raw data with computed stats: total time, count, ' \
                'min/avg/max GC time, total mark and sweep time, per-GC entries') do
    unless defined?(GC::Profiler)
      next { enabled: false, message: 'GC::Profiler is not available on this Ruby implementation' }
    end

    raw_data = GC::Profiler.raw_data
    total_time = GC::Profiler.total_time

    if raw_data.nil? || raw_data.empty?
      next {
        enabled: true,
        total_gc_time_seconds: 0,
        gc_count: 0,
        message: 'GC::Profiler has no data. Call GC::Profiler.enable to start collecting.'
      }
    end

    gc_times = raw_data.map { |e| e[:GC_TIME].to_f }
    mark_times = raw_data.map { |e| e[:GC_MARK_TIME].to_f }
    sweep_times = raw_data.map { |e| e[:GC_SWEEP_TIME].to_f }
    avg = gc_times.sum / gc_times.size

    {
      enabled: true,
      total_gc_time_seconds: total_time.round(6),
      gc_count: raw_data.size,
      gc_time_stats_ms: {
        min: (gc_times.min * 1000).round(3),
        avg: (avg * 1000).round(3),
        max: (gc_times.max * 1000).round(3)
      },
      total_mark_time_seconds: mark_times.sum.round(6),
      total_sweep_time_seconds: sweep_times.sum.round(6),
      entries: raw_data.map.with_index do |entry, i|
        {
          index: i,
          gc_time_ms: (entry[:GC_TIME].to_f * 1000).round(3),
          gc_invoke_time: entry[:GC_INVOKE_TIME]&.round(6),
          heap_use_pages: entry[:HEAP_USE_PAGES],
          heap_live_objects: entry[:HEAP_LIVE_OBJECTS],
          heap_free_objects: entry[:HEAP_FREE_OBJECTS],
          heap_total_objects: entry[:HEAP_TOTAL_OBJECTS],
          gc_mark_time_ms: (entry[:GC_MARK_TIME].to_f * 1000).round(3),
          gc_sweep_time_ms: (entry[:GC_SWEEP_TIME].to_f * 1000).round(3)
        }
      end
    }
  rescue => e
    { error: e.message }
  end

  mutating_tool('force_gc',
               'Trigger a full garbage collection (GC.start with full_mark) and show before/after comparison') do
    if (cooldown_err = check_gc_cooldown(:force_gc))
      next { error: cooldown_err }
    end

    before_stats = GC.stat
    before_objects = ObjectSpace.count_objects.values.sum

    GC.start(full_mark: true)
    GC.start(full_mark: true)  # Second call to compact and finalize

    after_stats = GC.stat
    after_objects = ObjectSpace.count_objects.values.sum

    {
      triggered: true,
      objects_before: before_objects,
      objects_after: after_objects,
      freed_objects: before_objects - after_objects,
      gc_count_before: before_stats[:count],
      gc_count_after: after_stats[:count],
      live_slots_before: before_stats[:heap_live_slots],
      live_slots_after: after_stats[:heap_live_slots],
      freed_slots: before_stats[:heap_live_slots] - after_stats[:heap_live_slots]
    }
  rescue => e
    { error: e.message }
  end
end

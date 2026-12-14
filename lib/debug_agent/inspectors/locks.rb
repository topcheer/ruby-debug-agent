require 'thread'
require 'time'

module DebugAgent
  # Track registered Mutexes for lock contention and deadlock analysis.
  #
  #   DebugAgent.register_mutex(:order_lock, Mutex.new)
  @registered_mutexes = {}
  @lock_stats = {}
  @lock_meta_lock = Mutex.new
  # Wait graph facts written by the synchronize wrapper (M8 detect_deadlock):
  # who waits for which registered mutex since when, and who holds it.
  @lock_waits = {}
  @lock_holders = {}

  SENSITIVE_LOCK_ERRORS = []

  class << self
    attr_reader :registered_mutexes, :lock_stats

    def register_mutex(name, mutex)
      mutex_name = name.to_s
      @registered_mutexes[mutex_name] = mutex

      @lock_meta_lock.synchronize do
        @lock_stats[mutex_name] ||= {
          acquire_count: 0,
          contention_count: 0,
          total_wait_ns: 0,
          total_hold_ns: 0,
          last_acquired_at: nil,
          last_released_at: nil,
          max_wait_ns: 0,
          max_hold_ns: 0
        }
        @lock_waits[mutex_name] ||= []
        @lock_holders[mutex_name] ||= nil
      end

      # Wrap the mutex's synchronize method to track timing.
      # This only affects this specific mutex instance.
      wrap_mutex_for_tracking(mutex, mutex_name) if mutex.respond_to?(:synchronize)

      mutex
    end

    def record_lock_acquire(mutex_name, wait_ns)
      @lock_meta_lock.synchronize do
        s = @lock_stats[mutex_name]
        return unless s
        s[:acquire_count] += 1
        s[:contention_count] += 1 if wait_ns > 1_000_000 # > 1ms is contention
        s[:total_wait_ns] += wait_ns
        s[:max_wait_ns] = wait_ns if wait_ns > s[:max_wait_ns]
        s[:last_acquired_at] = Time.now.iso8601
      end
    end

    def record_lock_release(mutex_name, hold_ns)
      @lock_meta_lock.synchronize do
        s = @lock_stats[mutex_name]
        return unless s
        s[:total_hold_ns] += hold_ns
        s[:max_hold_ns] = hold_ns if hold_ns > s[:max_hold_ns]
        s[:last_released_at] = Time.now.iso8601
      end
    end

    # Written down by the wrapper right before the real synchronize blocks;
    # the returned entry is removed once the lock is held (or the call raised).
    def record_lock_wait(mutex_name)
      entry = [Thread.current, Process.clock_gettime(Process::CLOCK_MONOTONIC)]
      @lock_meta_lock.synchronize do
        (@lock_waits[mutex_name] ||= []) << entry
      end
      entry
    end

    def clear_lock_wait(mutex_name, entry)
      @lock_meta_lock.synchronize do
        (@lock_waits[mutex_name] || []).delete(entry)
      end
    end

    def record_lock_holder(mutex_name, thread)
      @lock_meta_lock.synchronize { @lock_holders[mutex_name] = thread }
    end

    def clear_lock_holder(mutex_name, thread)
      @lock_meta_lock.synchronize do
        @lock_holders[mutex_name] = nil if @lock_holders[mutex_name].equal?(thread)
      end
    end

    # => [{ thread:, lock:, owner: (Thread | nil), wait_ms:, mutex: }]
    # One entry per thread waiting for a registered mutex right now. The owner
    # is the holder the wrapper recorded, else the thread that owns the mutex
    # according to Thread#owned_mutexes.
    def lock_wait_edges
      waits = nil
      holders = nil
      @lock_meta_lock.synchronize do
        waits = @lock_waits.map { |name, entries| [name, entries.dup] }.to_h
        holders = @lock_holders.dup
      end

      waits.flat_map do |mutex_name, entries|
        mutex = @registered_mutexes[mutex_name]
        entries.map do |thread, since|
          owner = holders[mutex_name]
          owner = mutex_owner_thread(mutex) if owner.nil? && mutex
          {
            thread: thread,
            lock: mutex_name,
            owner: owner,
            wait_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - since) * 1000.0).round(2),
            mutex: mutex
          }
        end
      end
    end

    # => { thread => [mutex name, ...] } for every lock the wrapper or
    # Thread#owned_mutexes knows a thread holds.
    def lock_holders_by_thread
      holders = @lock_meta_lock.synchronize { @lock_holders.dup }
      result = Hash.new { |h, k| h[k] = [] }
      holders.each { |name, thread| result[thread] << name if thread }
      if Thread.instance_methods.include?(:owned_mutexes)
        Thread.list.each do |t|
          owned = begin
            t.owned_mutexes
          rescue StandardError
            []
          end
          owned.each do |m|
            name = @registered_mutexes.find { |_, registered| registered.equal?(m) }&.first
            if name
              result[t] << name
            else
              result[t] << "unregistered:#{m.object_id}"
            end
          end
        end
      end
      result
    end

    def mutex_owner_thread(mutex)
      return nil unless Thread.instance_methods.include?(:owned_mutexes)

      Thread.list.find do |t|
        begin
          t.owned_mutexes.include?(mutex)
        rescue StandardError
          false
        end
      end
    end

    # Test and diagnostic helpers: a copy of the wait facts.
    def lock_waits_for_test
      @lock_meta_lock.synchronize do
        @lock_waits.transform_values { |entries| entries.map { |thread, since| [thread, since] } }
      end
    end

    def clear_lock_waits_for_test
      @lock_meta_lock.synchronize do
        @lock_waits.each_value(&:clear)
        @lock_holders.each_key { |name| @lock_holders[name] = nil }
      end
    end

    private

    def wrap_mutex_for_tracking(mutex, name)
      return if mutex.singleton_class.method_defined?(:__debug_agent_tracked?)

      original_sync = mutex.method(:synchronize)

      mutex.define_singleton_method(:__debug_agent_tracked?) { true }

      mutex.define_singleton_method(:synchronize) do |&block|
        wait_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        # The fact detect_deadlock reads: this thread waits for +name+ from now
        # until the real call returns with the lock held.
        wait_entry = DebugAgent.record_lock_wait(name)
        acquired = false
        begin
          original_sync.call do
            acquired_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            wait_ns = ((acquired_at - wait_start) * 1_000_000_000).to_i
            DebugAgent.clear_lock_wait(name, wait_entry)
            DebugAgent.record_lock_acquire(name, wait_ns)
            DebugAgent.record_lock_holder(name, Thread.current)
            acquired = true
            hold_start = acquired_at
            begin
              block.call
            ensure
              hold_ns = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - hold_start) * 1_000_000_000).to_i
              DebugAgent.record_lock_release(name, hold_ns)
              DebugAgent.clear_lock_holder(name, Thread.current)
            end
          end
        ensure
          # Still registered when the lock was never obtained (an exception or
          # the thread was killed while waiting).
          DebugAgent.clear_lock_wait(name, wait_entry)
        end
      end
    end
  end

  register_tool('get_lock_contention',
                'Analyze Mutex contention: list registered mutexes with lock/hold ' \
                'timing, contention count, and threads currently blocked on mutex ' \
                'operations') do
    # Scan all threads for backtraces indicating mutex blocking
    blocked_threads = []
    Thread.list.each do |t|
      next unless t.alive? && t.status == 'sleep'
      bt = begin
        t.backtrace || []
      rescue
        []
      end
      next if bt.empty?

      mutex_frame = bt.find { |line| line =~ /mutex|synchronize|lock|Monitor|ConditionVariable/i }
      next unless mutex_frame

      blocked_threads << {
        thread_object_id: t.object_id,
        thread_name: (t.name rescue nil),
        status: t.status,
        blocking_location: mutex_frame,
        backtrace_top: bt.first(5)
      }
    end

    if registered_mutexes.empty?
      next {
        registered_mutex_count: 0,
        mutexes: [],
        blocked_threads_count: blocked_threads.size,
        blocked_threads: blocked_threads.first(50),
        message: 'No mutexes registered. Call DebugAgent.register_mutex(:name, mutex) to track lock contention.'
      }
    end

    mutexes = registered_mutexes.map do |name, mutex|
      stats = lock_stats[name] || {}
      {
        name: name,
        object_id: mutex.object_id,
        class: mutex.class.name,
        tracked: mutex.singleton_class.method_defined?(:__debug_agent_tracked?),
        locked: (mutex.locked? if mutex.respond_to?(:locked?)),
        acquire_count: stats[:acquire_count] || 0,
        contention_count: stats[:contention_count] || 0,
        total_wait_ms: ((stats[:total_wait_ns] || 0) / 1_000_000.0).round(2),
        avg_wait_ms: stats[:acquire_count].to_i.positive? ?
                       ((stats[:total_wait_ns] || 0) / stats[:acquire_count] / 1_000_000.0).round(2) : 0.0,
        max_wait_ms: ((stats[:max_wait_ns] || 0) / 1_000_000.0).round(2),
        total_hold_ms: ((stats[:total_hold_ns] || 0) / 1_000_000.0).round(2),
        avg_hold_ms: stats[:acquire_count].to_i.positive? ?
                       ((stats[:total_hold_ns] || 0) / stats[:acquire_count] / 1_000_000.0).round(2) : 0.0,
        max_hold_ms: ((stats[:max_hold_ns] || 0) / 1_000_000.0).round(2),
        last_acquired_at: stats[:last_acquired_at],
        last_released_at: stats[:last_released_at]
      }
    end

    {
      registered_mutex_count: registered_mutexes.size,
      mutexes: mutexes,
      blocked_threads_count: blocked_threads.size,
      blocked_threads: blocked_threads.first(50),
      analysis: if blocked_threads.any?
                  'Threads detected blocking on mutexes — possible contention'
                else
                  'No threads currently blocking on mutexes'
                end
    }
  rescue => e
    { error: e.message }
  end

  # M8 step 3: the sampled estimate of the GVL wait. Every GVL_SAMPLE_INTERVAL_MS
  # the thread that measures looks at Thread.list: a thread whose status is
  # "run" while another thread runs is runnable and waiting for the GVL. The
  # ratio is (runnable threads other than the running one) over (those plus the
  # running one), averaged over the samples: the share of runnable-thread time
  # spent waiting for the GVL. An estimate: a thread that became runnable
  # between two samples is not seen, one that got the GVL in between is counted
  # as waiting.
  GVL_SAMPLE_INTERVAL_MS = 10
  MAX_GVL_SAMPLE_SECONDS = 30
  GVL_MEASURE_NOTE = 'sampled estimate: every 10 ms the threads with status "run" other than the running one ' \
                     'are counted as waiting for the GVL; gvl_wait_ratio is their share of runnable-thread time ' \
                     'over the window, per_thread the share per thread'.freeze

  def self.sample_gvl_wait(window_seconds, since)
    me = Thread.current
    interval = GVL_SAMPLE_INTERVAL_MS / 1000.0
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + window_seconds
    ctx = ToolTimeout.current_context
    samples = 0
    waiting = 0
    runnable_total = 0
    seen = {}

    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      break if ctx&.cancelled?

      runnable = Thread.list.select { |t| !t.equal?(me) && t.alive? && t.status == 'run' }
      samples += 1
      runnable.each do |t|
        seen[t] ||= { thread_id: t.object_id, thread_name: (t.name rescue nil), runnable_samples: 0 }
        seen[t][:runnable_samples] += 1
      end
      waiting += runnable.size
      runnable_total += runnable.size + 1
      sleep(interval)
    end

    ratio = runnable_total.zero? ? 0.0 : (waiting.to_f / runnable_total).round(4)
    {
      gvl_wait_ratio: samples.zero? ? nil : ratio,
      sample_count: samples,
      sample_interval_ms: GVL_SAMPLE_INTERVAL_MS,
      window_seconds: window_seconds,
      since: since,
      sampled: samples.positive?,
      per_thread: seen.values.map do |h|
        h.merge(samples: samples, gvl_wait_ratio: samples.zero? ? nil : (h[:runnable_samples].to_f / samples).round(4))
      end.sort_by { |h| -(h[:gvl_wait_ratio] || 0) },
      measure: GVL_MEASURE_NOTE,
      message: nil
    }
  end

  register_tool('get_gvl_stats',
                'Global VM Lock (GVL) stats: over a window (duration_seconds, 1-30, default 5) a sampled estimate ' \
                'of the share of time runnable threads waited for the GVL (every 10 ms), plus thread counts, ' \
                'VM counters, GC figures and CPU clocks',
                duration_seconds: { type: 'integer', description: 'Sampling window in seconds (1 to 30, default 5)', required: false },
                timeout_seconds: 35) do |duration_seconds: 5|
    window = ToolTimeout.clamp_int(duration_seconds, 1, MAX_GVL_SAMPLE_SECONDS, 5)
    since = Time.now.utc.iso8601

    stats = {
      ruby_version: RUBY_VERSION,
      platform: RUBY_PLATFORM,
      thread_count: Thread.list.size,
      alive_threads: Thread.list.count(&:alive?),
      sleeping_threads: Thread.list.count { |t| t.status == 'sleep' }
    }

    # RubyVM.stat (available in MRI Ruby, provides VM-level counters)
    begin
      if RubyVM.respond_to?(:stat)
        vm_stat = RubyVM.stat
        stats[:vm_stats] = vm_stat.select { |k, _|
          %i[instruction_sequence_count constant_cache_count constant_cache_invalidations_count
             global_method_state global_constant_count].include?(k)
        }
        stats[:vm_stat_total_keys] = vm_stat.size
      end
    rescue
      nil
    end

    # GC::Profiler data (must be explicitly enabled)
    if defined?(GC::Profiler)
      stats[:gc_profiler_enabled] = GC::Profiler.enabled?
      if GC::Profiler.enabled?
        begin
          stats[:gc_total_time_ms] = (GC::Profiler.total_time * 1000).round(2)
        rescue
          nil
        end
      end
    end

    # GC.stat — always available in MRI, useful GVL-adjacent metrics
    if GC.respond_to?(:stat)
      gc = GC.stat
      stats[:gc_stat] = {
        count: gc[:count],
        major_gc_count: gc[:major_gc_count],
        minor_gc_count: gc[:minor_gc_count],
        total_allocated_objects: gc[:total_allocated_objects],
        heap_live_slots: gc[:heap_live_slots],
        heap_free_slots: gc[:heap_free_slots],
        heap_allocated_pages: gc[:heap_allocated_pages],
        heap_eden_pages: gc[:heap_eden_pages],
        heap_tomb_pages: gc[:heap_tomb_pages]
      }
    end

    # Process CPU time as GVL contention proxy
    begin
      stats[:process_cpu_time_ns] = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
      stats[:thread_cpu_time_ns] = Process.clock_gettime(Process::CLOCK_THREAD_CPUTIME_ID)
      stats[:monotonic_ns] = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    rescue
      nil
    end

    # Check for pending interrupts (Thread.pending_interrupt?)
    pending = Thread.list.select do |t|
      begin
        t.pending_interrupt?
      rescue
        false
      end
    end
    stats[:threads_with_pending_interrupts] = pending.size
    stats[:pending_interrupt_threads] = pending.map do |t|
      { object_id: t.object_id, name: (t.name rescue nil), status: t.status }
    end

    # Thread backtrace depth as a rough GVL pressure indicator
    total_bt_depth = Thread.list.sum do |t|
      begin
        (t.backtrace || []).size
      rescue
        0
      end
    end
    stats[:total_backtrace_depth] = total_bt_depth
    stats[:avg_backtrace_depth] = Thread.list.empty? ? 0 : (total_bt_depth / Thread.list.size)

    # The sampled estimate (M8 step 3), unless another sampler is running: the
    # CPU profile and the allocation window share the slot with it.
    sampled = {
      gvl_wait_ratio: nil,
      sample_count: 0,
      sample_interval_ms: GVL_SAMPLE_INTERVAL_MS,
      window_seconds: nil,
      since: nil,
      sampled: false,
      per_thread: [],
      measure: GVL_MEASURE_NOTE,
      message: nil
    }
    if DebugAgent::SamplerSlot.try_acquire(:gvl_sampling)
      begin
        sampled = sample_gvl_wait(window, since)
      ensure
        DebugAgent::SamplerSlot.release(:gvl_sampling)
      end
    else
      sampled[:message] = "not sampled: #{DebugAgent::SamplerSlot.holder_label} is running; call again when it has stopped."
    end

    stats.merge(sampled).merge(error: nil)
  rescue => e
    { error: e.message }
  end

  register_tool('detect_deadlock',
                'Detect deadlocks among registered mutexes from the real wait graph: which ' \
                'thread waits for which lock and who holds it (registered through DebugAgent.register_mutex), ' \
                'plus a scan of thread backtraces for lock blocking patterns') do
    # The stack-text scan the tool always did: kept for blocked_threads and the
    # hints, no longer the source of the verdict.
    thread_states = Thread.list.map do |t|
      next nil unless t.alive?

      bt = begin
        t.backtrace || []
      rescue StandardError
        []
      end

      blocking_on = bt.find { |line| line =~ /mutex|synchronize|lock|Monitor|ConditionVariable/i }
      next nil unless blocking_on

      # Identify which registered mutexes might be involved by matching object_ids
      potential_mutexes = registered_mutexes.select do |_name, m|
        blocking_on.to_s.include?(m.object_id.to_s)
      end.keys

      {
        thread_object_id: t.object_id,
        thread_name: (t.name rescue nil),
        status: t.status,
        blocking_on: blocking_on,
        backtrace: bt.first(10),
        potential_mutexes: potential_mutexes
      }
    end.compact

    blocked_count = thread_states.size

    # The old text-based hint: two threads whose backtraces seem to name the
    # same registered mutex. Kept as potential_cycles (K4); the verdict below
    # comes from the wait graph.
    potential_cycles = []
    thread_states.each_with_index do |t1, i|
      thread_states.each_with_index do |t2, j|
        next if i >= j

        if t1[:potential_mutexes].any? && t2[:potential_mutexes].any?
          overlap = (t1[:potential_mutexes] & t2[:potential_mutexes])
          if overlap.any?
            potential_cycles << {
              thread_a: { id: t1[:thread_object_id], name: t1[:thread_name], blocking_on: t1[:blocking_on] },
              thread_b: { id: t2[:thread_object_id], name: t2[:thread_name], blocking_on: t2[:blocking_on] },
              shared_mutexes: overlap,
              risk_level: 'high'
            }
          end
        end
      end
    end

    # The wait graph (M8): thread -> lock it waits for -> the thread holding it.
    waits = DebugAgent.lock_wait_edges
    holds = DebugAgent.lock_holders_by_thread
    waiting_on = waits.to_h { |w| [w[:thread], w] }
    owner_of = {}
    waits.each { |w| owner_of[w[:thread]] = w[:owner] if w[:owner] }

    # Every thread waits for at most one lock, so the graph is functional: follow
    # the owner chain from each waiting thread and stop when it loops.
    cycles = []
    seen = {}
    waits.map { |w| w[:thread] }.uniq.each do |start|
      next if seen[start]

      path = []
      pos = {}
      node = start
      while node && !seen[node] && !pos[node]
        pos[node] = path.size
        path << node
        node = owner_of[node]
      end
      if node && pos[node]
        cycles << path[pos[node]..]
      end
      path.each { |t| seen[t] = true }
    end

    deadlocked_threads = cycles.flatten.uniq
    hold_and_wait = waits.any? { |w| holds[w[:thread]]&.any? }
    risk_level = if cycles.any?
                   'high'
                 elsif hold_and_wait
                   'elevated'
                 elsif waits.any?
                   'low'
                 else
                   'none'
                 end

    detection_source = if waits.any?
                        'registered_mutex_waits'
                      elsif registered_mutexes.any?
                        'registered_mutexes'
                      elsif holds.any?
                        'thread_owned_mutexes'
                      else
                        'none'
                      end
    detection = detection_source == 'none' ? 'unavailable' : 'heuristic'

    waiting_threads = waits.map do |w|
      {
        thread_id: w[:thread].object_id,
        thread_name: (w[:thread].name rescue nil),
        waiting_on_lock: w[:lock],
        lock_owner: w[:owner]&.object_id,
        lock_owner_name: (w[:owner]&.name rescue nil),
        wait_ms: w[:wait_ms]
      }
    end

    deadlocked = deadlocked_threads.map do |t|
      wait = waiting_on[t]
      {
        name: (t.name rescue nil) || t.to_s,
        thread_id: t.object_id,
        state: t.status,
        waiting_on_lock: wait && wait[:lock],
        lock_owner: wait && wait[:owner]&.object_id,
        lock_owner_name: wait && (wait[:owner]&.name rescue nil),
        stack_trace: begin
          (t.backtrace || []).first(20)
        rescue StandardError
          []
        end
      }
    end

    stuck_mutexes = registered_mutexes.select do |_name, m|
      m.respond_to?(:locked?) && m.locked?
    end.map { |name, _| name }

    recommendation =
      if cycles.any?
        names = deadlocked.map { |t| t[:name] }.uniq
        "Deadlock: #{names.join(', ')} each hold a lock another thread waits for " \
        "(#{waiting_threads.select { |w| deadlocked_threads.any? { |t| t.object_id == w[:thread_id] } }.map { |w| "#{w[:waiting_on_lock]} held by #{w[:lock_owner_name] || w[:lock_owner]}" }.uniq.join('; ')}). " \
        'Use one lock order everywhere (acquire the locks in the same order in every thread), or release before waiting.'
      elsif hold_and_wait
        holders = waits.select { |w| holds[w[:thread]]&.any? }
                       .map { |w| "#{w[:thread].name || w[:thread].object_id} holds #{holds[w[:thread]].join(', ')} while waiting for #{w[:lock]}" }
        "Lock-order risk: #{holders.uniq.join('; ')}. Acquire the locks in one order everywhere to rule out a deadlock."
      elsif waits.any?
        "#{waits.size} thread(s) waiting for a lock, no circular wait."
      elsif registered_mutexes.any?
        'No deadlock patterns detected among the registered mutexes.'
      else
        'No deadlock patterns detected. Register mutexes with DebugAgent.register_mutex(:name, mutex) to make waits and holders visible.'
      end

    {
      deadlock_detected: cycles.any?,
      detection: detection,
      blocked_thread_count: waits.size,
      deadlocked_threads: deadlocked,
      waiting_threads: waiting_threads,
      cycle_count: cycles.size,
      risk_level: risk_level,
      recommendation: recommendation,
      blocked_threads: thread_states.first(50),
      potential_cycles: potential_cycles,
      stuck_mutexes: stuck_mutexes,
      registered_mutexes: registered_mutexes.keys,
      engine: RUBY_ENGINE,
      detection_source: detection_source
    }
  rescue => e
    { error: e.message }
  end
end

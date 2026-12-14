module DebugAgent
  # Registry of scheduled jobs (Sidekiq::Cron, rufus-scheduler, whenever, or
  # custom Thread-based timers). Applications register jobs so the inspector
  # can list them and report execution history.
  #
  #   DebugAgent.register_scheduled_job(:cleanup, 'every 30s', last_run: Time.now)
  @scheduled_jobs = {}
  @job_history = {}
  @scheduler_lock = Mutex.new

  class << self
    attr_reader :scheduled_jobs, :job_history

    def register_scheduled_job(name, schedule, **opts)
      @scheduled_jobs[name.to_s] = {
        schedule: schedule,
        name: name.to_s,
        class: opts[:class] || name.to_s,
        queue: opts[:queue],
        enabled: opts.key?(:enabled) ? opts[:enabled] : true,
        last_run: opts[:last_run],
        next_run: opts[:next_run],
        registered_at: Time.now
      }
    end

    # Record a job execution for history tracking.
    def record_job_execution(name, duration_ms, success: true, error: nil)
      @scheduler_lock.synchronize do
        history = (@job_history[name.to_s] ||= [])
        history << {
          timestamp: Time.now.iso8601,
          duration_ms: duration_ms.round(2),
          success: success,
          error: error
        }
        history.shift if history.size > 100

        # Update last_run on the job itself
        if @scheduled_jobs[name.to_s]
          @scheduled_jobs[name.to_s][:last_run] = Time.now
        end
      end
    end
  end

  register_tool('get_scheduled_jobs',
                'List scheduled jobs from Sidekiq::Cron, rufus-scheduler, whenever, ' \
                'or custom Thread-based timers. Shows schedule, last run, and status') do
    jobs = []

    # Registered jobs (Thread-based, custom, etc.)
    scheduled_jobs.each do |name, job|
      jobs << {
        name: name,
        schedule: job[:schedule],
        class: job[:class],
        queue: job[:queue],
        enabled: job[:enabled],
        source: job[:source] || 'registered',
        last_run: job[:last_run],
        next_run: job[:next_run]
      }
    end

    # Sidekiq::Cron jobs
    if defined?(::Sidekiq::Cron::Job)
      begin
        ToolTimeout.run_io(5.0, label: 'Sidekiq::Cron jobs') do
          ::Sidekiq::Cron::Job.all.each do |cron_job|
            jobs << {
              name: cron_job.name,
              schedule: cron_job.cron,
              class: cron_job.klass,
              queue: cron_job.queue_name,
              enabled: cron_job.status == 'enabled',
              source: 'sidekiq-cron',
              last_run: cron_job.last_enqueue_time
            }
          end
        end
      rescue => e
        jobs << { source: 'sidekiq-cron', error: e.message }
      end
    end

    # rufus-scheduler
    if defined?(::Rufus::Scheduler)
      begin
        ObjectSpace.each_object(::Rufus::Scheduler) do |scheduler|
          scheduler.jobs.each do |job|
            jobs << {
              name: job.respond_to?(:tags) ? job.tags.first : nil,
              schedule: job.respond_to?(:original) ? job.original : job.class.name,
              class: job.class.name,
              enabled: !job.respond_to?(:paused?) || !job.paused?,
              source: 'rufus-scheduler',
              last_run: job.respond_to?(:last_time) ? job.last_time : nil,
              next_run: job.respond_to?(:next_time) ? job.next_time : nil
            }
          end
        end
      rescue => e
        jobs << { source: 'rufus-scheduler', error: e.message }
      end
    end

    if jobs.empty?
      next {
        message: 'No scheduled jobs registered. Call DebugAgent.register_scheduled_job(:name, schedule). ' \
                 'Also auto-detects Sidekiq::Cron and rufus-scheduler if loaded.',
        total: 0
      }
    end

    { total: jobs.size, jobs: jobs }
  rescue => e
    { error: e.message }
  end

  MAX_JOB_HISTORY_LIMIT = 500

  # One job in the contract's shape (M8 get_job_history): runs so far, averages,
  # the last run and the newest-first history (at most +limit+ entries).
  def self.job_history_entry(name, entries, limit)
    successful = entries.count { |e| e[:success] }
    durations = entries.map { |e| e[:duration_ms] }.compact
    last = entries.last
    {
      job_name: name,
      job: name,
      total_runs: entries.size,
      successful: successful,
      failed: entries.size - successful,
      avg_duration_ms: durations.empty? ? nil : (durations.sum / durations.size).round(2),
      last_run: last&.dig(:timestamp),
      last_status: last ? (last[:success] ? 'success' : 'failed') : nil,
      last_error: last&.dig(:error),
      history: entries.last(limit).reverse.map do |e|
        {
          started_at: e[:timestamp],
          duration_ms: e[:duration_ms],
          status: e[:success] ? 'success' : 'failed',
          error: e[:error]
        }
      end
    }
  end

  register_tool('get_job_history',
                'Get execution history for scheduled jobs: runs, averages, last run and the newest ' \
                'history entries, for every job or one (job_name), at most limit entries per job',
                job_name: { type: 'string', description: 'Job name to filter history (optional, returns all if omitted)', required: false },
                limit: { type: 'integer', description: 'History entries per job, newest first (1 to 500, default 50)', required: false }) do |job_name: nil, limit: 50|
    lim = ToolTimeout.clamp_int(limit, 1, MAX_JOB_HISTORY_LIMIT, 50)

    if job_history.empty?
      next {
        job_count: 0,
        jobs: [],
        available: nil,
        message: 'No job execution history recorded. Jobs must call DebugAgent.record_job_execution to track history.',
        total: 0,
        total_jobs: 0,
        total_runs: 0
      }
    end

    if job_name
      key = job_name.to_s
      entries = job_history[key]
      unless entries
        next {
          job_count: 0,
          jobs: [],
          available: job_history.keys.sort,
          message: "No history recorded for job '#{key}'. Recorded: #{job_history.keys.sort.join(', ')}",
          total: 0
        }
      end

      job = job_history_entry(key, entries, lim)
      next {
        job_count: 1,
        jobs: [job],
        available: nil,
        message: nil,
        job: key,
        total: entries.size,
        history: job[:history],
        total_jobs: 1,
        total_runs: entries.size
      }
    end

    all = job_history.sort.map { |name, entries| job_history_entry(name, entries, lim) }
    {
      job_count: all.size,
      jobs: all,
      available: nil,
      message: nil,
      total_jobs: all.size,
      total_runs: job_history.values.sum(&:size)
    }
  rescue => e
    { error: e.message }
  end
end

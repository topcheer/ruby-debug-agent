require 'spec_helper'

# M8 step 2 rework: the CPU profile family. start_cpu_profile used to block the
# calling tool thread for the whole duration and, without StackProf, sampled
# only its own stack (caller(2) in a loop). Now start returns at once and the
# profile runs in a background thread over every thread the runtime lets it
# sample: StackProf when it is loaded, else a thread sampler (Thread.list
# backtraces every 10 ms). stop_cpu_profile ends it early; get_top_functions
# reads the last profile in the contract's shape.
RSpec.describe 'M8 rework: CPU profile family' do
  def execute(name, args = {})
    JSON.parse(JSON.generate(DebugAgent.registry.execute(name, args.transform_keys(&:to_s))))
  end

  def wait_until(timeout: 5.0, &block)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      return true if yield
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(0.01)
    end
  end

  def burn(ms)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ms / 1000.0
    Math.sqrt(1234.5) while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
  end

  before { DebugAgent.reset_cpu_profile_for_test }

  after { DebugAgent.stop_cpu_profile_for_test }

  it 'start returns at once with every common key and the thread sampler when StackProf is absent' do
    hide_const('StackProf') if defined?(StackProf)

    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res = execute('start_cpu_profile', duration_seconds: 30)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0

    expect(elapsed).to be < 1.0
    expect(res).to include('status' => 'started', 'active' => true, 'duration_seconds' => 30, 'error' => nil,
                           'backend' => 'thread_sampler', 'sample_interval_ms' => 10)
    expect(res['started_at']).to match(/\A\d{4}-\d{2}-\d{2}T.*Z\z/)
    expect(res['message']).to include('stop_cpu_profile')
    expect(res).to include('samples', 'total_samples', 'unique_stacks', 'ruby_version', 'engine')
    expect(DebugAgent.cpu_profile_running?).to be true

    again = execute('start_cpu_profile', duration_seconds: 5)
    expect(again).to include('status' => 'already_running', 'active' => true, 'duration_seconds' => 30, 'error' => nil)
  end

  it 'stop ends the profile early and describes every thread it sampled' do
    hide_const('StackProf') if defined?(StackProf)

    execute('start_cpu_profile', duration_seconds: 30)
    burn(120)

    res = execute('stop_cpu_profile')
    expect(res).to include('status' => 'stopped', 'error' => nil, 'backend' => 'thread_sampler')
    expect(res['elapsed_seconds']).to be_a(Float).and be < 10
    expect(res['total_samples']).to be > 0
    expect(res['top_functions']).to be_an(Array)
    expect(res['top_functions']).not_to be_empty
    expect(res['top_functions'].first).to include('function', 'file', 'line', 'self_ms', 'total_ms', 'samples', 'calls')
    expect(res['per_thread']).to be_an(Array)
    expect(res['per_thread'].first).to include('thread_id', 'thread_name', 'samples')
    expect(res).to include('gc_time_ms', 'cpu_seconds_delta', 'sample_interval_ms')
    expect(DebugAgent.cpu_profile_running?).to be false
  end

  it 'a profile ends by itself after its duration and get_top_functions reads it' do
    hide_const('StackProf') if defined?(StackProf)

    execute('start_cpu_profile', duration_seconds: 1)
    burn(300)
    expect(wait_until { !DebugAgent.cpu_profile_running? }).to be true

    res = execute('get_top_functions')
    expect(res).to include('sort_by' => 'total', 'error' => nil)
    expect(res['count']).to eq(res['functions'].size)
    expect(res['count']).to be > 0
    expect(res).to include('total_functions', 'top_functions')
    expect(res['top_functions']).to eq(res['functions'])

    by_self = execute('get_top_functions', sort_by: 'self', limit: 2)
    expect(by_self).to include('sort_by' => 'self')
    expect(by_self['count']).to be <= 2
    expect(by_self['functions'].map { |f| f['self_ms'] }).to eq(by_self['functions'].map { |f| f['self_ms'] }.sort.reverse)

    stopped = execute('stop_cpu_profile')
    expect(stopped).to include('status' => 'completed', 'error' => nil)
    expect(stopped['top_functions']).to be_an(Array)
  end

  it 'answers every common key with no profile yet' do
    hide_const('StackProf') if defined?(StackProf)

    stopped = execute('stop_cpu_profile')
    expect(stopped).to include('status' => 'not_running', 'elapsed_seconds' => nil, 'total_samples' => nil,
                               'top_functions' => nil, 'error' => nil, 'per_thread' => nil)
    expect(stopped['message']).to include('start_cpu_profile')

    top = execute('get_top_functions')
    expect(top).to include('count' => 0, 'sort_by' => 'total', 'functions' => [], 'total_functions' => 0, 'error' => nil)
    expect(top['message']).to include('start_cpu_profile')
  end

  it 'uses StackProf when it is loaded (a fake with start, stop and results)' do
    results = {
      samples: 40, walltime: 400_000,
      frames: {
        1 => { name: 'Object#work', file: 'work.rb', line: 7, samples: 30, total_samples: 40, edges: { 2 => 10 } },
        2 => { name: 'Kernel#sleep', file: 'kernel.rb', line: 1, samples: 10, total_samples: 10, edges: {} }
      }
    }
    fake = Module.new do
      class << self
        attr_reader :started, :stopped

        def start(**_opts)
          @started = true
        end

        def stop
          @stopped = true
        end

        def results
          @fake_results
        end

        def set_results(r)
          @fake_results = r
        end
      end
    end
    fake.set_results(results)
    stub_const('StackProf', fake)

    res = execute('start_cpu_profile', duration_seconds: 30)
    expect(res).to include('status' => 'started', 'backend' => 'stackprof', 'sample_interval_ms' => 1)
    expect(wait_until { fake.started }).to be true

    stopped = execute('stop_cpu_profile')
    expect(fake.stopped).to be true
    expect(stopped).to include('status' => 'stopped', 'backend' => 'stackprof', 'total_samples' => 40)
    expect(stopped['top_functions'].first).to include('function' => 'Object#work', 'file' => 'work.rb', 'line' => 7)
    expect(execute('get_top_functions')['count']).to eq(2)
  end

  it 'names the frames the thread sampler sees on every CI Ruby (3.0 to 3.4)' do
    hide_const('StackProf') if defined?(StackProf)

    # Ruby 3.4+: both quotes are single quotes. Ruby 3.0 to 3.3: a backtick opens
    # and a single quote closes (seen in the ruby:3.1 and ruby:3.3 images). One
    # backtrace can hold both shapes (internal frames and Ruby 3.4 frames).
    expect(DebugAgent.parse_backtrace_line("/app/work.rb:42:in 'Object#work'")).to eq(file: '/app/work.rb', line: 42, method: 'Object#work')
    expect(DebugAgent.parse_backtrace_line("/app/work.rb:3:in `block (2 levels) in <main>'")).to eq(file: '/app/work.rb', line: 3, method: 'block (2 levels) in <main>')
    expect(DebugAgent.parse_backtrace_line("<internal:kernel>:187:in `loop'")).to eq(file: '<internal:kernel>', line: 187, method: 'loop')
    expect(DebugAgent.parse_backtrace_line("/app/work.rb:40:in `block in <main>'")).to eq(file: '/app/work.rb', line: 40, method: 'block in <main>')
    expect(DebugAgent.parse_backtrace_line('garbage')).to eq(file: 'unknown', line: 0, method: 'unknown')

    execute('start_cpu_profile', duration_seconds: 30)
    burn(150)
    res = execute('stop_cpu_profile')
    names = res['top_functions'].map { |f| f['function'] }
    expect(names).not_to include('unknown')
    expect(names.join(' ')).to match(/burn|block|example/i)
  end

  it 'names the frames of the thread sampler on a fixed mixed-quote backtrace, whatever Ruby runs the suite' do
    victim = Thread.new { sleep 30 }
    allow(victim).to receive(:backtrace).and_return([
      "/app/work.rb:3:in `block (2 levels) in <main>'",
      "<internal:kernel>:187:in `loop'",
      "/app/work.rb:40:in `block in <main>'",
      "/app/other.rb:9:in 'Object#work'"
    ])
    begin
      sampler = DebugAgent::ThreadSampler.new(0.01)
      sampler.run(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.05) { false }
      functions = sampler.profile[:functions]
      names = functions.map { |f| f[:function] }
      expect(names).to include('block (2 levels) in <main>', 'loop', 'Object#work')
      expect(names).not_to include('unknown')
      expect(functions.map { |f| f[:file] }).to include('/app/work.rb', '<internal:kernel>', '/app/other.rb')
      # Other live threads add their own frames (on 3.1 to 3.3 a real "loop"
      # frame too), so the stubbed one is looked for by file, line and name.
      expect(functions).to include(a_hash_including(function: 'loop', file: '<internal:kernel>', line: 187))
      expect(functions).to include(a_hash_including(function: 'Object#work', file: '/app/other.rb', line: 9))
    ensure
      victim.kill
      victim.join
    end
  end

  it 'clamps duration_seconds to 1..120 and declares the parameters' do
    hide_const('StackProf') if defined?(StackProf)

    expect(execute('start_cpu_profile', duration_seconds: 9999)['duration_seconds']).to eq(120)
    execute('stop_cpu_profile')

    start_schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'start_cpu_profile' }['function']['parameters']
    expect(start_schema['properties'].keys).to eq(['duration_seconds'])
    expect(start_schema['required']).to eq([])
    top_schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_top_functions' }['function']['parameters']
    expect(top_schema['properties'].keys).to eq(%w[limit sort_by])
    expect(top_schema['required']).to eq([])
    expect(DebugAgent.registry.send(:resolve_timeout, DebugAgent.registry.get('start_cpu_profile'), nil)).to eq(30.0)
  end
end

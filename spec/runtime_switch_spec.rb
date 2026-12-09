# Runtime switch (contract: cross-port runtime switch; reference: the Go
# runtime_switch_test.go).
#
# The gate is process-global, so every example starts from an inert, open
# switch (reset in the around hook and once more in spec_helper after each
# example, which also stops any switch-file poller).
require 'spec_helper'
require 'English'
require 'open3'
require 'tmpdir'

RSpec.describe 'runtime switch (switch the agent on and off while it runs)' do
  around do |example|
    Dir.mktmpdir('debug-agent-switch-') do |dir|
      @scratch_dir = dir
      DebugAgent::RuntimeSwitch.reset(false)
      example.run
    ensure
      DebugAgent::RuntimeSwitch.reset(false)
    end
  end

  before do
    # Safety net: no example may reach the LLM through the real engine.
    allow_any_instance_of(DebugAgent::DebugEngine).to receive(:chat) { |_engine, _message, _session, cb| cb.on_complete }
  end

  def switch_config(overrides = {})
    hardening_config({ runtime_toggle: true }.merge(overrides))
  end

  def switch_file
    File.join(@scratch_dir, 'enabled')
  end

  def env_for(method, path)
    rack_env(method, path, body: method == 'POST' ? '' : nil)
  end

  def poll
    DebugAgent::RuntimeSwitch.poll_switch_file
  end

  # Polls the block every 20 ms until it holds; fails after +limit_seconds+.
  def wait_until(limit_seconds)
    deadline = Time.now + limit_seconds
    until yield
      raise "not reached within #{limit_seconds}s" if Time.now > deadline

      sleep 0.02
    end
  end

  # The endpoints that must all disappear when the gate closes, with the
  # status each answers while the agent is open (an empty chat body is
  # rejected before the engine is used).
  AGENT_PATHS = [
    ['GET', '/agent', 200],
    ['GET', '/agent/', 200],
    ['GET', '/agent/api/health', 200],
    ['GET', '/agent/api/tools', 200],
    ['POST', '/agent/api/chat', 400],
    ['OPTIONS', '/agent/api/chat', 204]
  ].freeze

  DOWNSTREAM = [200, { 'content-type' => 'text/plain' }, 'downstream'].freeze
  NOT_FOUND = [404, { 'content-type' => 'text/plain' }, 'Not Found'].freeze

  HardeningSpecHelpers::MOUNT_KINDS.each do |kind|
    context "mounted via #{kind}" do
      let(:mount_kind) { kind }

      def mount(config, wrapped_app = nil)
        build_handler(mount_kind, wrapped_app, config)
      end

      describe 'without the opt-in' do
        it 'reports no effect from the programmatic call and leaves every endpoint as before' do
          handler = mount(hardening_config)
          expect(DebugAgent.set_enabled(false)).to be(false)
          expect(DebugAgent.enabled?).to be(true)
          AGENT_PATHS.each do |method, path, open|
            expect(request(handler, env_for(method, path))[0]).to eq(open), "#{method} #{path}"
          end
        end
      end

      describe 'opted in through the API' do
        it 'closes and reopens every agent endpoint' do
          handler = mount(switch_config)
          AGENT_PATHS.each do |method, path, open|
            expect(request(handler, env_for(method, path))[0]).to eq(open), "#{method} #{path}"
          end

          expect(DebugAgent.set_enabled(false)).to be(true)
          expect(DebugAgent.enabled?).to be(false)
          AGENT_PATHS.each do |method, path, _open|
            expect(request(handler, env_for(method, path))).to eq(NOT_FOUND), "#{method} #{path}"
          end

          expect(DebugAgent.set_enabled(true)).to be(true)
          expect(DebugAgent.enabled?).to be(true)
          AGENT_PATHS.each do |method, path, open|
            expect(request(handler, env_for(method, path))[0]).to eq(open), "#{method} #{path}"
          end
        end

        it 'passes a closed agent through to the wrapped app with nothing of the agent visible' do
          app, calls = downstream_app
          handler = mount(switch_config, app)
          expect(request(handler, env_for('GET', '/agent/api/health'))[1]).to include('access-control-allow-origin' => '*')

          DebugAgent.set_enabled(false)
          calls.clear
          AGENT_PATHS.each do |method, path, _open|
            expect(request(handler, env_for(method, path))).to eq(DOWNSTREAM), "#{method} #{path}"
          end
          expect(calls).to eq(AGENT_PATHS.map { |_method, path, _open| path })
        end

        it 'comes before auth: a closed agent answers 404 where an open one answers 401' do
          with_key = rack_env('GET', '/agent/api/health', headers: { 'X-API-Key' => 'secret' })
          handler = mount(switch_config(api_key: 'secret'))
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(401)
          expect(request(handler, with_key)[0]).to eq(200)

          DebugAgent.set_enabled(false)
          expect(request(handler, env_for('GET', '/agent/api/health'))).to eq(NOT_FOUND)
          expect(request(handler, with_key)).to eq(NOT_FOUND) # the key reveals nothing either

          DebugAgent.set_enabled(true)
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(401)
          expect(request(handler, with_key)[0]).to eq(200)
        end

        it 'is not reopened by a second mount in the same process' do
          handler = mount(switch_config)
          expect(DebugAgent.set_enabled(false)).to be(true)
          other = mount(switch_config)
          expect(DebugAgent.enabled?).to be(false)
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(404)
          expect(request(other, env_for('GET', '/agent/api/health'))[0]).to eq(404)
        end
      end

      describe 'hard-off (DEBUG_AGENT_ENABLED=false) with the toggle on and a file saying true' do
        it 'answers 404 everywhere and refuses to be switched on' do
          File.write(switch_file, "true\n")
          handler = mount(switch_config(enabled: false, enabled_file: switch_file))
          AGENT_PATHS.each do |method, path, _open|
            expect(request(handler, env_for(method, path))).to eq(NOT_FOUND), "#{method} #{path}"
          end
          expect(DebugAgent.set_enabled(true)).to be(false)
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(404)
          expect(DebugAgent::RuntimeSwitch.poller_thread).to be_nil
        end
      end

      describe 'switch file' do
        it 'is the source of truth: it decides the initial state, a changed content applies, an unchanged one does not override the API' do
          File.write(switch_file, "false\n")
          handler = mount(switch_config(enabled_file: switch_file))
          expect(DebugAgent.enabled?).to be(false) # the file decides the initial state
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(404)

          File.write(switch_file, 'on') # a changed file opens it again
          expect { poll }.to output(/\[debug-agent\] runtime switch: agent enabled \(file .*enabled\)/).to_stderr
          expect(DebugAgent.enabled?).to be(true)
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(200)
          expect { poll }.not_to output.to_stderr # an applied state is not logged again

          expect(DebugAgent.set_enabled(false)).to be(true) # a programmatic change sticks ...
          poll
          expect(DebugAgent.enabled?).to be(false)
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(404)

          ['', 'maybe', '  '].each do |content| # ... and an unparsable file keeps the last state
            File.write(switch_file, content)
            poll
            expect(DebugAgent.enabled?).to be(false), "switch file #{content.inspect} opened the gate"
          end
          File.delete(switch_file) # so does a missing one
          poll
          expect(DebugAgent.enabled?).to be(false)

          File.write(switch_file, '1')
          poll
          expect(DebugAgent.enabled?).to be(true)
        end

        it 'warns once per kind of problem and again after a valid change was applied' do
          File.write(switch_file, 'false')
          mount(switch_config(enabled_file: switch_file))
          File.write(switch_file, 'maybe')
          expect { 2.times { poll } }
            .to output(/\[debug-agent\] runtime switch: switch file .* holds "maybe" \(want true\/false\); the last state is kept/).to_stderr
          expect { poll }.not_to output.to_stderr
          File.delete(switch_file)
          expect { poll }.to output(/switch file .* cannot be read; the last state is kept/).to_stderr
          expect { poll }.not_to output.to_stderr
          expect(DebugAgent.enabled?).to be(false)

          File.write(switch_file, 'on')
          expect { poll }.to output(/agent enabled \(file/).to_stderr
          File.write(switch_file, 'bogus')
          expect { poll }.to output(/holds "bogus"/).to_stderr # warned again after the valid change
        end

        it 'starts open when no file exists yet and follows the file once it appears' do
          handler = mount(switch_config(enabled_file: switch_file))
          expect(DebugAgent.enabled?).to be(true)
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(200)

          File.write(switch_file, 'disabled')
          poll
          expect(DebugAgent.enabled?).to be(false)
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(404)
        end

        it 'starts open when the file cannot be parsed at start-up' do
          File.write(switch_file, 'later')
          mount(switch_config(enabled_file: switch_file))
          expect(DebugAgent.enabled?).to be(true)
        end

        it 'accepts every documented spelling, trimmed and case-insensitive' do
          handler = mount(switch_config(enabled_file: switch_file))
          %w[true 1 yes on enabled TRUE Enabled].each do |word|
            File.write(switch_file, "  #{word} \n")
            poll
            expect(DebugAgent.enabled?).to be(true), word
          end
          %w[false 0 no off disabled FALSE Off].each do |word|
            File.write(switch_file, " #{word}\n")
            poll
            expect(DebugAgent.enabled?).to be(false), word
          end
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(404)
        end

        it 'is noticed by the poller within ~3 s, off and on again' do
          mount(switch_config(enabled_file: switch_file))
          poller = DebugAgent::RuntimeSwitch.poller_thread
          expect(poller).to be_a(Thread) # a plain Thread
          expect(poller.alive?).to be(true)
          expect(poller.report_on_exception).to be(false)

          File.write(switch_file, "off\n")
          wait_until(3) { !DebugAgent.enabled? }
          File.write(switch_file, "yes\n")
          wait_until(3) { DebugAgent.enabled? }

          DebugAgent::RuntimeSwitch.reset(false)
          expect(poller.alive?).to be(false) # the test hook stops the poller
          expect(DebugAgent::RuntimeSwitch.poller_thread).to be_nil
        end

        it 'runs its poller even when flight-recorder sampling is disabled' do
          handler = mount(switch_config(enabled_file: switch_file, metrics_interval_seconds: 0))
          File.write(switch_file, '0')
          wait_until(3) { !DebugAgent.enabled? }
          expect(request(handler, env_for('GET', '/agent/api/health'))[0]).to eq(404)
        end
      end
    end
  end

  describe 'Sinatra register helper' do
    def fake_sinatra_app
      Class.new do
        attr_reader :used

        def initialize
          @used = []
        end

        def use(*args)
          @used << args
        end
      end.new
    end

    it 'opts in through the environment and leaves the gate to the mounted Rack middleware' do
      app = fake_sinatra_app
      with_env('DEBUG_AGENT_ENABLED' => 'true', 'DEBUG_AGENT_RUNTIME_TOGGLE' => 'true') do
        DebugAgent::Middleware.registered(app)
        expect(app.used.length).to eq(1)
        expect(app.used.first.first).to eq(DebugAgent::RackMiddleware)
        handler = app.used.first.first.new(nil) # what Sinatra builds from `use`
        expect(request(handler, rack_env('GET', '/agent/api/health'))[0]).to eq(200)
        expect(DebugAgent.set_enabled(false)).to be(true)
        expect(request(handler, rack_env('GET', '/agent/api/health'))[0]).to eq(404)
        expect(DebugAgent.set_enabled(true)).to be(true)
        expect(request(handler, rack_env('GET', '/agent/api/health'))[0]).to eq(200)
      end
    end

    it 'stays a hard-off with DEBUG_AGENT_ENABLED=false, whatever the toggle says' do
      app = fake_sinatra_app
      with_env('DEBUG_AGENT_ENABLED' => 'false', 'DEBUG_AGENT_RUNTIME_TOGGLE' => 'true') do
        DebugAgent::Middleware.registered(app)
      end
      expect(app.used).to be_empty
      expect(DebugAgent.set_enabled(true)).to be(false)
    end
  end

  describe 'poller thread' do
    it 'is a plain thread that does not keep the process alive' do
      script = <<~RUBY
        $LOAD_PATH.unshift('lib')
        require 'debug_agent'
        File.write(ARGV[0], 'true')
        DebugAgent::RuntimeSwitch.configure(DebugAgent::Config.new(runtime_toggle: true, enabled_file: ARGV[0]))
        puts DebugAgent::RuntimeSwitch.poller_thread.class
      RUBY
      file = File.join(@scratch_dir, 'enabled')
      out, err, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script, file, chdir: File.expand_path('..', __dir__))
      expect([status.exitstatus, out.strip, err]).to eq([0, 'Thread', ''])
      expect(File.exist?(file)).to be(true)
    end

    it 'restarts the poller in a forked worker (Puma / Unicorn cluster mode)' do
      file = File.join(@scratch_dir, 'enabled')
      File.write(file, "true\n")
      DebugAgent::RuntimeSwitch.configure(switch_config(enabled_file: file))
      parent_poller = DebugAgent::RuntimeSwitch.poller_thread

      child = fork do
        ok = !DebugAgent::RuntimeSwitch.poller_thread.alive? # the parent's poller did not survive the fork
        ok = DebugAgent.enabled? && ok # the first use in the worker restarts it
        restarted = DebugAgent::RuntimeSwitch.poller_thread
        ok = restarted.alive? && restarted != parent_poller && ok
        File.write(file, 'off')
        deadline = Time.now + 3
        sleep 0.02 while DebugAgent.enabled? && Time.now < deadline
        ok = !DebugAgent.enabled? && ok # the worker follows the file for itself
        File.write(file, "true\n") # back to the content the parent started from
        exit!(ok ? 0 : 1) # exit!: rspec's at_exit hooks belong to the parent
      end
      expect(Process.wait(child)).to eq(child)
      expect($CHILD_STATUS.exitstatus).to eq(0)

      wait_until(3) { DebugAgent.enabled? } # a parent that caught the brief "off" follows the file back
      expect(DebugAgent::RuntimeSwitch.poller_thread).to eq(parent_poller) # and keeps its own poller
      expect(parent_poller.alive?).to be(true)
    end
  end

  describe 'flight recorder' do
    def history
      DebugAgent::MetricHistory
    end

    around do |example|
      saved_collector = history.collector
      history.reset(10)
      example.run
    ensure
      history.collector = saved_collector
      history.stop
      history.reset(10, started: false)
    end

    it 'takes no sample while the gate is closed, keeps the history and resumes when it opens' do
      calls = 0
      history.collector = -> { calls += 1; history::Sample.new(ts: calls) }
      DebugAgent::RuntimeSwitch.configure(switch_config)

      history.sample_once
      expect(calls).to eq(1)
      expect(DebugAgent.set_enabled(false)).to be(true)
      2.times { expect(history.sample_once).to be(false) }
      expect(calls).to eq(1)
      expect(history.snapshot.first.size).to eq(1) # the retained history is kept

      expect(DebugAgent.set_enabled(true)).to be(true)
      expect(history.sample_once).to be(true)
      expect([calls, history.snapshot.first.size]).to eq([2, 2])
    end

    it 'skips the first sample of the real sampler loop while closed' do
      history.reset(1, started: false)
      File.write(switch_file, "false\n")
      DebugAgent::RuntimeSwitch.configure(switch_config(enabled_file: switch_file))
      history.start(1)
      sleep 0.3 # the loop takes its first sample immediately
      expect(history.snapshot.first).to eq([])

      expect(DebugAgent.set_enabled(true)).to be(true)
      wait_until(3) { history.snapshot.first.size >= 1 }
    end

    it 'is not affected while the switch is inert' do
      calls = 0
      history.collector = -> { calls += 1; history::Sample.new(ts: calls) }
      DebugAgent::RuntimeSwitch.configure(hardening_config)
      expect(DebugAgent.set_enabled(false)).to be(false)
      expect(history.sample_once).to be(true)
      expect(calls).to eq(1)
    end
  end

  describe 'a request that already passed the gate' do
    it 'finishes after the agent is switched off' do
      engine = HardeningSpecHelpers::FakeEngine.new
      release = Queue.new
      allow(engine).to receive(:chat) do |_message, _session, callback|
        release.pop
        callback.on_content('late answer')
        callback.on_complete
      end
      call = ->(env) { DebugAgent::MiddlewareCore.call(env, nil, engine, switch_config) }
      DebugAgent::RuntimeSwitch.configure(switch_config)
      status, _headers, body = call.call(rack_env('POST', '/agent/api/chat', body: '{"message":"hi"}'))
      expect(status).to eq(200)

      expect(DebugAgent.set_enabled(false)).to be(true)
      expect(call.call(env_for('POST', '/agent/api/chat'))[0]).to eq(404) # new requests are refused

      release << true
      chunks = []
      body.each { |chunk| chunks << chunk }
      expect(chunks.join).to include('event: content', 'late answer', 'event: done')
    end
  end

  describe 'logging' do
    it 'writes one line per state change and none for an unchanged state' do
      DebugAgent::RuntimeSwitch.configure(switch_config)
      expect { DebugAgent.set_enabled(true) }.not_to output.to_stderr
      expect { DebugAgent.set_enabled(false) }.to output("[debug-agent] runtime switch: agent disabled (API)\n").to_stderr
      expect { DebugAgent.set_enabled(false) }.not_to output.to_stderr
      expect { DebugAgent.set_enabled(true) }.to output("[debug-agent] runtime switch: agent enabled (API)\n").to_stderr
    end
  end
end

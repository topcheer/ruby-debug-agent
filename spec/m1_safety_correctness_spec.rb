require 'spec_helper'

RSpec.describe 'M1 safety and correctness fixes' do
  describe 'get_cors_config (non-mutating middleware inspection)' do
    after { DebugAgent.app = nil }

    it 'parses CORS middleware without mutating the host middleware array or its entries' do
      cors_class = Class.new do
        def self.name
          'Rack::Cors'
        end

        def self.to_s
          'Rack::Cors'
        end
      end
      other_class = Class.new do
        def self.name
          'Rack::Logger'
        end

        def self.to_s
          'Rack::Logger'
        end
      end

      cors_opts = { origins: 'https://example.com' }
      host_middleware = [
        [other_class, :arg1],
        [cors_class, cors_opts]
      ]
      expected_snapshot = host_middleware.map(&:dup)

      fake_app = Object.new
      fake_app.define_singleton_method(:middleware) { host_middleware }
      DebugAgent.app = fake_app

      first_result = DebugAgent.registry.execute('get_cors_config', {})
      second_result = DebugAgent.registry.execute('get_cors_config', {})

      # Host middleware stack and each inner array must remain untouched.
      expect(host_middleware).to eq(expected_snapshot)
      expect(host_middleware[0]).to eq([other_class, :arg1])
      expect(host_middleware[1]).to eq([cors_class, cors_opts])

      [first_result, second_result].each do |result|
        expect(result).not_to have_key(:error)
        expect(result[:cors_enabled]).to be true
        expect(result[:rules]).to include(
          a_hash_including(middleware: 'Rack::Cors', args: [cors_opts].inspect)
        )
        expect { JSON.generate(result) }.not_to raise_error
      end
    end
  end

  describe 'get_signal_handlers (no destructive Signal.trap calls)' do
    it 'does not call Signal.trap and explicitly reports unsupported on this Ruby version' do
      expect(Signal).not_to receive(:trap)

      result = DebugAgent.registry.execute('get_signal_handlers', {})

      expect(result).not_to have_key(:error)
      expect(result[:supported]).to be false
      expect(result[:message]).to match(/not supported/i)
      expect(result[:total_signals]).to eq(Signal.list.size)
      expect(result[:signals]).not_to be_empty
      expect(result[:signals].map { |s| s[:handler] }).to all(
        satisfy('not be an error string') { |h| !h.to_s.start_with?('<error:') }
      )
      expect { JSON.generate(result) }.not_to raise_error
    end
  end

  describe 'Float::INFINITY JSON serialization safety' do
    describe 'compare_heap_snapshots' do
      let(:snap_a_id) { 'm1-test-heap-a' }
      let(:snap_b_id) { 'm1-test-heap-b' }

      before do
        now = Time.now
        DebugAgent.heap_snapshots[snap_a_id] = {
          id: snap_a_id,
          taken_at: now - 10,
          object_counts: { 'String' => 10 },
          total_objects: 10,
          live_slots: 100,
          free_slots: 50,
          total_slots: 150,
          gc_count: 1
        }
        DebugAgent.heap_snapshots[snap_b_id] = {
          id: snap_b_id,
          taken_at: now,
          object_counts: { 'String' => 15, 'BrandNewClass' => 5 },
          total_objects: 20,
          live_slots: 110,
          free_slots: 40,
          total_slots: 150,
          gc_count: 2
        }
      end

      after do
        DebugAgent.heap_snapshots.delete(snap_a_id)
        DebugAgent.heap_snapshots.delete(snap_b_id)
      end

      it 'produces valid JSON without Float::INFINITY when a new type appears in snapshot_b' do
        result = DebugAgent.registry.execute(
          'compare_heap_snapshots',
          { 'snapshot_a' => snap_a_id, 'snapshot_b' => snap_b_id }
        )

        expect(result).not_to have_key(:error)
        new_type = result[:type_changes].find { |t| t[:type] == 'BrandNewClass' }
        expect(new_type).not_to be_nil
        expect(new_type[:growth_percentage]).to be_nil.or(be_a(String))
        expect { JSON.generate(result) }.not_to raise_error
      end
    end

    describe 'pool_inspector with unbounded Float::INFINITY pool size' do
      let(:pool_name) { 'm1_unbounded_pool' }

      before do
        unbounded_pool = Object.new
        unbounded_pool.define_singleton_method(:size) { Float::INFINITY }
        unbounded_pool.define_singleton_method(:stats) do
          { size: Float::INFINITY, busy: 1, dead: 0, idle: 0, waiting: 0 }
        end
        DebugAgent.register_pool(pool_name, unbounded_pool)
      end

      after do
        DebugAgent.registered_pools.delete(pool_name)
        DebugAgent.pool_stats.delete(pool_name)
      end

      it 'produces valid JSON from get_pool_details when pool.size is Float::INFINITY' do
        result = DebugAgent.registry.execute('get_pool_details', {})

        expect(result).not_to have_key(:error)
        entry = result[:pools].find { |p| p[:name] == pool_name }
        expect(entry).not_to be_nil
        expect(entry[:size]).to be_nil.or(be_a(String))
        expect { JSON.generate(result) }.not_to raise_error
      end

      it 'produces valid JSON from get_pool_wait_stats when pool.size is Float::INFINITY' do
        result = DebugAgent.registry.execute('get_pool_wait_stats', {})

        expect(result).not_to have_key(:error)
        entry = result[:pools].find { |p| p[:name] == pool_name }
        expect(entry).not_to be_nil
        expect(entry[:pool_size]).to be_nil.or(be_a(String))
        expect { JSON.generate(result) }.not_to raise_error
      end
    end
  end

  describe 'Redis tools with ConnectionPool (all operations inside pool.with)' do
    let(:client_name) { 'm1_test_redis_pool' }

    # A strict fake ConnectionPool whose yielded connection raises if any method
    # is invoked outside of the `with` block.
    let(:strict_pool_class) do
      Class.new do
        attr_reader :with_calls, :active_checkouts

        def initialize(conn)
          @conn = conn
          @size = 5
          @available = [conn]
          @with_calls = 0
          @active_checkouts = 0
        end

        def with
          @with_calls += 1
          @active_checkouts += 1
          @conn.checked_out = true
          yield @conn
        ensure
          @conn.checked_out = false
          @active_checkouts -= 1
        end
      end
    end

    let(:strict_conn) do
      conn = Object.new
      conn.instance_variable_set(:@checked_out, false)
      conn.define_singleton_method(:checked_out=) { |v| @checked_out = v }
      conn.define_singleton_method(:ensure_checked_out!) do
        raise 'Redis connection used outside ConnectionPool#with block' unless @checked_out
      end
      conn.define_singleton_method(:connection) do
        ensure_checked_out!
        { host: '127.0.0.1', port: 6379, db: 0 }
      end
      conn.define_singleton_method(:ping) do
        ensure_checked_out!
        'PONG'
      end
      conn.define_singleton_method(:info) do
        ensure_checked_out!
        { 'redis_version' => '7.2.0', 'connected_clients' => '2', 'db0' => 'keys=3,expires=0,avg_ttl=0' }
      end
      conn.define_singleton_method(:dbsize) do
        ensure_checked_out!
        42
      end
      conn
    end

    let(:pool) { strict_pool_class.new(strict_conn) }

    before do
      stub_const('Redis', Class.new)
      stub_const('ConnectionPool', strict_pool_class)
      DebugAgent.register_redis_client(client_name, pool)
    end

    after do
      DebugAgent.redis_clients.delete(client_name)
    end

    it 'uses the pooled connection only inside pool.with in get_redis_pool_stats' do
      result = DebugAgent.registry.execute('get_redis_pool_stats', { 'name' => client_name })

      expect(result).not_to have_key(:error)
      client_info = result[:clients].first
      expect(client_info[:error]).to be_nil
      expect(client_info[:ping_error]).to be_nil
      expect(client_info[:connected]).to be true
      expect(client_info[:host]).to eq('127.0.0.1')
      expect(client_info[:port]).to eq(6379)
      expect(pool.active_checkouts).to eq(0)
    end

    it 'uses the pooled connection only inside pool.with in get_redis_info' do
      result = DebugAgent.registry.execute('get_redis_info', { 'name' => client_name })

      expect(result).not_to have_key(:error)
      expect(result[:sections]['Server']['redis_version']).to eq('7.2.0')
      expect(result[:sections]['Keyspace']['db0']).to include('keys' => '3')
      expect(pool.active_checkouts).to eq(0)
    end

    it 'uses the pooled connection only inside pool.with in get_redis_latency' do
      result = DebugAgent.registry.execute('get_redis_latency', { 'name' => client_name, 'samples' => 3 })

      expect(result).not_to have_key(:error)
      expect(result[:samples]).to eq(3)
      expect(pool.active_checkouts).to eq(0)
    end

    it 'uses the pooled connection only inside pool.with in get_redis_db_size' do
      result = DebugAgent.registry.execute('get_redis_db_size', { 'name' => client_name })

      expect(result).not_to have_key(:error)
      expect(result[:db_size]).to eq(42)
      expect(pool.active_checkouts).to eq(0)
    end
  end

  describe 'ActiveRecord tools (connection checkout/checkin balance)' do
    let(:fake_column) do
      meta = Struct.new(:type, :sql_type).new(:integer, 'integer')
      Struct.new(:name, :sql_type_metadata, :null, :default).new('id', meta, false, nil)
    end

    let(:fake_conn) do
      col = fake_column
      conn = Object.new
      conn.define_singleton_method(:query_cache) { {} }
      conn.define_singleton_method(:query_cache_enabled) { true }
      conn.define_singleton_method(:tables) { ['users'] }
      conn.define_singleton_method(:columns) { |_table| [col] }
      conn
    end

    # Mimics ActiveRecord::ConnectionPool:
    # - with_connection checks out and guarantees checkin when the block exits.
    # - direct Base.connection checks out a thread-local connection without checkin
    #   (unless already inside with_connection).
    let(:fake_pool) do
      conn = fake_conn
      pool = Object.new
      pool.instance_variable_set(:@checkouts, 0)
      pool.instance_variable_set(:@checkins, 0)
      pool.instance_variable_set(:@in_with, false)

      pool.define_singleton_method(:checkouts) { @checkouts }
      pool.define_singleton_method(:checkins) { @checkins }
      pool.define_singleton_method(:active_checkouts) { @checkouts - @checkins }

      pool.define_singleton_method(:connection) do
        @checkouts += 1 unless @in_with
        conn
      end

      pool.define_singleton_method(:with_connection) do |&blk|
        outer = !@in_with
        if outer
          @checkouts += 1
          @in_with = true
        end
        blk.call(conn)
      ensure
        if outer
          @in_with = false
          @checkins += 1
        end
      end

      pool
    end

    let(:fake_model) do
      pool = fake_pool
      col = fake_column
      model = Class.new
      model.define_singleton_method(:name) { 'User' }
      model.define_singleton_method(:table_name) { 'users' }
      model.define_singleton_method(:primary_key) { 'id' }
      model.define_singleton_method(:connection_pool) { pool }
      model.define_singleton_method(:table_exists?) do
        pool.connection
        true
      end
      model.define_singleton_method(:columns) do
        pool.connection
        [col]
      end
      model
    end

    let(:fake_ar_base) do
      pool = fake_pool
      model = fake_model
      base = Class.new
      base.define_singleton_method(:connection_pool) { pool }
      base.define_singleton_method(:connection) { pool.connection }
      base.define_singleton_method(:descendants) { [model] }
      base
    end

    let(:fake_schema_migration) do
      pool = fake_pool
      sm = Class.new
      sm.define_singleton_method(:all_versions) do
        pool.connection
        %w[20260101000001 20260102000002]
      end
      sm
    end

    before do
      ar_mod = Module.new
      ar_mod.const_set(:Base, fake_ar_base)
      ar_mod.const_set(:SchemaMigration, fake_schema_migration)
      stub_const('ActiveRecord', ar_mod)
    end

    it 'returns the checked-out connection in get_active_record_query_stats' do
      result = DebugAgent.registry.execute('get_active_record_query_stats', {})

      expect(result).not_to have_key(:error)
      expect(result[:query_cache_enabled]).to be true
      expect(fake_pool.checkouts).to be >= 1
      expect(fake_pool.active_checkouts).to eq(0)
    end

    it 'returns the checked-out connection in get_rails_schema' do
      result = DebugAgent.registry.execute('get_rails_schema', {})

      expect(result).not_to have_key(:error)
      expect(result[:total_tables]).to eq(1)
      expect(result[:tables].first[:table]).to eq('users')
      expect(fake_pool.checkouts).to be >= 1
      expect(fake_pool.active_checkouts).to eq(0)
    end

    it 'returns the checked-out connection in get_rails_models' do
      result = DebugAgent.registry.execute('get_rails_models', {})

      expect(result).not_to have_key(:error)
      expect(result[:total]).to eq(1)
      expect(result[:models].first[:class_name]).to eq('User')
      expect(fake_pool.checkouts).to be >= 1
      expect(fake_pool.active_checkouts).to eq(0)
    end

    it 'returns the checked-out connection in get_migration_status' do
      saved_provider = DebugAgent.migration_provider
      DebugAgent.migration_provider = nil
      begin
        result = DebugAgent.registry.execute('get_migration_status', {})
      ensure
        DebugAgent.migration_provider = saved_provider
      end

      expect(result).not_to have_key(:error)
      expect(result[:applied_count]).to eq(2)
      expect(fake_pool.checkouts).to be >= 1
      expect(fake_pool.active_checkouts).to eq(0)
    end
  end
end

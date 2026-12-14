require 'spec_helper'

# M8 step 1, old defect 4 (docs/design/m8-rules.md S1/S2): tool calls run on the
# bounded worker pool, i.e. not on the application's request threads. Taking a
# connection there through ActiveRecord::Base.connection pins it to the worker
# thread (Rails checks it out per thread and only returns it inside
# with_connection), so every such call leaked a pooled connection.
#
# M1 moved every reachable path to connection_pool.with_connection
# (m1_safety_correctness_spec.rb pins the four tools). The fallback branches
# taken when the pool API is "missing" still called Base.connection directly;
# they are unreachable on any ActiveRecord that has connection_pool, but they
# carried the leaking pattern. These tests pin the fallback behaviour: no
# connection is ever taken without a pool that returns it.
RSpec.describe 'M8 old defect 4: no ActiveRecord connection is taken without a pool that returns it' do
  let(:checkouts) { [] }

  let(:column) do
    meta = Struct.new(:type, :sql_type).new(:integer, 'integer')
    Struct.new(:name, :sql_type_metadata, :null, :default).new('id', meta, false, nil)
  end

  # A connection object: every method the tools call on it records nothing; the
  # checkout itself is what must not happen, and that is counted by the base.
  let(:connection) do
    col = column
    conn = Object.new
    conn.define_singleton_method(:tables) { ['users'] }
    conn.define_singleton_method(:columns) { |_table| [col] }
    conn.define_singleton_method(:query_cache) { {} }
    conn.define_singleton_method(:query_cache_enabled) { true }
    conn
  end

  # ActiveRecord::Base without a connection_pool API: Base.connection checks a
  # connection out and nobody ever returns it (the leak).
  let(:base_without_pool) do
    conn = connection
    taken = checkouts
    base = Class.new
    base.define_singleton_method(:connection) do
      taken << :checkout
      conn
    end
    base
  end

  # A model whose introspection goes through the model's connection, as real
  # ActiveRecord models do (table_exists? / columns use the thread's connection).
  let(:model_without_pool) do
    base = base_without_pool
    col = column
    model = Class.new
    model.define_singleton_method(:name) { 'User' }
    model.define_singleton_method(:table_name) { 'users' }
    model.define_singleton_method(:primary_key) { 'id' }
    model.define_singleton_method(:table_exists?) { base.connection; true }
    model.define_singleton_method(:columns) { base.connection; [col] }
    model
  end

  # ActiveRecord::SchemaMigration.all_versions queries through the same
  # thread-local connection in real Rails.
  let(:schema_migration) do
    base = base_without_pool
    sm = Class.new
    sm.define_singleton_method(:all_versions) do
      base.connection
      %w[20260101000001]
    end
    sm
  end

  before do
    ar_mod = Module.new
    base = base_without_pool
    model = model_without_pool
    base.define_singleton_method(:descendants) { [model] }
    ar_mod.const_set(:Base, base)
    ar_mod.const_set(:SchemaMigration, schema_migration)
    stub_const('ActiveRecord', ar_mod)
  end

  it 'get_active_record_query_stats omits the query-cache note instead of taking a connection' do
    result = DebugAgent.registry.execute('get_active_record_query_stats', {})

    expect(result).not_to have_key(:error)
    expect(result).not_to have_key(:query_cache_enabled)
    expect(checkouts).to be_empty
  end

  it 'get_rails_schema answers with a plain error instead of taking a connection' do
    result = DebugAgent.registry.execute('get_rails_schema', {})

    expect(result[:error]).to include('connection_pool')
    expect(checkouts).to be_empty
  end

  it 'get_rails_models does not introspect a model it cannot check a connection out for' do
    result = DebugAgent.registry.execute('get_rails_models', {})

    expect(result).not_to have_key(:error)
    expect(result[:total]).to eq(1)
    expect(result[:models].first[:class_name]).to eq('User')
    expect(result[:models].first[:columns]).to eq([])
    expect(checkouts).to be_empty
  end

  it 'get_migration_status answers with a plain error instead of taking a connection' do
    saved_provider = DebugAgent.migration_provider
    DebugAgent.migration_provider = nil
    begin
      result = DebugAgent.registry.execute('get_migration_status', {})
    ensure
      DebugAgent.migration_provider = saved_provider
    end

    expect(result[:error]).to include('connection_pool')
    expect(checkouts).to be_empty
  end
end

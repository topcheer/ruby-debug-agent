# The engine passes parsed-JSON arguments (String keys) to ToolRegistry#execute.
# Tools declare keyword parameters, so the registry must symbolize keys first.
# Regression: parameterised tools answered {error: 'unknown keyword'} from the LLM path.
RSpec.describe DebugAgent::ToolRegistry, 'string argument keys' do
  let(:registry) { DebugAgent.registry }

  it 'accepts String keys from JSON for keyword-parameter tools' do
    result = registry.execute('get_recent_requests', { 'limit' => 2 })
    expect(result).not_to have_key(:error)
    expect(result).to respond_to(:[])
  end

  it 'still accepts Symbol keys and empty or nil arguments' do
    expect(registry.execute('get_recent_requests', { limit: 1 })).not_to have_key(:error)
    expect(registry.execute('get_resource_limits', {})).to have_key(:available)
    expect(registry.execute('get_resource_limits', nil)).to have_key(:available)
    expect(registry.execute('get_tcp_connection_states', { 'limit' => 3 })).to have_key(:by_state).or have_key(:reason)
  end

  it 'does not let a nil GC.stat key break get_gc_stats on Ruby 3.4' do
    # Since M8 the contract's error key is always present: null when nothing failed.
    expect(registry.execute('get_gc_stats', {})[:error]).to be_nil
  end
end

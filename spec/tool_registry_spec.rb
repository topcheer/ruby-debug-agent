require 'spec_helper'

RSpec.describe DebugAgent::ToolRegistry do
  let(:registry) { described_class.new }

  it 'returns an error hash when a tool raises' do
    registry.register(DebugAgent::ToolDefinition.new(
      name: 'boom',
      description: 'always raises',
      func: ->(**args) { raise "boom: #{args[:x].inspect}" },
      params: {}
    ))
    result = registry.execute('boom', { x: 1 })
    expect(result).to eq(error: 'boom: 1')
    # Serializes to the wire shape {"error": "..."} the LLM / UI receives.
    expect(JSON.parse(JSON.generate(result))).to eq('error' => 'boom: 1')
    expect(registry.names).to eq(['boom'])
  end

  it 'returns an error hash for an unknown tool' do
    expect(JSON.parse(JSON.generate(registry.execute('missing', {})))).to eq('error' => 'Unknown tool: missing')
  end

  it 'returns the tool result on success' do
    registry.register(DebugAgent::ToolDefinition.new(name: 'ok', description: 'fine', func: ->(**_) { { fine: true } }, params: {}))
    expect(JSON.parse(JSON.generate(registry.execute('ok', {})))).to eq('fine' => true)
  end

  describe 'mutating tools' do
    let(:registry) do
      super().tap do |reg|
        reg.register(DebugAgent::ToolDefinition.new(name: 'peek', description: 'read-only', func: ->(**_) { { seen: true } }, params: {}))
        reg.register(DebugAgent::ToolDefinition.new(name: 'poke', description: 'mutating', func: ->(**_) { { poked: true } }, params: {}, mutating: true))
      end
    end

    it 'hides mutating tools from names and schemas while they are off' do
      expect(registry.names).to eq(['peek'])
      expect(registry.all_schemas.map { |s| s['function']['name'] }).to eq(['peek'])
      expect(registry.mutating?('poke')).to be(true)
      expect(registry.mutating?('peek')).to be(false)
      # Still addressable, just not offered.
      expect(registry.get('poke')).not_to be_nil
    end

    it 'refuses a mutating tool with a disabled error while they are off' do
      DebugAgent.set_allow_mutating_tools(false)
      result = registry.execute('poke', {})
      expect(result[:error]).to eq(
        'poke is disabled: this tool changes state and mutating tools are off (set DEBUG_AGENT_ALLOW_MUTATING_TOOLS=true)'
      )
      expect(JSON.parse(JSON.generate(result))['error']).to include('disabled')
      expect(registry.execute('peek', {})).to eq(seen: true)
    end

    it 'offers and runs mutating tools after the opt-in' do
      DebugAgent.set_allow_mutating_tools(true)
      expect(registry.names).to eq(%w[peek poke])
      expect(registry.all_schemas.length).to eq(2)
      expect(registry.execute('poke', {})).to eq(poked: true)
    end
  end

  describe 'registration helpers' do
    TOOL = 'spec_temp_mutating'.freeze

    after { DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(TOOL) }

    it 'marks a tool registered with mutating: true' do
      tool = DebugAgent.register_tool(TOOL, 'temp', mutating: true) { 1 }
      expect(tool.mutating).to be(true)
      expect(tool.params).to eq({})
      expect(DebugAgent::REGISTRY.mutating?(TOOL)).to be(true)
    end

    it 'keeps the parameter schemas intact for tools marked mutating: true' do
      tool = DebugAgent.register_tool(TOOL, 'temp', level: { type: 'string' }, mutating: true) { 1 }
      expect(tool.mutating).to be(true)
      expect(tool.params.keys).to eq([:level])
      expect(tool.to_schema['function']['parameters']['required']).to eq(['level'])
    end

    it 'marks a tool registered through mutating_tool' do
      tool = DebugAgent.mutating_tool(TOOL, 'temp', name: { type: 'string', required: false }) { 1 }
      expect(tool.mutating).to be(true)
      expect(tool.params.keys).to eq([:name])
      expect(tool.to_schema['function']['parameters']['required']).to eq([])
    end

    it 'leaves plain registrations read-only' do
      expect(DebugAgent.register_tool(TOOL, 'temp') { 1 }.mutating).to be(false)
    end
  end

  describe DebugAgent do
    it 'defaults to mutating tools off' do
      expect(DebugAgent.mutating_tools_allowed?).to be(false)
    end

    it 'toggles the flag with set_allow_mutating_tools' do
      DebugAgent.set_allow_mutating_tools(true)
      expect(DebugAgent.mutating_tools_allowed?).to be(true)
      DebugAgent.set_allow_mutating_tools(false)
      expect(DebugAgent.mutating_tools_allowed?).to be(false)
    end

    it 'classifies read-only HTTP methods' do
      %w[GET HEAD OPTIONS get head options].each { |m| expect(DebugAgent.safe_http_method?(m)).to be(true) }
      %w[POST PUT PATCH DELETE TRACE].each { |m| expect(DebugAgent.safe_http_method?(m)).to be(false) }
    end
  end
end

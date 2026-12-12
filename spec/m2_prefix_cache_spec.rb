require 'spec_helper'

RSpec.describe 'M2 prefix stability, prompt deduplication, and caching' do
  def build_tool(name, desc: "Inspect #{name}", mutating: false, params: {})
    DebugAgent::ToolDefinition.new(
      name: name,
      description: desc,
      func: ->(**_) { { ok: true } },
      params: params,
      mutating: mutating
    )
  end

  # Fake LLM that triggers one real tool call on round 1 and finishes on round 2,
  # recording every request's system prompt and serialized tool definitions.
  class MultiRoundFakeLLM
    attr_reader :requests

    def initialize
      @requests = []
      @round = 0
    end

    def chat_stream_raw(messages, tools, tool_choice, handler)
      @requests << {
        system_prompt: messages.first['content'],
        tools: tools,
        tools_json: JSON.generate(tools),
        tool_choice: tool_choice
      }
      @round += 1
      if @round == 1
        handler.on_complete(
          [{ 'id' => 'call_1', 'type' => 'function', 'function' => { 'name' => 'get_runtime_info', 'arguments' => '{}' } }],
          'tool_calls',
          { 'prompt_tokens' => 10, 'completion_tokens' => 5 }
        )
      else
        handler.on_content('done')
        handler.on_complete([], 'stop', { 'prompt_tokens' => 20, 'completion_tokens' => 5 })
      end
    end

    def chat(_messages, _tools = nil)
      { 'choices' => [{ 'message' => { 'content' => 'summary' } }] }
    end
  end

  describe 'stable tool ordering' do
    it 'sorts all_schemas by tool name regardless of registration order' do
      reg_a = DebugAgent::ToolRegistry.new
      %w[zeta_tool alpha_tool mu_tool beta_tool].each do |name|
        reg_a.register(build_tool(name, params: { a: { type: 'string' }, z: { type: 'string' } }))
      end

      reg_b = DebugAgent::ToolRegistry.new
      %w[mu_tool beta_tool zeta_tool alpha_tool].each do |name|
        reg_b.register(build_tool(name, params: { a: { type: 'string' }, z: { type: 'string' } }))
      end

      expected_order = %w[alpha_tool beta_tool mu_tool zeta_tool]
      expect(reg_a.all_schemas.map { |s| s['function']['name'] }).to eq(expected_order)
      expect(reg_b.all_schemas.map { |s| s['function']['name'] }).to eq(expected_order)
      expect(reg_a.names).to eq(expected_order)
      expect(reg_b.names).to eq(expected_order)
      expect(JSON.generate(reg_a.all_schemas)).to eq(JSON.generate(reg_b.all_schemas))
    end

    it 'returns the global registry all_schemas sorted by tool name' do
      names = DebugAgent.registry.all_schemas.map { |s| s['function']['name'] }
      expect(names).to eq(names.sort)
    end
  end

  describe 'system prompt deduplication' do
    it 'does not contain any registered tool name in the system prompt' do
      DebugAgent.set_allow_mutating_tools(true)
      all_tool_names = DebugAgent.registry.names
      DebugAgent.set_allow_mutating_tools(false)

      prompt_readonly = DebugAgent::SystemPromptBuilder.new(DebugAgent.registry).build
      DebugAgent.set_allow_mutating_tools(true)
      prompt_with_mutating = DebugAgent::SystemPromptBuilder.new(DebugAgent.registry).build

      [prompt_readonly, prompt_with_mutating].each do |prompt|
        leaked = all_tool_names.select { |name| prompt.include?(name) }
        expect(leaked).to be_empty
      end
    end

    it 'lists available diagnostic categories in sorted order without per-tool descriptions' do
      reg = DebugAgent::ToolRegistry.new
      reg.register(build_tool('get_redis_info', desc: 'UNIQUE_REDIS_DESC_MARKER'))
      reg.register(build_tool('get_gc_stats', desc: 'UNIQUE_GC_DESC_MARKER'))
      reg.register(build_tool('get_cache_stats', desc: 'UNIQUE_CACHE_DESC_MARKER'))

      prompt = DebugAgent::SystemPromptBuilder.new(reg).build

      expect(prompt).not_to include('get_redis_info', 'get_gc_stats', 'get_cache_stats')
      expect(prompt).not_to include('UNIQUE_REDIS_DESC_MARKER', 'UNIQUE_GC_DESC_MARKER', 'UNIQUE_CACHE_DESC_MARKER')

      idx_cache = prompt.index('- Cache')
      idx_mem = prompt.index('- Memory & GC')
      idx_redis = prompt.index('- Redis')
      expect(idx_cache).not_to be_nil
      expect(idx_mem).not_to be_nil
      expect(idx_redis).not_to be_nil
      expect(idx_cache).to be < idx_mem
      expect(idx_mem).to be < idx_redis
    end
  end

  describe 'caching and prefix byte-for-byte identity' do
    it 'reuses cached schemas and system prompt across consecutive requests byte-for-byte' do
      engine = engine_with_fake_llm(hardening_config)
      cb = DebugAgent::ChatCallback.new

      engine.chat('first question', 's1', cb)
      engine.chat('second question', 's1', cb)

      reqs = engine.instance_variable_get(:@llm).requests
      expect(reqs.length).to eq(2)
      expect(reqs[0][:messages].first['content']).to equal(reqs[1][:messages].first['content'])
      expect(reqs[0][:tools]).to equal(reqs[1][:tools])
      expect(JSON.generate(reqs[0][:tools])).to eq(JSON.generate(reqs[1][:tools]))
    end

    it 'does not recompute all_schemas on each tool round inside run_tool_loop' do
      engine = DebugAgent::DebugEngine.new(hardening_config)
      llm = MultiRoundFakeLLM.new
      engine.instance_variable_set(:@llm, llm)

      expect(engine.tools).to receive(:all_schemas).once.and_call_original

      engine.chat('check runtime', 's1', DebugAgent::ChatCallback.new)

      expect(llm.requests.length).to eq(2)
      expect(llm.requests[0][:system_prompt]).to eq(llm.requests[1][:system_prompt])
      expect(llm.requests[0][:tools_json]).to eq(llm.requests[1][:tools_json])
    end

    it 'reuses cached objects when registry is unchanged and invalidates when a new tool is registered' do
      reg = DebugAgent::ToolRegistry.new
      reg.register(build_tool('get_gc_stats'))
      builder = DebugAgent::SystemPromptBuilder.new(reg)

      schemas_1 = reg.all_schemas
      schemas_2 = reg.all_schemas
      prompt_1 = builder.build
      prompt_2 = builder.build

      expect(schemas_2).to equal(schemas_1)
      expect(prompt_2).to equal(prompt_1)

      # Registering a new tool in a new category must invalidate both caches.
      reg.register(build_tool('get_redis_info'))

      schemas_3 = reg.all_schemas
      prompt_3 = builder.build

      expect(schemas_3).not_to equal(schemas_1)
      expect(schemas_3.map { |s| s['function']['name'] }).to eq(%w[get_gc_stats get_redis_info])
      expect(prompt_3).not_to equal(prompt_1)
      expect(prompt_3).to include('- Redis')
      expect(prompt_3).not_to include('get_redis_info')
    end

    it 'invalidates cached schemas and prompt when mutating tools flag changes' do
      reg = DebugAgent::ToolRegistry.new
      reg.register(build_tool('get_gc_stats'))
      reg.register(build_tool('clear_cache', mutating: true))
      builder = DebugAgent::SystemPromptBuilder.new(reg)

      DebugAgent.set_allow_mutating_tools(false)
      schemas_off = reg.all_schemas
      prompt_off = builder.build
      expect(schemas_off.map { |s| s['function']['name'] }).to eq(['get_gc_stats'])
      expect(prompt_off).not_to include('- Cache')

      DebugAgent.set_allow_mutating_tools(true)
      schemas_on = reg.all_schemas
      prompt_on = builder.build
      expect(schemas_on.map { |s| s['function']['name'] }).to eq(%w[clear_cache get_gc_stats])
      expect(prompt_on).to include('- Cache')
    end

    it 'stays thread-safe under concurrent reads and registrations' do
      reg = DebugAgent::ToolRegistry.new
      reg.register(build_tool('get_gc_stats'))
      builder = DebugAgent::SystemPromptBuilder.new(reg)

      errors = []
      writers = Array.new(2) do |w|
        Thread.new do
          20.times { |i| reg.register(build_tool("custom_tool_#{w}_#{i}")) }
        rescue => e
          errors << e
        end
      end

      readers = Array.new(4) do
        Thread.new do
          40.times do
            schemas = reg.all_schemas
            names = schemas.map { |s| s['function']['name'] }
            raise 'unsorted schemas' unless names == names.sort
            prompt = builder.build
            raise 'empty prompt' if prompt.empty?
          end
        rescue => e
          errors << e
        end
      end

      (writers + readers).each(&:join)
      expect(errors).to be_empty
      expect(reg.all_schemas.length).to eq(41)
    end
  end
end

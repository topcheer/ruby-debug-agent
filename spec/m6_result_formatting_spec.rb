require 'spec_helper'
require 'set'
require 'time'

RSpec.describe 'M6 tool result formatting (budget and shape-based trimming)' do
  def fmt(result, budget)
    DebugAgent::ResultFormatter.format(result, budget: budget)
  end

  # The exact suffix mandated by the shared M6 rules, written with an escape so
  # the spec source stays ASCII: U+2026 followed by " [truncated, total N chars]".
  ELLIPSIS = "\u2026".freeze
  def suffix(total)
    "#{ELLIPSIS} [truncated, total #{total} chars]"
  end

  # Same row shape as the shared acceptance vectors: {"id": i, "p": "x" * payload}.
  def rows(count, payload, extra = nil)
    Array.new(count) do |i|
      item = { 'id' => i, 'p' => 'x' * payload }
      item.merge!(extra.call(i)) if extra
      item
    end
  end

  describe 'budget setting (DEBUG_AGENT_TOOL_RESULT_MAX_CHARS)' do
    it 'defaults to 12000 when the variable is unset or empty' do
      with_env({}) { expect(DebugAgent::Config.from_env.tool_result_max_chars).to eq(12_000) }
      with_env('DEBUG_AGENT_TOOL_RESULT_MAX_CHARS' => '') { expect(DebugAgent::Config.from_env.tool_result_max_chars).to eq(12_000) }
      with_env('DEBUG_AGENT_TOOL_RESULT_MAX_CHARS' => '   ') { expect(DebugAgent::Config.from_env.tool_result_max_chars).to eq(12_000) }
    end

    it 'clamps integers (optional sign + ASCII digits) to 1000..100000 (0 and negatives become 1000)' do
      { '100' => 1_000, '0' => 1_000, '-5' => 1_000, '999' => 1_000, '1000' => 1_000,
        '5000' => 5_000, '100000' => 100_000, '100001' => 100_000, '999999' => 100_000,
        '+500' => 1_000, '+7000' => 7_000, '0500' => 1_000, '0001000' => 1_000 }.each do |raw, expected|
        with_env('DEBUG_AGENT_TOOL_RESULT_MAX_CHARS' => raw) do
          expect(DebugAgent::Config.from_env.tool_result_max_chars).to eq(expected), "env #{raw.inspect}"
        end
      end
    end

    it 'treats everything else as unset (12000): floats, surrounding whitespace, underscores, non-ASCII digits' do
      ['abc', '1500.7', '1e3', '12.0', '5,000', ' 500 ', "500\n", '1_000', '++5', '--5', '+-5',
       '\u0665\u0665\u0665', '\uFF11\uFF12\uFF13', ''].each do |raw|
        with_env('DEBUG_AGENT_TOOL_RESULT_MAX_CHARS' => raw) do
          expect(DebugAgent::Config.from_env.tool_result_max_chars).to eq(12_000), "env #{raw.inspect}"
        end
      end
    end

    it 'normalizes explicit programmatic values with the same clamping' do
      expect(hardening_config(tool_result_max_chars: 10).tool_result_max_chars).to eq(1_000)
      expect(hardening_config(tool_result_max_chars: 1_000_000).tool_result_max_chars).to eq(100_000)
      expect(hardening_config(tool_result_max_chars: nil).tool_result_max_chars).to eq(12_000)
      expect(hardening_config.tool_result_max_chars).to eq(12_000)
      expect(hardening_config(tool_result_max_chars: '1500').tool_result_max_chars).to eq(1_500)
      expect(hardening_config(tool_result_max_chars: '+500').tool_result_max_chars).to eq(1_000)
      expect(hardening_config(tool_result_max_chars: ' 1500 ').tool_result_max_chars).to eq(12_000)
    end

    it 'is wired through Config into the engine like the M5 timeout setting' do
      with_env({}) do
        expect(DebugAgent.default_tool_result_max_chars).to eq(12_000)
        DebugAgent::DebugEngine.new(hardening_config(tool_result_max_chars: 1500))
        expect(DebugAgent.default_tool_result_max_chars).to eq(1_500)
      end
    end
  end

  describe 'within budget: untouched' do
    it 'returns the exact serialized string unchanged with no keys added (60 short items, 11000-char pad, top-level list)' do
      sixty = { 'items' => Array.new(60) { |i| format('item-%03d', i) } }
      just_under = { 'pad' => 'p' * 11_000 }
      list = Array.new(10) { |i| { 'n' => i } }

      [sixty, just_under, list].each do |input|
        out = fmt(input, 12_000)
        expect(out).to eq(JSON.generate(input))
        expect(out).not_to include('truncated', '[object, depth limit]')
      end
      expect(JSON.parse(fmt(sixty, 12_000))['items'].size).to eq(60)
      expect(JSON.parse(fmt(list, 12_000))).to be_an(Array)
    end

    it 'measures characters, not bytes' do
      cjk = { '日志' => '汉字' * 2000 } # 4000 characters, 12000 bytes
      out = fmt(cjk, 12_000)
      expect(out).to eq(JSON.generate(cjk))
      expect(out.bytesize).to be > 12_000
      expect(out.length).to be < 12_000
    end

    it 'never escapes non-ASCII characters' do
      out = fmt({ 'nested' => { 'c' => { 'd' => '汉字😀' } } }, 12_000)
      expect(out).to include('汉字😀')
      expect(out).not_to include('\\u')
    end

    it 'keeps a tool-owned truncated key and typed values as they are, without mutating the input' do
      point_class = Struct.new(:x, :y)
      input = { 'truncated' => true, 'rows' => rows(10, 20), 'at' => Time.at(1_700_000_000).utc, 'point' => point_class.new(1, 2) }
      before = JSON.generate(input)

      out = fmt(input, 12_000)

      expect(out).to eq(before)
      expect(JSON.generate(input)).to eq(before)
      expect(input['truncated']).to eq(true)
      expect(input['rows'].size).to eq(10)
      expect(input['point']).to be_a(point_class)
    end
  end

  describe 'shape trimming when over budget' do
    it 'keeps the first 20 of a 100-item array, adds <field>_truncated and the top-level truncated flag' do
      input = { 'rows' => rows(100, 200, ->(i) { { 'name' => format('row-%03d', i) } }) }

      out = JSON.parse(fmt(input, 12_000))

      expect(out.keys).to eq(%w[rows rows_truncated truncated])
      expect(out['rows'].size).to eq(20)
      expect(out['rows'].first).to eq('id' => 0, 'p' => 'x' * 200, 'name' => 'row-000')
      expect(out['rows_truncated']).to eq(80)
      expect(out['truncated']).to eq(true)
    end

    it 'trims a nested array and a long string in the same round' do
      input = { 'a' => { 'b' => Array.new(60) { { 'c' => 'z' * 50 } } }, 'pad' => 'p' * 13_000 }

      out = JSON.parse(fmt(input, 12_000))

      expect(out['a']['b'].size).to eq(20)
      expect(out['a']['b_truncated']).to eq(40)
      expect(out['a']['b'].first).to eq('c' => 'z' * 50)
      expect(out['pad']).to eq('p' * 2000 + suffix(13_000))
      expect(out['truncated']).to eq(true)
    end

    it 'writes an array nested directly in an array as items / items_truncated' do
      inner = -> { Array.new(70) { |i| { 'n' => i, 'p' => 'y' * 100 } } }
      input = { 'outer' => [inner.call, inner.call], 'meta' => 'm' }

      out = JSON.parse(fmt(input, 12_000))

      expect(out['outer'].size).to eq(2)
      out['outer'].each do |wrapper|
        expect(wrapper.keys).to eq(%w[items items_truncated])
        expect(wrapper['items'].size).to eq(20)
        expect(wrapper['items'].first).to eq('n' => 0, 'p' => 'y' * 100)
        expect(wrapper['items_truncated']).to eq(50)
      end
      expect(out['meta']).to eq('m')
      expect(out['truncated']).to eq(true)
      expect(out).not_to have_key('outer_truncated')
    end

    it 'trims only string values longer than 2000 characters, never keys' do
      long_key = 'k' * 2500
      input = { long_key => 'short', 't1' => 'a' * 5000, 't2' => 'b' * 5000, 't3' => 'c' * 5000 }

      out = JSON.parse(fmt(input, 12_000))

      expect(out[long_key]).to eq('short')
      expect(out['t1']).to eq('a' * 2000 + suffix(5_000))
      expect(out['t2']).to eq('b' * 2000 + suffix(5_000))
      expect(out['t3']).to eq('c' * 2000 + suffix(5_000))
      expect(out.keys).to eq([long_key, 't1', 't2', 't3', 'truncated'])
    end

    it 'replaces containers at depth 7 with [object, depth limit] and keeps depth 6' do
      input = {
        'l1' => { 'l2' => { 'l3' => { 'l4' => { 'l5' => { 'l6' => { 'l7' => { 'deep' => true }, 'keep6' => 'yes' } } } } } },
        'pad' => 'p' * 15_000
      }

      out = JSON.parse(fmt(input, 12_000))

      expect(out['l1']['l2']['l3']['l4']['l5']).to be_a(Hash)
      expect(out['l1']['l2']['l3']['l4']['l5'].keys).to eq(['l6'])
      expect(out['l1']['l2']['l3']['l4']['l5']['l6']).to eq('[object, depth limit]')
      expect(out['l1']['l2']['l3']['l4']['l5']).not_to have_key('l6_truncated')
      expect(out['pad']).to eq('p' * 2000 + suffix(15_000))
    end

    it 'tries rounds 20, 10, 5 and 2, each starting from the ORIGINAL result' do
      k10 = { 'rows' => rows(100, 1000) }
      k5 = { 'rows' => rows(100, 2000) }
      k2 = { 'rows' => rows(100, 2000, ->(_i) { { 'b' => 'y' * 700 } }) }

      parsed10 = JSON.parse(fmt(k10, 12_000))
      expect(parsed10['rows'].size).to eq(10)
      expect(parsed10['rows_truncated']).to eq(90)
      # A kept row is complete: the 1000-character value is never re-trimmed by an earlier round.
      expect(parsed10['rows'].first['p']).to eq('x' * 1000)

      parsed5 = JSON.parse(fmt(k5, 12_000))
      expect(parsed5['rows'].size).to eq(5)
      expect(parsed5['rows_truncated']).to eq(95)
      expect(parsed5['rows'].first['p']).to eq('x' * 2000)

      parsed2 = JSON.parse(fmt(k2, 12_000))
      expect(parsed2['rows'].size).to eq(2)
      expect(parsed2['rows_truncated']).to eq(98)
      expect(parsed2['rows'].first.keys).to eq(%w[id p b])

      # The inputs were never modified by the rounds.
      expect(k2['rows'].size).to eq(100)
    end

    it 'lets the formatter win over the tool-owned truncated keys only when trimming' do
      input = { 'truncated' => false, 'rows' => rows(100, 200), 'rows_truncated' => 'stale' }

      out = JSON.parse(fmt(input, 12_000))

      expect(out['truncated']).to eq(true)
      expect(out['rows_truncated']).to eq(80)
      expect(out.keys).to eq(%w[truncated rows rows_truncated])
    end
  end

  describe 'top-level shapes' do
    it 'wraps a trimmed top-level array as items / items_truncated / truncated' do
      input = Array.new(100) { |i| { 'n' => i, 'p' => 'y' * 200 } }

      out = JSON.parse(fmt(input, 12_000))

      expect(out.keys).to eq(%w[items items_truncated truncated])
      expect(out['items'].size).to eq(20)
      expect(out['items'].first).to eq('n' => 0, 'p' => 'y' * 200)
      expect(out['items_truncated']).to eq(80)
      expect(out['truncated']).to eq(true)
    end

    it 'wraps a top-level array with no omitted items but trimmed strings as items / truncated' do
      input = Array.new(5) { 's' * 3000 }

      out = JSON.parse(fmt(input, 12_000))

      expect(out.keys).to eq(%w[items truncated])
      expect(out['items']).to eq(Array.new(5) { 's' * 2000 + suffix(3_000) })
      expect(out['truncated']).to eq(true)
    end

    it 'wraps a trimmed top-level string as result / truncated' do
      out = JSON.parse(fmt('x' * 50_000, 12_000))

      expect(out).to eq('result' => 'x' * 2000 + suffix(50_000), 'truncated' => true)
    end

    it 'goes to the fallback when the result wrapper of a top-level string does not fit the budget' do
      out_s = fmt('x' * 50_000, 1_000)
      out = JSON.parse(out_s)

      expect(out.keys).to eq(%w[error chars preview])
      expect(out['error']).to eq('result too large')
      expect(out['chars']).to eq(JSON.generate('x' * 50_000).length)
      expect(out['preview']).to end_with(ELLIPSIS)
      expect(out_s.length).to be <= 1_000
    end

    it 'leaves top-level numbers, booleans and nil alone' do
      expect(fmt(42, 1_000)).to eq('42')
      expect(fmt(2.5, 1_000)).to eq('2.5')
      expect(fmt(true, 1_000)).to eq('true')
      expect(fmt(nil, 1_000)).to eq('null')
    end
  end

  describe 'fallback' do
    let(:wide) { Array.new(4000) { |i| [format('k%04d', i), 'v' * 10] }.to_h }

    it 'returns a valid fallback object within the default budget when no round changes anything' do
      original = JSON.generate(wide)

      out_s = fmt(wide, 12_000)
      out = JSON.parse(out_s)

      expect(out.keys).to eq(%w[error chars preview])
      expect(out['error']).to eq('result too large')
      expect(out['chars']).to eq(original.length)
      expect(out['preview']).to eq(original[0, 2000] + ELLIPSIS)
      expect(out_s.length).to be <= 12_000
    end

    it 'uses budget - 400 preview characters with a 1000 budget so the fallback itself fits' do
      original = JSON.generate(wide)

      out_s = fmt(wide, 1_000)
      out = JSON.parse(out_s)

      expect(out['error']).to eq('result too large')
      expect(out['chars']).to eq(original.length)
      expect(out['preview']).to eq(original[0, 600] + ELLIPSIS)
      expect(out_s.length).to be <= 1_000
    end

    it 'halves the preview until the fallback fits when JSON escaping expands it' do
      out_s = fmt('"' * 3000, 1_000)
      out = JSON.parse(out_s)

      expect(out.keys).to eq(%w[error chars preview])
      # budget - 400 = 600 preview characters double under escaping; one halving (300) fits.
      expect(out['preview'].length).to eq(301)
      expect(out['preview']).to end_with(ELLIPSIS)
      expect(out_s.length).to be <= 1_000
    end
  end

  describe 'multibyte safety' do
    it 'trims CJK strings by character and keeps them valid UTF-8' do
      input = { '日志' => '汉字' * 3000, '配置' => '中文' * 3000, '说明' => '文本' * 3000 }

      out = JSON.parse(fmt(input, 12_000))

      expect(out['日志']).to eq(('汉字' * 3000)[0, 2000] + suffix(6_000))
      expect(out['配置']).to eq(('中文' * 3000)[0, 2000] + suffix(6_000))
      expect(out['说明']).to eq(('文本' * 3000)[0, 2000] + suffix(6_000))
      expect(out['日志'].encoding).to eq(Encoding::UTF_8)
      expect(out['日志'].valid_encoding?).to be true
    end

    it 'never splits an emoji sitting on the 2000th character' do
      input = { 'a' => 'x' * 1999 + '😀' + 'y' * 3000, 'b' => 'z' * 9000 }

      out = JSON.parse(fmt(input, 12_000))

      expect(out['a']).to eq('x' * 1999 + '😀' + suffix(5_000))
      expect(out['a'].length).to eq(2_000 + suffix(5_000).length)
      expect(out['a'].valid_encoding?).to be true
      expect(out['a']).not_to include("\uFFFD")
    end
  end

  describe 'engine wiring (every path that writes a tool result)' do
    RO_TOOL = 'm6_fmt_ro'.freeze
    MUT_TOOL = 'm6_fmt_mut'.freeze
    HTTP_TOOL = 'm6_fmt_http'.freeze

    # 100 rows of about 117 characters: about 11,800 serialized, over a 1000 budget.
    let(:huge) { { 'rows' => Array.new(100) { |i| { 'id' => i, 'p' => 'x' * 100 } } } }

    after do
      [RO_TOOL, MUT_TOOL, HTTP_TOOL].each do |name|
        DebugAgent::REGISTRY.instance_variable_get(:@tools).delete(name)
      end
      DebugAgent.app = nil
    end

    def call(name, id)
      { 'id' => id, 'type' => 'function', 'function' => { 'name' => name, 'arguments' => '{}' } }
    end

    def run_calls(engine, calls)
      session = DebugAgent::ChatSession.new('m6-format', 0)
      engine.send(:execute_tool_calls, calls, session, DebugAgent::ChatCallback.new)
      session.messages.select { |m| m['role'] == 'tool' }
    end

    it 'formats a huge result on the single read-only path' do
      payload = huge
      DebugAgent.register_tool(RO_TOOL, 'M6 huge read-only') { payload }
      engine = DebugAgent::DebugEngine.new(hardening_config(tool_result_max_chars: 1000))

      messages = run_calls(engine, [call(RO_TOOL, 'c1')])

      expect(messages.size).to eq(1)
      content = messages.first['content']
      expect(content.length).to be <= 1000
      parsed = JSON.parse(content)
      expect(parsed['truncated']).to eq(true)
      expect(parsed['rows'].size).to be <= 20
      expect(parsed['rows_truncated']).to eq(100 - parsed['rows'].size)
    end

    it 'formats every result of the concurrent read-only batch (M5 path) in call order' do
      payload = huge
      DebugAgent.register_tool(RO_TOOL, 'M6 huge read-only') { payload }
      engine = DebugAgent::DebugEngine.new(hardening_config(tool_result_max_chars: 1000))

      messages = run_calls(engine, (1..6).map { |i| call(RO_TOOL, "c#{i}") })

      expect(messages.map { |m| m['tool_call_id'] }).to eq(%w[c1 c2 c3 c4 c5 c6])
      messages.each do |m|
        expect(m['content'].length).to be <= 1000
        parsed = JSON.parse(m['content'])
        expect(parsed['truncated']).to eq(true)
        expect(parsed['rows'].size).to be <= 20
      end
    end

    it 'formats the mutating path' do
      payload = huge
      DebugAgent.mutating_tool(MUT_TOOL, 'M6 huge mutating') { payload }
      engine = DebugAgent::DebugEngine.new(hardening_config(tool_result_max_chars: 1000, allow_mutating_tools: true))

      messages = run_calls(engine, [call(MUT_TOOL, 'm1')])

      expect(messages.size).to eq(1)
      content = messages.first['content']
      expect(content.length).to be <= 1000
      parsed = JSON.parse(content)
      expect(parsed['truncated']).to eq(true)
      expect(parsed['rows_truncated']).to eq(100 - parsed['rows'].size)
    end

    it 'measures the budget on the string after M3 redaction' do
      DebugAgent.register_tool(RO_TOOL, 'M6 secret result') { { 'password' => 'P' * 5000, 'note' => 'y' } }
      engine = DebugAgent::DebugEngine.new(hardening_config(tool_result_max_chars: 1000))

      content = run_calls(engine, [call(RO_TOOL, 'c1')]).first['content']

      # Redaction happens first and brings the result within budget: nothing is trimmed.
      expect(content).to eq('{"password":"[REDACTED]","note":"y"}')
      expect(content).not_to include('truncated', 'PPPP')
    end

    it 'replaces the old 12000-character hard cut with shaping at the default budget' do
      DebugAgent.register_tool(RO_TOOL, 'M6 just over') { { 'pad' => 'p' * 15_000 } }
      engine = DebugAgent::DebugEngine.new(hardening_config)

      content = run_calls(engine, [call(RO_TOOL, 'c1')]).first['content']

      expect(content.length).to be <= 12_000
      expect(JSON.parse(content)).to eq('pad' => 'p' * 2000 + suffix(15_000), 'truncated' => true)
    end
  end

  describe 'real HTTP path through the mounted middleware (Rack::MockRequest)' do
    # Fake model that requests one huge tool on round 1 and records round 2's
    # request (which carries the role="tool" message).
    class M6ScriptedLLM
      attr_reader :requests

      def initialize(tool_calls)
        @tool_calls = tool_calls
        @requests = []
        @round = 0
      end

      def chat_stream_raw(messages, tools, tool_choice, handler)
        @requests << { messages: messages.map(&:dup), tools: tools, tool_choice: tool_choice }
        @round += 1
        if @round == 1
          handler.on_complete(@tool_calls, 'tool_calls', { 'prompt_tokens' => 10, 'completion_tokens' => 5 })
        else
          handler.on_content('done')
          handler.on_complete([], 'stop', { 'prompt_tokens' => 20, 'completion_tokens' => 5 })
        end
      end

      def chat(_messages, _tools = nil)
        { 'choices' => [{ 'message' => { 'content' => 'summary' } }] }
      end
    end

    it 'sends the model a tool message that is within budget, valid JSON and marked truncated' do
      skip 'rack is not installed' unless RACK_AVAILABLE

      DebugAgent.register_tool('m6_fmt_http', 'M6 huge over HTTP') do
        { 'rows' => Array.new(100) { |i| { 'id' => i, 'p' => 'x' * 100 } } }
      end
      config = hardening_config(rate_limit_per_minute: 0, max_body_bytes: 65_536, tool_result_max_chars: 1000)
      app = lambda { |_env| [200, { 'content-type' => 'text/plain' }, ['ok']] }
      handler = DebugAgent::RackMiddleware.new(app, config)
      llm = M6ScriptedLLM.new([
                               { 'id' => 'c1', 'type' => 'function', 'function' => { 'name' => 'm6_fmt_http', 'arguments' => '{}' } }
                             ])
      handler.instance_variable_get(:@engine).instance_variable_set(:@llm, llm)

      response = Rack::MockRequest.new(handler).post(
        '/agent/api/chat', 'CONTENT_TYPE' => 'application/json', input: JSON.generate({ message: 'run', sessionId: 'm6-http' })
      )
      raw = response.body
      raw = raw.each.to_a.join unless raw.is_a?(String)

      expect(response.status).to eq(200)
      expect(raw).to include('event: done')

      tool_messages = llm.requests[1][:messages].select { |m| m['role'] == 'tool' }
      expect(tool_messages.size).to eq(1)
      content = tool_messages.first['content']
      expect(content.length).to be <= 1000
      parsed = JSON.parse(content)
      expect(parsed['truncated']).to eq(true)
      expect(parsed['rows'].size).to be <= 20
    ensure
      DebugAgent::REGISTRY.instance_variable_get(:@tools).delete('m6_fmt_http')
    end
  end
end

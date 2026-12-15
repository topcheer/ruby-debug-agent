require 'spec_helper'
require 'net/http'

# M8 step 1, item P (docs/design/m8-rules.md): the streaming parser of
# LLMClient#chat_stream_raw must buffer lines across the chunks read_body
# hands it, so a `data:` line that arrives in two chunks is not dropped.
# A fake HTTP response body yields the chunks; nothing here touches the network.
class M8ChunkedBody
  def initialize(chunks)
    @chunks = chunks
  end

  def read(*)
    @chunks.shift
  end

  def each
    @chunks.each { |chunk| yield chunk }
  end
end

class M8FakeHTTP
  def initialize(chunks, status: '200')
    @chunks = chunks
    @status = status
  end

  attr_reader :request_body

  def request(_req)
    yield M8FakeResponse.new(@chunks, status: @status)
  end
end

class M8FakeResponse
  def initialize(chunks, status: '200')
    @chunks = chunks
    @status = status
  end

  def code
    @status
  end

  def read_body
    return enum_for(:read_body) unless block_given?

    @chunks.each { |chunk| yield chunk.dup.force_encoding(Encoding::UTF_8) }
  end
end

module M8StreamParserHelpers
  class Recorder < DebugAgent::StreamHandler
    attr_reader :content, :tool_calls, :finish_reason, :usage, :error, :completed

    def initialize
      @content = +''
      @completed = false
    end

    def on_content(chunk)
      @content << chunk
    end

    def on_complete(tool_calls, finish_reason, usage)
      @completed = true
      @tool_calls = tool_calls
      @finish_reason = finish_reason
      @usage = usage
    end

    def on_error(error)
      @error = error
    end
  end

  # Runs the real LLMClient against a fake transport whose body yields +chunks+.
  # Net::HTTP.start is stubbed on the singleton (the library prepends a tracker
  # module into Net::HTTP, which rules out any_instance stubs).
  def stream_chunks(chunks)
    client = DebugAgent::LLMClient.new(
      DebugAgent::LLMConfig.new(base_url: 'http://mock.invalid/v1', api_key: 'k', model: 'm').defaults!
    )
    handler = Recorder.new
    fake = M8FakeHTTP.new(chunks)
    allow(Net::HTTP).to receive(:start).and_yield(fake)
    client.chat_stream_raw([{ 'role' => 'user', 'content' => 'hi' }], nil, 'auto', handler)
    handler
  end

  def data_event(delta, finish_reason = nil)
    payload = { 'choices' => [{ 'index' => 0, 'delta' => delta, 'finish_reason' => finish_reason }] }
    "data: #{JSON.generate(payload)}\n\n"
  end

  def whole_stream(tool_name: 'get_build_info')
    [
      data_event('content' => 'Hello'),
      data_event('content' => ' world'),
      {
        'tool_calls' => [
          { 'index' => 0, 'id' => 'call_a', 'type' => 'function',
            'function' => { 'name' => tool_name, 'arguments' => '{"a":1}' } }
        ]
      }.then { |delta| data_event(delta) },
      data_event({}, 'tool_calls')
    ].join + "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\n\n" +
      "data: [DONE]\n\n"
  end

  def split_chunks(text, *cut_points)
    cuts = [0] + cut_points + [text.bytesize]
    cuts.each_cons(2).map { |a, b| text.byteslice(a, b - a) }
  end

  def assert_same_as_whole(handler)
    whole = stream_chunks([whole_stream])
    expect(handler.content).to eq(whole.content)
    expect(handler.tool_calls).to eq(whole.tool_calls)
    expect(handler.finish_reason).to eq(whole.finish_reason)
    expect(handler.usage).to eq(whole.usage)
    expect(handler.error).to be_nil
  end
end

RSpec.describe 'M8 P: LLMClient stream parser buffers lines across chunks' do
  include M8StreamParserHelpers


  it 'P3a: a data: line cut in the middle across two chunks parses like a whole line' do
    text = whole_stream
    # Cut inside the tool-call data line, away from any newline.
    marker = '"arguments"'
    cut = text.index(marker) + (marker.length / 2)
    handler = stream_chunks(split_chunks(text, cut))
    assert_same_as_whole(handler)
    expect(handler.tool_calls.map { |tc| tc['id'] }).to eq(['call_a'])
    expect(handler.tool_calls.first['function']['arguments']).to eq('{"a":1}')
  end

  it 'P3b: a multi-byte UTF-8 character cut in two across chunks is reassembled' do
    euro = "\u20AC" # EURO SIGN, 3 bytes in UTF-8
    text = whole_stream.sub('Hello', "Ha#{euro}llo")
    cut = text.b.index(euro.b) + 1 # split the 3-byte character after its first byte
    handler = stream_chunks(split_chunks(text, cut))
    whole = stream_chunks([text])
    expect(handler.content).to eq(whole.content)
    expect(handler.tool_calls).to eq(whole.tool_calls)
    expect(handler.finish_reason).to eq(whole.finish_reason)
    expect(handler.content).to include("Ha#{euro}llo")
  end

  it 'P3c: CRLF line ends are handled like LF line ends' do
    lf = whole_stream
    crlf = lf.gsub("\n", "\r\n")
    handler = stream_chunks([crlf])
    assert_same_as_whole(handler)
    # and also when a CRLF is itself split across two chunks
    cut = crlf.index("\r\n") + 1
    handler2 = stream_chunks(split_chunks(crlf, cut))
    assert_same_as_whole(handler2)
  end

  it 'P3d: the last event has no newline before the stream ends' do
    tail = 'data: ' + JSON.generate('choices' => [{ 'index' => 0, 'delta' => { 'content' => '!' }, 'finish_reason' => 'stop' }])
    head = whole_stream.sub("data: [DONE]\n\n", '')
    handler = stream_chunks([head + tail]) # stream ends right after the last event
    whole = stream_chunks([head + tail + "\n\n"])
    expect(handler.content).to eq(whole.content)
    expect(handler.content).to include('Hello world!')
    expect(handler.finish_reason).to eq('stop')
    expect(handler.tool_calls).to eq(whole.tool_calls)
  end

  it 'P1: a partial trailing line at the end of the stream is handled as a line' do
    last = 'data: {"choices":[{"index":0,"delta":{"content":"tail"},"finish_reason":"stop"}]}'
    handler = stream_chunks([last])
    expect(handler.content).to eq('tail')
    expect(handler.finish_reason).to eq('stop')
  end

  it 'P1: a zero-length chunk between the data lines does not end the stream with an error' do
    # Found after f7bf8d9: once a chunk ended in a newline the buffer was "", and
    # "".split("\n", -1) is [] so lines.pop made the buffer nil; the next chunk
    # then raised `undefined method '<<' for nil` and the turn ended with an LLM
    # API error. The HTTP layer hands over such zero-length chunks behind a proxy.
    chunks = [
      '',                                                              # zero-length chunk
      data_event('content' => 'Hello').delete_suffix("\n"),          # a complete data: line
      "\n",                                                           # the blank line after it
      '',                                                              # another zero-length chunk
      data_event({ 'content' => ' world' }, 'stop').delete_suffix("\n"),
      "data: [DONE]\n\n"
    ]
    handler = stream_chunks(chunks)
    expect(handler.error).to be_nil
    expect(handler.content).to eq('Hello world')
    expect(handler.finish_reason).to eq('stop')
    expect(handler.completed).to be true
  end

  it 'P2: content deltas keep their order when every byte arrives in its own chunk' do
    text = "data: #{JSON.generate('choices' => [{ 'index' => 0, 'delta' => { 'content' => 'ab' }, 'finish_reason' => nil }])}\n\n" \
           "data: #{JSON.generate('choices' => [{ 'index' => 0, 'delta' => { 'content' => 'cd' }, 'finish_reason' => 'stop' }])}\n\n" \
           "data: [DONE]\n\n"
    handler = stream_chunks(text.bytes.map(&:chr))
    expect(handler.content).to eq('abcd')
    expect(handler.finish_reason).to eq('stop')
    expect(handler.error).to be_nil
  end
end

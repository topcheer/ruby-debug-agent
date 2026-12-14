require 'spec_helper'
require 'logger'

# M8 step 2 rework: get_log_buffer. The buffer grows from 100 to 1000 entries
# with a 2000-character cap per message, every entry records which logger wrote
# it (logger_name / progname) and whether it carried an exception, and the tool
# filters by level, source, text and age. The tool keeps its name.
RSpec.describe 'M8 rework: get_log_buffer' do
  def execute(args = {})
    JSON.parse(JSON.generate(DebugAgent.registry.execute('get_log_buffer', args.transform_keys(&:to_s))))
  end

  def buffer
    DebugAgent.instance_variable_get(:@log_buffer)
  end

  around do |example|
    saved_buffer = buffer.dup
    saved_loggers = DebugAgent.loggers.dup
    buffer.clear
    example.run
  ensure
    buffer.replace(saved_buffer)
    saved_loggers.each { |name, logger| DebugAgent.register_logger(name, logger) }
    (DebugAgent.loggers.keys - saved_loggers.keys).each { |name| DebugAgent.loggers.delete(name) }
  end

  let(:logger) do
    l = Logger.new(IO::NULL)
    l.progname = 'orders'
    DebugAgent.register_logger(:app, l)
    l
  end

  it 'answers every common key with an empty buffer (K2, K10)' do
    res = execute

    expect(res).to include('total' => 0, 'returned' => 0, 'entries' => [], 'capacity' => 1000,
                           'total_captured' => 0, 'registered_logger_count' => 0, 'capture' => 'Logger#add / <<')
    expect(res['filters']).to eq('level' => nil, 'source' => nil, 'contains' => nil, 'since_seconds' => nil, 'limit' => 20)
    expect(res['capture_active']).to be(true)
  end

  it 'records level, source, message and exception per entry, newest first, with the logger name' do
    logger.info('hello from app')
    logger.warn('be careful')
    logger.error(StandardError.new('kaboom'))

    res = execute
    expect(res).to include('total' => 3, 'returned' => 3, 'registered_logger_count' => 1)
    expect(res['entries'].map { |e| e['level'] }).to eq(%w[error warn info])
    expect(res['entries'].first).to include('level' => 'error', 'severity' => 'ERROR', 'source' => 'app',
                                            'logger_name' => 'app', 'progname' => 'orders', 'message' => /kaboom/)
    expect(res['entries'].first['exception']).to eq('StandardError: kaboom')
    expect(res['entries'].last).to include('exception' => nil, 'source' => 'app')
    expect(res['entries'].first['timestamp']).to match(/\A\d{4}-\d{2}-\d{2}T\d\d:\d\d:\d\dZ\z/)
  end

  it 'filters by level, source, contains and since_seconds, and echoes the filters' do
    logger.info('one INFO line')
    logger.warn('a WARN line about CARE')
    other = Logger.new(IO::NULL)
    DebugAgent.register_logger(:other, other)
    other.error('from the other logger')
    DebugAgent.capture_log(Logger::INFO, ['an old line'], at: Time.now - 120)

    res = execute(level: 'warn')
    expect(res).to include('total' => 4, 'returned' => 2)
    expect(res['entries'].map { |e| e['level'] }).to eq(%w[error warn])
    expect(res['filters']).to include('level' => 'warn', 'limit' => 20)

    expect(execute(source: 'other')['entries'].map { |e| e['source'] }).to eq(['other'])
    expect(execute(contains: 'care')['entries'].map { |e| e['message'] }).to eq(['a WARN line about CARE'])
    recent = execute(since_seconds: 60)
    expect(recent['returned']).to eq(3)
    expect(recent['entries'].map { |e| e['message'] }).not_to include('an old line')
    expect(execute(limit: 2)['returned']).to eq(2)
    expect(execute(limit: 999)['filters']).to include('limit' => 200)
    # the default is 20 (leader's ruling: about 5 KB, inside the default result budget)
    expect(execute({})['returned']).to be <= 20
    schema_limit = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_log_buffer' }['function']['parameters']['properties']['limit']
    expect(schema_limit['description']).to include('default 20')
    expect(execute(level: 'warn', source: 'app', contains: 'line', since_seconds: 60)['filters'])
      .to eq('level' => 'warn', 'source' => 'app', 'contains' => 'line', 'since_seconds' => 60, 'limit' => 20)
  end

  it 'caps the buffer at 1000 entries and a message at 2000 characters' do
    1004.times { |i| logger.debug("line #{i}") }
    logger.info('x' * 5000)

    res = execute
    expect(res['total']).to eq(1000)
    expect(res['total_captured']).to eq(1000)
    long = res['entries'].first
    expect(long['message'].length).to be <= 2010
    expect(long['truncated']).to be(true)
    expect(long['message']).to end_with('\u2026')
  end

  it 'declares its parameters, all optional' do
    schema = DebugAgent.registry.all_schemas.find { |s| s['function']['name'] == 'get_log_buffer' }['function']['parameters']
    expect(schema['properties'].keys).to eq(%w[limit level source contains since_seconds])
    expect(schema['required']).to eq([])
  end
end

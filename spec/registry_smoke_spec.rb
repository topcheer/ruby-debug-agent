# Permanent registry smoke test (contract part A0).
#
# The existing suites call tool functions directly, which is why 37 of 96
# tools could error with {} arguments while everything stayed green: the LLM
# engine goes through ToolRegistry#execute, and that path raised
# LocalJumpError ("unexpected return" from `return` inside tool blocks),
# ArgumentError ("missing keyword") and NameError (undefined locals).
#
# Every offered (non-mutating) tool is executed exactly the way the engine
# calls it - String-keyed empty arguments - and no result may carry an
# exception-style error. Plain validation / dependency messages are expected
# and allowlisted; anything else fails with the offending tool listed.
require 'spec_helper'

RSpec.describe 'registry smoke test (every offered tool with {} arguments)' do
  # Pinned so new tools are covered automatically and a tool that stops
  # registering is caught: 101 offered when this floor was set (M9, 2026-12-15:
  # 105 registered, 4 mutating hidden). Same count and floor as CI's "Verify
  # tool registry" step; exact on purpose, five inspectors register one tool each.
  MIN_OFFERED_TOOLS = 101

  # Exception-style text that must never reach the LLM (case-insensitive).
  FORBIDDEN_ERROR_SUBSTRINGS = [
    'ToolParam', 'unhashable', 'unexpected return', 'LocalJumpError',
    'nil pointer', 'null reference', 'Object reference not set', 'IndexOutOfRange',
    'KeyError', 'AttributeError', 'TypeError', 'ValueError', 'ArgumentNull',
    'InvalidCast', 'StackTrace', 'Exception', 'undefined local variable',
    'NoMethodError', 'NameError', 'panic'
  ].freeze

  # Plain messages a tool may return when it needs input or a dependency.
  ALLOWED_ERROR_PATTERNS = [
    / is required\z/, / are required\z/,
    /\Ametric history is disabled: DEBUG_AGENT_METRICS_INTERVAL_SECONDS=0\z/,
    /not loaded/i, /not installed/i, /not available/i,
    /\ANo .* (registered|available)/i, /\ANeed at least \d+ snapshots/i,
    /\ANo addresses found for /
  ].freeze

  def error_of(result)
    result.is_a?(Hash) ? (result[:error] || result['error']) : nil
  end

  it 'offers at least the pinned number of tools' do
    expect(DebugAgent.registry.names.length).to be >= MIN_OFFERED_TOOLS
  end

  it 'returns no exception-style error from any offered tool' do
    DebugAgent.set_allow_mutating_tools(false)
    offenders = []

    DebugAgent.registry.names.each do |name|
      result = DebugAgent.registry.execute(name, {})
      error = error_of(result)
      next if error.nil?

      forbidden = FORBIDDEN_ERROR_SUBSTRINGS.find { |sub| error.to_s.downcase.include?(sub.downcase) }
      plain = ALLOWED_ERROR_PATTERNS.any? { |pattern| error.to_s.match?(pattern) }
      offenders << "#{name}: #{error.inspect}" if forbidden || !plain
    end

    expect(offenders).to be_empty
  end

  it 'answers a non-Hash argument hash gracefully (nil behaves like {})' do
    expect(error_of(DebugAgent.registry.execute('get_runtime_info', nil))).to be_nil
    expect(error_of(DebugAgent.registry.execute('get_metric_value', 'not a hash'))).to eq('name is required')
  end
end

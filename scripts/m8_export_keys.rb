# frozen_string_literal: true

# M8 step 2, rule K9: export the top-level result keys of every contracted tool.
#
# Not shipped in the gem (scripts/ is outside the gemspec's file list). Runs on
# a throwaway `git archive` export, offline, with the standard library and lib/:
#
#   M8_CONTRACTS=/path/to/contracts.json \
#   DEBUG_AGENT_KEYS_OUT=/path/to/ruby-debug-agent.json \
#   ruby -Ilib scripts/m8_export_keys.rb
#
# contracts.json is the leader's machine-readable copy of the contracts
# (docs/design/probes/m8/contracts.json). For every contract tool this port owns
# (its `ports` lists ruby-debug-agent) the script calls the tool once with the
# contract's `sample_args` (or `{}`) through the same path the engine uses:
#
#   Config.from_env -> DebugEngine -> execute_tool_calls -> run_single_tool_call
#     -> ToolRegistry#execute -> Sanitizer.sanitize -> ResultFormatter.format
#     -> the tool message in the session
#
# so redaction (M3) and the result budget (M6) are included, and writes
# {"<tool name>": ["top-level key", ...]} to the file named by
# DEBUG_AGENT_KEYS_OUT. A tool that did not answer with a JSON object (missing
# from the registry, raised, or a result that is not an object) is written as
# null. The keys are the keys of the object exactly as the model would receive
# it; nested keys are not listed.
#
# Exit code 0 when the file was written, 2 on a usage error, 1 when the
# library could not be loaded.

require 'fileutils'
require 'json'

def usage(reason)
  warn "m8_export_keys: #{reason}"
  warn 'usage: M8_CONTRACTS=<contracts.json> DEBUG_AGENT_KEYS_OUT=<file> ruby -Ilib scripts/m8_export_keys.rb'
  exit 2
end

contracts_path = ENV['M8_CONTRACTS'].to_s
out_path = ENV['DEBUG_AGENT_KEYS_OUT'].to_s
usage('M8_CONTRACTS is not set') if contracts_path.empty?
usage('DEBUG_AGENT_KEYS_OUT is not set') if out_path.empty?
usage("contracts file not found: #{contracts_path}") unless File.file?(contracts_path)

begin
  require 'debug_agent'
rescue LoadError => e
  warn "m8_export_keys: cannot load debug_agent (run with -Ilib from the repository root): #{e.message}"
  exit 1
end

PORT = 'ruby-debug-agent'.freeze

# A contract whose tool this port has under another name (the contract's
# `aliases`): the dump entry is the contract's name, measured through the
# port's tool. get_alloc_profile sites exist only with tracing on, so that
# alias is called with trace_sites: true (M8 step 3, leader's instruction).
ALIAS_EXTRA_ARGS = { 'get_alloc_profile' => { 'trace_sites' => true } }.freeze

contracts = JSON.parse(File.read(contracts_path))
owned = contracts.reject { |name, _| name.start_with?('_') }
                .select { |_, contract| Array(contract['ports']).include?(PORT) }

# The engine exactly as the middleware builds it: the mutating gate and the
# default tool timeout are applied to the global registry on construction.
engine = DebugAgent::DebugEngine.new(DebugAgent::Config.from_env)
registry = engine.tools
callback = DebugAgent::ChatCallback.new

dump = {}
owned.sort.each do |name, contract|
  tool_name = (contract['aliases'] || {})[PORT] || name
  tool = registry.get(tool_name)
  if tool.nil?
    warn "#{PORT}: #{name} is contracted but not registered (looked for #{tool_name})"
    dump[name] = nil
    next
  end

  args = contract['sample_args'].is_a?(Hash) ? contract['sample_args'] : {}
  args = args.merge(ALIAS_EXTRA_ARGS[name]) if ALIAS_EXTRA_ARGS.key?(name) && tool_name != name
  call = { 'id' => "call_#{name}", 'type' => 'function',
           'function' => { 'name' => tool_name, 'arguments' => JSON.generate(args) } }
  session = DebugAgent::ChatSession.new("m8-keys-#{name}", 0)

  content = begin
    engine.send(:execute_tool_calls, [call], session, callback)
    session.messages.select { |m| m['role'] == 'tool' }.last&.dig('content')
  rescue StandardError => e
    warn "#{PORT}: #{name} raised #{e.class}: #{e.message}"
    nil
  end

  keys = begin
    parsed = content.nil? ? nil : JSON.parse(content)
    parsed.is_a?(Hash) ? parsed.keys.sort : nil
  rescue JSON::ParserError
    nil
  end
  warn "#{PORT}: #{name} answered no JSON object (#{content.inspect[0, 80]})" if keys.nil?
  dump[name] = keys
  # An alias answer goes under the port's own tool name too: that is the name
  # check.py looks the entry up by.
  dump[tool_name] = keys if tool_name != name && !owned.key?(tool_name)
end

FileUtils.mkdir_p(File.dirname(File.expand_path(out_path)))
File.write(out_path, JSON.pretty_generate(dump) + "\n")
warn "#{PORT}: wrote #{dump.length} tools to #{out_path}"

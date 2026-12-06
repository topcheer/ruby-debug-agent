require 'spec_helper'

RSpec.describe DebugAgent::ChatSession do
  def msg(role)
    { 'role' => role, 'content' => 'x' }
  end

  describe 'history trimming' do
    it 'cuts at a user message boundary' do
      session = described_class.new('t', 4)
      # user, assistant(tool_calls), tool, user, assistant, tool
      [
        msg('user'),
        { 'role' => 'assistant', 'tool_calls' => [{ 'id' => '1' }] },
        msg('tool'),
        msg('user'),
        msg('assistant'),
        msg('tool')
      ].each { |m| session.add_message(m) }
      expect(roles(session.messages)).to eq('uat')
      expect(session.messages.first['role']).to eq('user')
    end

    it 'never leaves an orphaned tool result at the front' do
      session = described_class.new('t', 3)
      [msg('user'), msg('assistant'), msg('tool'), msg('user'), msg('assistant'), msg('tool')].each { |m| session.add_message(m) }
      expect(session.messages.first['role']).to eq('user')
      expect(roles(session.messages)).to eq('uat')
      expect(session.messages.length).to be <= 3
    end

    it 'keeps everything when there is no safe cut point' do
      session = described_class.new('t', 2)
      [msg('assistant'), msg('tool'), msg('assistant'), msg('tool')].each { |m| session.add_message(m) }
      expect(session.messages.length).to eq(4)
    end

    it 'is unlimited when max_history is 0' do
      session = described_class.new('t', 0)
      250.times { session.add_message(msg('user')) }
      expect(session.messages.length).to eq(250)
    end

    it 'defaults to 100 and treats nil as the default' do
      session = described_class.new('t')
      expect(session.max_history).to eq(DebugAgent::DEFAULT_MAX_HISTORY)
      expect(described_class.new('t', nil).max_history).to eq(DebugAgent::DEFAULT_MAX_HISTORY)
      250.times { session.add_message(msg('user')) }
      expect(session.messages.length).to eq(100)
    end
  end

  describe 'activity and usage' do
    it 'updates last_active_at on add and clear' do
      session = described_class.new('t')
      before_add = session.last_active_at
      session.add_message(msg('user'))
      expect(session.last_active_at).to be >= before_add
      session.last_active_at = Time.now - 100
      session.clear
      expect(session.last_active_at).to be > Time.now - 5
      expect(session.messages).to be_empty
    end

    it 'tracks cumulative completion tokens' do
      session = described_class.new('t')
      session.record_token_usage({ 'prompt_tokens' => 10, 'completion_tokens' => 3 })
      session.record_token_usage({ 'prompt_tokens' => 20, 'completion_tokens' => 4 })
      expect([session.current_context_tokens, session.cumulative_completion_tokens]).to eq([20, 7])
    end
  end
end

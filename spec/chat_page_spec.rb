require 'spec_helper'

RSpec.describe DebugAgent::ChatPage do
  let(:html) { described_class.render('/agent') }

  it 'reads the api key from the query string' do
    expect(html).to include("new URLSearchParams(location.search).get('api_key')")
  end

  it 'sends the key as a Bearer header on every /api fetch' do
    expect(html).to include("h['Authorization'] = 'Bearer ' + AGENT_KEY")
    expect(html.scan('headers: agentHeaders()').length).to eq(2)
    expect(html).not_to include("headers: {'Content-Type'")
    expect(html).to include("fetch(BASE_PATH + '/api/chat'")
    expect(html).to include("fetch(BASE_PATH + '/api/clear'")
  end
end

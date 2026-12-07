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

  # Tool, metric and env-var names are full of underscores. The renderer used to
  # turn get_build_info into get<em>build</em>info and __init__ into bold 'init'.
  it 'does not treat identifiers as emphasis' do
    expect(html).to include("t = t.replace(/(?<![\\w>])(__[A-Za-z0-9]+__)(?![\\w<])/g, '<code>$1</code>');")
    expect(html).to include("t = t.replace(/(?<![\\w>])__([^_]+)__(?!\\w)/g, '<strong>$1</strong>');")
    expect(html).to include("t = t.replace(/(?<![\\w>])_([^_]+)_(?!\\w)/g, '<em>$1</em>');")
    expect(html).not_to include("t = t.replace(/__([^_]+)__/g, '<strong>$1</strong>');")
    expect(html).not_to include('(?<!_)_([^_]+)_(?!_)/g')
  end
end

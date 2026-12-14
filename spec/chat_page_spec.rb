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

  describe 'M7 static assertions' do
    it 'B1: computes BASE_PATH on the client with no server placeholder' do
      matches = html.scan(/BASE_PATH\s*=\s*window\.location\.pathname\.replace\(\s*\/\\\/\+\$\/\s*,\s*''\s*\)/)
      expect(matches.length).to eq(1)
      expect(html).not_to match(/BASE_PATH\s*=\s*['"`]/)
      expect(html).not_to include('__BASE_PATH__')
    end

    it 'B2: render keeps its base_path signature while the page reads the path from the browser' do
      expect(described_class.render('/custom/prefix')).to eq(described_class.render('/agent'))
      expect(described_class.render).to eq(html)
    end

    it 'C1.1: creates an AbortController per send and passes signal to fetch' do
      expect(html).to include('new AbortController()')
      expect(html).to match(/\bsignal:\s/)
    end

    it 'C1.2: sets aria-label Stop generating and binds Escape to stop' do
      expect(html).to match(/aria-label="Stop generating"|'aria-label',\s*'Stop generating'|ariaLabel\s*=\s*'Stop generating'/)
      expect(html).to match(/['"]Escape['"]/)
    end

    it 'C1.3: appends the Stopped system notice' do
      expect(html).to match(/addSystemNotice\(\s*'Stopped'\s*\)/)
    end

    it 'U1: uses Send, Stop, and Stopping with U+2026 ellipsis' do
      expect(html).to match(/['"]Send['"]/)
      expect(html).to match(/['"]Stop['"]/)
      expect(html).to match(/Stopping(?:\u2026|\\u2026)/)
      expect(html).not_to include('Stopping...')
    end

    it 'U2: centralizes button state in setSendState with data-state and stopGeneration' do
      expect(html.scan('setSendState(').length).to be >= 2
      expect(html).to match(/data-state|dataset\.state/)
      expect(html.scan('stopGeneration(').length).to be >= 2
    end

    it 'C3.1: configures viewport with viewport-fit=cover and interactive-widget=resizes-content' do
      expect(html).to include('viewport-fit=cover')
      expect(html).to include('interactive-widget=resizes-content')
    end

    it 'C3.2: defines the 640px phone layout breakpoint with 100dvh, safe areas, 16px input and 44px button' do
      expect(html).to match(/@media\s*\(max-width:\s*640px\)/)
      expect(html).to include('100dvh')
      expect(html).to include('safe-area-inset-top')
      expect(html).to include('safe-area-inset-bottom')
      expect(html).to match(/font-size:\s*16px/)
      expect(html.scan('44px').length).to be >= 2
      expect(html).to include('.message-avatar')
    end

    it 'C3.3: listens to visualViewport resize to scroll to the bottom' do
      expect(html).to include('visualViewport')
    end

    it 'C3.4: keeps code blocks unwrapped with horizontal momentum scrolling' do
      expect(html).to match(/white-space:\s*pre\b/)
      expect(html).to match(/overflow-x:\s*auto/)
      expect(html).to match(/-webkit-overflow-scrolling:\s*touch/)
    end

    it 'C2.1: defines built-in highlight(code, lang)' do
      expect(html).to include('function highlight(code, lang)')
    end

    it 'C2.2 C2.6: includes all seven tok- classes in script and CSS' do
      %w[tok-k tok-s tok-n tok-c tok-t tok-l tok-f].each do |cls|
        expect(html).to include("'#{cls}'")
        expect(html).to include(".md pre code .#{cls} {")
      end
    end

    it 'C2.3: caps syntax highlighting at 20000 characters and highlights on finalize' do
      expect(html).to include('20000')
      expect(html).to include('renderMarkdown(currentAgentContent._rawText, true)')
    end

    it 'C3.5: ellipsizes tool names on one line and collapses overflow badges into +N' do
      expect(html).to include('text-overflow: ellipsis')
      expect(html).to include('function updateToolBadgesCollapse(')
      expect(html).to include('tool-badge-more')
      expect(html).to include('tool-badge-hidden')
    end
  end
end

# frozen_string_literal: true

RSpec.describe Necropsy::EmbeddedRuby do
  it 'preserves line numbers while removing markup and ERB comments' do
    source = <<~ERB
      <p>not_ruby</p>
      <%# hidden_call %>
      <%= visible_call %>
      <% object.perform! # ignored_comment_call %>
    ERB

    extracted = described_class.extract(source)

    expect(extracted.lines.length).to eq(source.lines.length)
    expect(extracted).not_to include('not_ruby', 'hidden_call', 'ignored_comment_call')
    expect(extracted.lines[2]).to include('visible_call')
    expect(described_class.call_names(source)).to contain_exactly('visible_call', 'object', 'perform!')
  end

  it 'keeps adjacent tags as separate statements' do
    source = '<%if ready?%><%=title%><%==subtitle%><%end%>'

    expect(described_class.call_names(source)).to contain_exactly('ready?', 'title', 'subtitle')
  end

  it 'recognizes Ruby inside a literal client-side tag and after an escaped closing delimiter' do
    source = '<%%= render(<%= title %>) %><%= "%%>" + suffix %>'

    expect(described_class.call_names(source)).to contain_exactly('title', '+', 'suffix')
    expect(described_class.extract(source)).to include('"%>"')
    expect(described_class.tag_open?('<%%= render(', continuing: false)).to be(false)
    expect(described_class.tag_open?('<%= "%%>" +', continuing: false)).to be(true)
  end

  it 'ignores escaped tags and ERB comments containing tag openers' do
    source = <<~ERB
      <%%= escaped_call %>
      <%# <%= commented_call %>
      <%- visible_call -%>
    ERB

    expect(described_class.call_names(source)).to contain_exactly('visible_call')
  end
end

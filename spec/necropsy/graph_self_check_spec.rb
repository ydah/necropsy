# frozen_string_literal: true

RSpec.describe Necropsy::GraphSelfCheck do
  it 'accepts a fully analyzed graph and its derived protocol sites' do
    source = <<~RUBY
      class Item
        def <=>(other) = 0
      end
      class Client
        def run = [Item.new].sort
      end
    RUBY

    with_project(files: { 'app/sample.rb' => source }, config: { cache: { enabled: false } }) do |root|
      report = Necropsy::Runner.new(root: root).analyze

      expect(described_class.new(report).call).to eq([])
      expect(described_class.new(report).validate!).to be(true)
    end
  end

  it 'rejects a resolution whose call site has been removed' do
    caller = node('Caller#run', owner: 'Caller', name: 'run')
    site = call_site(caller_id: caller.graph_id, message: 'render')
    graph = graph_with(nodes: [caller], call_sites: [site])
    resolution = Necropsy::Resolution.new(call_site_id: site.call_site_id, target_definition_ids: [], status: :complete)
    record = Necropsy::ResolutionRecord.new(resolution: resolution, producer: 'spec')
    graph.apply_result(analyzer_result(resolutions: [record]))
    check = described_class.new(report_with_findings([], graph: graph))

    expect(check.call).to eq([])

    graph.call_sites.delete(site)

    expect(check.call).to contain_exactly(
      { 'code' => 'resolution_call_site_missing', 'subject' => site.call_site_id }
    )
  end

  it 'rejects a derived call site without a resolution record' do
    caller = node('Caller#run', owner: 'Caller', name: 'run')
    derived = call_site(
      caller_id: caller.graph_id,
      message: 'to_s',
      metadata: { 'derived_from_call_site_id' => 'call:v1:parent' }
    )
    graph = graph_with(nodes: [caller], call_sites: [derived])
    report = report_with_findings([], graph: graph)

    expect(described_class.new(report).call).to include(
      'code' => 'derived_call_site_has_no_resolution', 'subject' => derived.call_site_id
    )
    expect { described_class.new(report).validate! }.to raise_error(
      Necropsy::GraphSelfCheck::Failure, /derived_call_site_has_no_resolution/
    )
  end
end

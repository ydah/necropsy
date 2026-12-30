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

  context 'when a stored edge is incomplete' do
    let(:graph) { graph_with(nodes: [node('A#run'), node('B#call')]) }
    let(:check) { described_class.new(report_with_findings([], graph: graph)) }
    let(:ids) { graph.store.physical_edges.fetch('A#run').fetch('B#call') }

    before { graph.add_edge('A#run', 'B#call', evidence) }

    it 'detects edges without evidence even though they disappear from the projection' do
      ids.clear
      expect(graph.edges).to be_empty
      expect(check.call).to contain_exactly('code' => 'edge_has_no_evidence', 'subject' => 'A#run->B#call')
    end

    it 'detects missing evidence even if another record still supports the edge' do
      ids << 'missing'
      expect(check.call).to contain_exactly('code' => 'edge_evidence_missing', 'subject' => 'A#run->B#call (missing)')
    end

    it 'detects a missing incoming edge and leaves the index untouched' do
      graph.store.incoming_edges.clear
      expect { check.validate! }.to raise_error(described_class::Failure, /incoming_edge_mismatch.*A#run->B#call/)
      expect(graph.store.incoming_edges).to be_empty
    end

    it 'detects stale incoming edges without a matching outgoing edge' do
      graph.store.physical_edges.clear
      expect(check.call).to contain_exactly('code' => 'incoming_edge_mismatch', 'subject' => 'A#run->B#call')
    end

    it 'detects a missing physical endpoint' do
      graph.store.physical_edges['A#run']['missing'] = ids
      graph.store.incoming_edges['missing'] = { 'A#run' => ids }
      expect(check.call).to contain_exactly('code' => 'edge_endpoint_missing', 'subject' => 'A#run->missing')
    end
  end

  it 'rejects a derived call with a resolution but no parent call site' do
    caller = node('Caller#run', owner: 'Caller', name: 'run')
    site = call_site(caller_id: caller.graph_id, message: 'respond_to?', metadata: { 'derived_from_call_site_id' => 'missing' })
    graph = graph_with(nodes: [caller], call_sites: [site])
    resolution = Necropsy::Resolution.new(call_site_id: site.call_site_id, target_definition_ids: [], status: :complete)
    record = Necropsy::ResolutionRecord.new(resolution: resolution, producer: 'spec')
    graph.apply_result(analyzer_result(resolutions: [record]))
    check = described_class.new(report_with_findings([], graph: graph))

    expect(check.call).to contain_exactly(
      { 'code' => 'derived_call_site_parent_missing', 'subject' => site.call_site_id }
    )
  end
end

# frozen_string_literal: true

RSpec.describe 'load-time calls without production roots' do
  let(:source) do
    <<~RUBY_SOURCE
      class Order
        def run = store
        def presence_only = presence_helper
        def observed_only = observed_helper
        private def store = :stored
        private def presence_helper = :ready
        private def observed_helper = :observed
        private def spare = :unused
      end

      Order.new.run
      Order.new.respond_to?(:presence_only)
    RUBY_SOURCE
  end

  def analyze(files = {}, config = {})
    with_project(
      files: { 'lib/order.rb' => source }.merge(files),
      config: { cache: { enabled: false } }.merge(config)
    ) { |root| Necropsy.analyze(root: root) }
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding] }
  end

  it 'protects actual load-time calls and their callees with the unrooted file as provenance' do
    report = analyze
    graph = report.graph
    unit = graph.nodes.fetch('file:lib/order.rb')
    run = graph.nodes.fetch('Order#run')
    results = findings(report)

    { 'Order#run' => unit.graph_id, 'Order#store' => run.graph_id }.each do |symbol, caller_id|
      provenance = include('load_unit_definition_id' => unit.graph_id, 'via_definition_id' => caller_id)
      result = results.fetch(symbol)
      expect(result).to have_attributes(classification: :blocked, actionability: :diagnostic)
      expect(result.blockers).to contain_exactly(have_attributes(kind: :uncertain_caller, metadata: provenance))
    end
    expect(results.fetch('Order#spare')).to have_attributes(classification: :unreachable, blockers: [])
    expect(graph.entry_points).to be_empty
    expect(report.reachability.runtime_paths).to be_empty
    expect(report.reachability.external_paths).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'leaves bodies referenced only by presence, observations and tests unprotected' do
    report = analyze(
      {
        'lib/check.rb' => <<~RUBY_SOURCE,
          class Check
            def run = test_helper
            private def test_helper = :tested
          end
        RUBY_SOURCE
        'spec/check_spec.rb' => 'Check.new.run',
        'coverage.yml' => "edges:\n  - caller_id: file:lib/order.rb\n    callee_id: Order#observed_only\n"
      },
      analyzers: { dynamic: { coverage: { source: 'coverage.yml' } } }
    )
    results = findings(report)

    %w[Order#presence_helper Order#observed_helper].each do |symbol|
      expect(results.fetch(symbol)).to have_attributes(classification: :unreachable, blockers: [])
    end
    expect(results.fetch('Check#test_helper')).to have_attributes(classification: :test_only_reachable, blockers: [])
    expect(report.graph.entry_points.map(&:domain).uniq).to eq([:test])
  end

  it 'continues to require activation evidence for unrelated files when a known production root exists' do
    report = analyze({ 'lib/probe.rb' => 'class Probe; def self.run = :ok; end' }, entry_points: { extra: ['Probe.run'] })

    %w[Order#run Order#store].each do |symbol|
      expect(findings(report).fetch(symbol)).to have_attributes(classification: :unreachable, blockers: [])
    end
  end
end

# frozen_string_literal: true

RSpec.describe 'unrooted file activation' do
  let(:job) do
    <<~'RUBY_SOURCE'
      class Job
        def perform = :called
        def self.alias_name
          prepare
          :run
        end
        def self.prepare = :ready
        def self.configure = :configured
        def self.spare = :unused
        def self.setup_later = :later

        def self.install(name)
          define_method(name) { Job.setup_later }
        end

        alias :"#{alias_name}" :perform
      end

      Job.configure

      class Caller
        def self.invoke = Job.new.run
      end
    RUBY_SOURCE
  end

  let(:inactive) do
    <<~RUBY_SOURCE
      class Inactive
        def self.entry = :called
        def self.setup = :ready
      end
      Inactive.setup
    RUBY_SOURCE
  end

  def analyze(files = {}, config = {})
    with_project(
      files: { 'lib/job.rb' => job, 'lib/inactive.rb' => inactive }.merge(files),
      config: { cache: { enabled: false } }.merge(config)
    ) { |root| Necropsy.analyze(root: root) }
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding] }
  end

  it 'protects explicit and implicit load-time calls with file and invocation provenance' do
    report = analyze({}, entry_points: { extra: ['Caller.invoke'] })
    graph = report.graph
    root = graph.nodes.fetch('file:lib/job.rb')
    caller = graph.nodes.fetch('Caller.invoke')
    results = findings(report)

    %w[Job.alias_name Job.configure Job.prepare].each do |symbol|
      finding = results.fetch(symbol)
      expect(finding).to have_attributes(classification: :blocked, actionability: :diagnostic)
      provenance = include('load_unit_definition_id' => root.graph_id, 'target_definition_id' => caller.graph_id)
      expect(finding.blockers).to contain_exactly(have_attributes(kind: :uncertain_caller, metadata: provenance))
      expect(report.reachability.runtime_paths).not_to have_key(finding.node.graph_id)
    end
    expect(report.reachability.runtime_paths).not_to have_key(root.graph_id)
    expect(graph).not_to be_edge_present(caller.graph_id, root.graph_id)
    expect(graph.entry_points.map(&:node_id)).not_to include(root.graph_id)
    %w[Job.spare Job.setup_later].each do |symbol|
      expect(results.fetch(symbol)).to have_attributes(classification: :unreachable)
    end
    expect(results.fetch('Inactive.setup')).to have_attributes(classification: :unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps load-time calls actionable after presence, observation and test-only references' do
    report = analyze(
      {
        'lib/probe.rb' => <<~RUBY_SOURCE,
          class Probe
            def self.run
              Inactive.respond_to?(:entry)
              Inactive.singleton_class.method_defined?(:entry)
            end
          end
        RUBY_SOURCE
        'lib/observed.rb' => inactive.gsub('Inactive', 'Observed'),
        'lib/tested.rb' => inactive.gsub('Inactive', 'Tested'),
        'spec/tested_spec.rb' => 'Tested.entry',
        'coverage.yml' => "edges:\n  - caller_id: Probe.run\n    callee_id: Observed.entry\n"
      },
      entry_points: { extra: ['Probe.run'] },
      analyzers: { dynamic: { coverage: { source: 'coverage.yml' } } }
    )

    %w[Inactive Observed Tested].each do |owner|
      expect(findings(report).fetch("#{owner}.setup")).to have_attributes(classification: :unreachable, blockers: [])
    end
  end

  it 'considers the file loaded when its only production root is a Rails callback block' do
    source = <<~RUBY
      class Work
        def self.execute = :active
        def self.spare = :unused
      end
      def helper = Work.execute
      class Controller < ApplicationController
        before_action { helper }
      end
    RUBY
    report = analyze({ 'app/controllers/controller.rb' => source }, frameworks: ['rails'])

    expect(findings(report).fetch('Work.execute')).to have_attributes(classification: :blocked)
    expect(findings(report).fetch('Work.spare')).to be_actionable
    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Work.execute').graph_id)
  end

  it 'protects a private load-time helper in an external API file' do
    source = <<~RUBY_SOURCE
      class API
        def self.run = :ready

        class << self
          private def setup = :loaded
        end

        setup
      end
    RUBY_SOURCE
    report = analyze({ 'lib/api.rb' => source }, analysis: { world: :library })
    graph = report.graph
    api = graph.nodes.fetch('API.run')
    setup = findings(report).fetch('API.setup')

    expect(report.reachability.external_paths).to have_key(api.graph_id)
    expect(report.reachability.external_paths).not_to have_key(setup.node.graph_id)
    expect(setup).to have_attributes(classification: :blocked, actionability: :diagnostic)
  end

  it 'retains rooted runtime paths under the all-roots policy' do
    report = analyze({}, entry_points: { extra: ['Caller.invoke'] }, analysis: { load_roots: :all })
    graph = report.graph
    root = graph.nodes.fetch('file:lib/job.rb')
    helper = graph.nodes.fetch('Job.alias_name')

    expect(report.reachability.runtime_paths.fetch(helper.graph_id)).to eq(root.graph_id)
    expect(graph.matching_blockers(helper.graph_id)).to be_empty
  end
end

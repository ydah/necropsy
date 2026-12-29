# frozen_string_literal: true

require 'necropsy/bench/finding_facts'

RSpec.describe 'uncertain caller protection' do
  let(:jobs) do
    <<~RUBY
      class Job
        def call
          perform
          respond_to?(:ready?)
        end

        private def perform; setup; end
        private def setup
          return if @configured

          @configured = true
          perform
        end
        private def spare; end
        def ready?; readiness; end
        private def readiness; end
      end

      class OtherJob
        def call; end
      end
    RUBY
  end

  let(:dispatch) { 'class Caller; def self.run(handler); handler.call; end; end' }

  def analyze(files, **config)
    with_project(files: { 'lib/job.rb' => jobs }.merge(files), config: {
      cache: { enabled: false }, resolution: { ambiguity_limit: 1 }
    }.merge(config)) do |root|
      return Necropsy.analyze(root: root)
    end
  end

  def findings(report)
    report.findings.to_h { |candidate| [candidate.node.symbol_id, candidate] }
  end

  it 'blocks known callees transitively while leaving runtime reachability unchanged' do
    report = analyze({ 'lib/caller.rb' => dispatch }, entry_points: { extra: ['Caller.run'] })
    graph = report.graph
    job = graph.nodes.fetch('Job#call')
    site = graph.call_sites.find { |call| call.caller_id == graph.nodes.fetch('Caller.run').graph_id }
    results = findings(report)

    %w[Job#perform Job#setup].each do |symbol|
      result = results.fetch(symbol)
      expect(result).to have_attributes(
        classification: :blocked, analysis_completeness: :partial, actionability: :diagnostic,
        reachability_state: :unknown
      )
      blocker = have_attributes(
        kind: :uncertain_caller, scope_kind: :definition, scope_value: result.node.graph_id,
        metadata: include('call_site_id' => site.call_site_id, 'target_definition_id' => job.graph_id)
      )
      expect(result.blockers).to contain_exactly(blocker)
      expect(report.reachability.runtime_paths).not_to have_key(result.node.graph_id)
    end
    expect(graph.edges_from(site.caller_id)).not_to have_key(job.graph_id)
    expect(results.fetch('Job#spare')).to have_attributes(classification: :unreachable)
    expect(results.fetch('Job#readiness')).to have_attributes(classification: :unreachable)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'explains the unresolved call in diagnostics and benchmark findings' do
    report = analyze({ 'lib/caller.rb' => dispatch }, entry_points: { extra: ['Caller.run'] })
    payload = Necropsy::Diagnostics.new(report).why_not('Job#setup')

    expect(payload.fetch('unknown_or_partial_blockers')).to contain_exactly(include('kind' => 'uncertain_caller'))
    expect(Necropsy::Bench::FindingFacts.unknown?(findings(report).fetch('Job#setup'))).to be(true)
  end

  it 'follows nested unresolved calls through a cycle with the immediate dispatch provenance' do
    source = <<~RUBY
      class Worker
        def call(job); forward(job); end
        private def forward(job); job.execute(self); end
      end

      class Task
        def execute(worker)
          worker.call(self)
          prepare
        end

        private def prepare; end
        private def spare; end
      end

      class OtherTask
        def execute(worker); end
      end
    RUBY
    report = analyze({ 'lib/worker.rb' => source, 'lib/caller.rb' => dispatch }, entry_points: { extra: ['Caller.run'] })
    graph = report.graph
    caller = graph.nodes.fetch('Worker#forward')
    target = graph.nodes.fetch('Task#execute')
    site = graph.call_sites.find { |call| call.caller_id == caller.graph_id && call.message == 'execute' }
    results = findings(report)

    expect(results.fetch('Task#prepare')).to have_attributes(classification: :blocked, actionability: :diagnostic)
    provenance = include(
      'call_site_id' => site.call_site_id, 'caller_id' => caller.graph_id,
      'target_definition_id' => target.graph_id, 'via_definition_id' => target.graph_id
    )
    expect(results.fetch('Task#prepare').blockers).to contain_exactly(have_attributes(kind: :uncertain_caller, metadata: provenance))
    expect(results.fetch('Task#spare')).to have_attributes(classification: :unreachable)
    expect(graph.edges_from(caller.graph_id)).not_to have_key(target.graph_id)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'does not propagate uncertainty from dead callers or runtime method-presence or visibility checks' do
    presence = <<~RUBY
      class Caller
        def self.check(handler)
          Job.method_defined?(:call)
          handler.respond_to?(:call)
        end
      end
    RUBY
    report = analyze(
      { 'lib/caller.rb' => "#{dispatch}\n#{presence}" },
      entry_points: { extra: ['Caller.check'] }
    )
    results = findings(report)

    expect(results.fetch('Job#call')).to have_attributes(classification: :blocked)
    expect(results.fetch('Job#perform')).to have_attributes(classification: :unreachable)
    expect(results.fetch('Job#setup')).to have_attributes(classification: :unreachable)
  end

  it 'does not infer that a caller runs just because a runtime presence check names it' do
    source = <<~RUBY
      class Caller
        def self.check
          Adapter.new.respond_to?(:route)
        end

        def self.invoke(handler)
          Adapter.new.route(handler)
        end
      end

      class Adapter
        def route(handler); handler.call; end
      end
    RUBY
    files = { 'lib/caller.rb' => source }
    presence_only = analyze(files, entry_points: { extra: ['Caller.check'] })
    with_invocation = analyze(files, entry_points: { extra: ['Caller.check', 'Caller.invoke'] })

    expect(findings(presence_only).fetch('Job#perform')).to have_attributes(classification: :unreachable)
    expect(findings(with_invocation).fetch('Job#perform')).to have_attributes(classification: :blocked)
  end

  it 'does not propagate uncertainty from a test-only caller' do
    report = analyze({ 'lib/caller.rb' => dispatch, 'spec/job_spec.rb' => 'Caller.run(Job.new)' })
    caller_id = report.graph.nodes.fetch('Caller.run').graph_id

    expect(report.reachability.test_paths).to have_key(caller_id)
    expect(report.reachability.runtime_paths).not_to have_key(caller_id)
    expect(findings(report).fetch('Job#perform')).to have_attributes(classification: :test_only_reachable, blockers: [])
  end

  it 'does not treat an observed-only path to a caller as a production invocation' do
    coverage = <<~YAML
      edges:
        - caller_id: Caller.start
          callee_id: Caller.run
    YAML
    report = analyze(
      { 'lib/caller.rb' => "#{dispatch}\nclass Caller; def self.start; end; end", 'coverage.yml' => coverage },
      entry_points: { extra: ['Caller.start'] },
      analyzers: { dynamic: { coverage: { source: 'coverage.yml' } } }
    )
    caller_id = report.graph.nodes.fetch('Caller.run').graph_id

    expect(report.reachability.runtime_paths).to have_key(caller_id)
    expect(findings(report).fetch('Job#perform')).to have_attributes(classification: :unreachable, blockers: [])
  end

  it 'keeps independently reachable helpers out of the diagnostics' do
    report = analyze(
      { 'lib/caller.rb' => dispatch },
      entry_points: { extra: ['Caller.run', 'Job#setup'] }
    )
    graph = report.graph
    helper_id = graph.nodes.fetch('Job#perform').graph_id

    expect(report.reachability.runtime_paths).to have_key(helper_id)
    expect(graph.matching_blockers(helper_id)).to be_empty
    expect(findings(report)).not_to have_key('Job#perform')
  end

  it 'protects private dispatch targets of an external API' do
    source = <<~RUBY
      class Provider
        def self.invoke(handler); handler.send(:execute); end
        private def execute; prepare; end
        private def prepare; end
      end

      class AnotherProvider
        private def execute; end
      end
    RUBY
    report = analyze(
      { 'lib/provider.rb' => source },
      analysis: { world: :library }, analyzers: { static: %i[name_resolution cha] }
    )
    graph = report.graph
    caller_id = graph.nodes.fetch('Provider.invoke').graph_id
    helper_id = graph.nodes.fetch('Provider#prepare').graph_id

    expect(report.reachability.external_paths).to have_key(caller_id)
    expect(report.reachability.external_paths).not_to have_key(helper_id)
    expect(findings(report).fetch('Provider#prepare')).to have_attributes(classification: :blocked)
  end

  it 'propagates uncertainty from a reference-only script' do
    script = "#!/usr/bin/env ruby\nhandler = ARGV.first\nhandler.call\n"
    report = analyze({ 'exe/dispatch' => script }, paths: { analyze: ['lib/**'], reference: ['**/*'] })

    expect(report.graph.source_domains.fetch('exe/dispatch')).to eq(:reference)
    expect(findings(report).fetch('Job#perform')).to have_attributes(classification: :blocked)
  end
end

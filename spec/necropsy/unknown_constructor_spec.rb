# frozen_string_literal: true

RSpec.describe 'Unknown constructor dispatch' do
  let(:definitions) do
    <<~RUBY
      class Job
        private def initialize(value)
          @result = prepare(value)
        end

        private def prepare(value) = value
        private def spare; end
        attr_reader :result
      end

      class Zero
        private def initialize; unused; end
        private def unused; end
      end

      class Named
        private def initialize(thing:); end
      end

      class Custom
        def self.new(value) = value
        private def initialize(value); end
      end

      class PrivateFactory
        def self.new(value); super; end
        private_class_method :new
        private def initialize(value); end
      end

      module JobSetup
        private def initialize(value); end
      end

      class Delegating
        include JobSetup
        def self.new(value); super(value); end
      end

      class Launcher
        def self.invoke(factory); factory.new(4).result; end
        def self.inspect_only(factory); factory.respond_to?(:new); end
        def self.literal; Named.new(thing: 4); end
      end
    RUBY
  end

  def analyze(entry, files = {})
    config = { cache: { enabled: false }, entry_points: { extra: Array(entry) }, resolution: { ambiguity_limit: 1 } }
    with_project(files: { 'lib/jobs.rb' => definitions }.merge(files), config: config) { |root| Necropsy.analyze(root: root) }
  end

  def findings(report)
    report.findings.to_h { |result| [result.node.symbol_id, result] }
  end

  it 'protects compatible initializers and their callees without adding a call edge or witness' do
    report = analyze('Launcher.invoke')
    results = findings(report)
    caller = report.graph.nodes.fetch('Launcher.invoke')
    site = report.graph.call_sites.find { |call| call.caller_id == caller.graph_id && call.message == 'new' }

    %w[Job#initialize Job#prepare JobSetup#initialize].each do |symbol|
      result = results.fetch(symbol)
      expect(result).to have_attributes(classification: :blocked, actionability: :diagnostic)
      expect(result.blockers).to contain_exactly(
        have_attributes(kind: :uncertain_caller, metadata: include('call_site_id' => site.call_site_id))
      )
      expect(report.graph.edges_from(caller.graph_id)).not_to have_key(result.node.graph_id)
      expect(report.reachability.witness(result.node.graph_id)).to be_nil
    end

    %w[Job#spare Zero#initialize Zero#unused Named#initialize Custom#initialize PrivateFactory#initialize].each do |symbol|
      expect(results.fetch(symbol)).to be_actionable
    end
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'activates constructor protection in a possible target of another unresolved call' do
    source = <<~RUBY
      class Caller
        def self.start(worker, factory); worker.process(factory); end
      end

      class Worker
        def process(factory); factory.new(4); end
      end

      class OtherWorker
        def process(factory); end
      end
    RUBY

    report = analyze('Caller.start', { 'lib/caller.rb' => source })

    expect(findings(report).fetch('Job#prepare')).to have_attributes(classification: :blocked)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps initializers when dynamic lookup prevents proving constructor delegation' do
    report = analyze('Launcher.invoke', { 'lib/dynamic.rb' => 'class Job; def method_missing(name, *args); super; end; end' })
    results = findings(report)

    expect(results.fetch('Job#initialize').classification).to eq(:blocked)
    expect(results.fetch('Job#prepare').classification).to eq(:blocked)
    expect(results.fetch('Job#spare')).to be_actionable
  end

  it 'skips a test call, a dead caller, a presence check, and a call with a known receiver' do
    report = analyze(%w[Launcher.inspect_only Launcher.literal], { 'spec/job_spec.rb' => 'factory = ARGV.first; factory.new(4)' })

    expect(findings(report).fetch('Job#initialize')).to be_actionable
    expect(findings(report).fetch('Job#prepare')).to be_actionable
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Named#initialize').graph_id)
  end
end

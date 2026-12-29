# frozen_string_literal: true

RSpec.describe 'method references with runtime names' do
  def analyze(invocation, entry: 'Job.run', tests: nil)
    source = <<~RUBY
      class Job
        def self.run(name); #{invocation}; end
        def perform; Setup.run; end
        protected def restricted; end
        private def hidden; Setup.hide; end
        private_class_method def self.spare; end
      end

      class Setup
        def self.run; prepare; end
        def self.hide = :hidden
        private_class_method def self.prepare = :ready
      end

      class Unrelated
        def perform; end
      end
    RUBY
    files = { 'lib/jobs.rb' => source }
    files['spec/jobs_spec.rb'] = tests if tests
    config = { entry_points: { extra: Array(entry) }, cache: { enabled: false } }
    with_project(files: files, config: config) do |root|
      return Necropsy.analyze(root: root)
    end
  end

  def classifications(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  {
    'public_instance_method(name).bind_call(new)' => %i[dynamic_unbound_method unreachable],
    'Job.instance_method(name).bind(new).call' => %i[dynamic_unbound_method blocked],
    'Job.new.public_method(name).call' => %i[dynamic_dispatch unreachable],
    'Job.new.method(name).call' => %i[dynamic_dispatch blocked]
  }.each do |invocation, (kind, nonpublic)|
    it "protects callbacks selected through #{invocation}" do
      report = analyze(invocation)
      graph = report.graph
      caller = graph.nodes.fetch('Job.run')
      callback = graph.nodes.fetch('Job#perform')
      helper = graph.nodes.fetch('Setup.prepare')
      expect(classifications(report)).to include(
        'Job#perform' => :blocked, 'Setup.run' => :blocked, 'Setup.prepare' => :blocked,
        'Job#restricted' => nonpublic, 'Job#hidden' => nonpublic, 'Setup.hide' => nonpublic,
        'Job.spare' => :unreachable, 'Unrelated#perform' => :unreachable
      )
      expect(graph.matching_blockers(callback)).to contain_exactly(have_attributes(kind: kind))
      provenance = include('target_definition_id' => callback.graph_id, 'caller_id' => caller.graph_id)
      expect(graph.matching_blockers(helper)).to contain_exactly(have_attributes(kind: :uncertain_caller, metadata: provenance))
      expect(graph.edges_from(caller.graph_id)).not_to have_key(callback.graph_id)
      expect(report.reachability.runtime_paths).not_to have_key(helper.graph_id)
    end
  end

  it 'keeps a bound lookup with an unknown receiver unscoped' do
    report = analyze('external_job.public_method(name).call')

    expect(classifications(report)).to include('Job#perform' => :unreachable, 'Setup.prepare' => :unreachable)
    expect(report.graph.blockers.map(&:kind)).not_to include(:dynamic_dispatch)
  end

  it 'keeps runtime presence checks from invoking the queried methods' do
    report = analyze('Job.new.respond_to?(name)')

    expect(classifications(report)).to include('Setup.prepare' => :unreachable)
    expect(report.graph.matching_blockers('Setup.prepare')).to be_empty
  end

  it 'keeps test-only and dead lookup callers from protecting production callbacks' do
    tests = <<~RUBY
      Job.run(:perform)
      Job.new.public_method(ENV.fetch('ACTION')).call
    RUBY
    report = analyze('public_instance_method(name).bind_call(new)', entry: nil, tests: tests)

    caller_id = report.graph.nodes.fetch('Job.run').graph_id
    expect(report.reachability.test_paths).to have_key(caller_id)
    expect(report.reachability.runtime_paths).not_to have_key(caller_id)
    expect(classifications(report)).to include('Setup.prepare' => :unreachable)
    expect(report.graph.matching_blockers('Setup.prepare')).to be_empty
    expect(report.graph.matching_blockers('Job#perform', caller_domain: :test)).to contain_exactly(
      have_attributes(kind: :dynamic_dispatch, metadata: include('original_message' => 'public_method'))
    )
  end
end

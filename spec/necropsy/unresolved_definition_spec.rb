# frozen_string_literal: true

RSpec.describe 'method definitions on unresolved receivers' do
  def analyze(definition, file: 'lib/install.rb')
    source = <<~RUBY
      class Job
        def hook = base_value
        private def base_value = :base
        def spare = :unused
        private def support = prepare
        private def prepare = :ready
        def self.fetch = load_default
        private_class_method def self.load_default = :value
      end
    RUBY
    files = { 'lib/job.rb' => source, file => definition }
    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      return Necropsy.analyze(root: root)
    end
  end

  [
    'def hook(arg = Job.fetch); support; end',
    'def receiver.hook(arg = Job.fetch); support; end',
    'receiver.define_singleton_method(:hook) { |arg = Job.fetch| support }'
  ].each do |definition|
    it "limits uncertainty to the name and possible body calls for #{definition}" do
      report = analyze(definition)
      findings = report.findings.to_h { |finding| [finding.node.symbol_id, finding] }

      expect(findings.fetch('Job#spare')).to be_actionable
      expect(findings.fetch('Job#hook').blockers).to include(
        have_attributes(kind: :dynamic_singleton_definition, scope_kind: :message, scope_value: 'hook')
      )
      %w[Job#support Job#prepare Job.fetch Job.load_default].each do |id|
        expect(findings.fetch(id)).to have_attributes(classification: :blocked)
      end
    end
  end

  it 'preserves global uncertainty for a computed name' do
    report = analyze('receiver.define_singleton_method(name) { support }')
    expect(report.graph.matching_blockers('Job#spare')).to include(
      have_attributes(kind: :dynamic_singleton_definition, scope_kind: :global)
    )
  end

  it 'follows super into possible base implementations and their private helpers' do
    report = analyze('def receiver.hook; super; end')
    expect(report.graph.matching_blockers('Job#base_value')).to include(have_attributes(kind: :uncertain_caller))
  end

  it 'visits numbered block bodies without treating _1 as a default argument' do
    report = analyze('receiver.define_singleton_method(:hook) { support if _1 }')
    expect(report.graph.matching_blockers('Job#prepare')).to include(have_attributes(kind: :uncertain_caller))
  end

  it 'targets the singleton table when only the name is unknown' do
    report = analyze('Job.define_singleton_method(name) { fetch }')
    expect(report.graph.matching_blockers('Job.fetch')).to include(have_attributes(kind: :dynamic_singleton_definition))
    expect(report.graph.matching_blockers('Job#spare')).to be_empty
  end

  it 'does not activate test-only method bodies in production' do
    report = analyze('def receiver.hook(arg = Job.fetch); support; end', file: 'spec/install_spec.rb')
    expect(report.findings.to_h { |f| [f.node.symbol_id, f.classification] }).to include(
      'Job#prepare' => :test_only_reachable, 'Job.load_default' => :test_only_reachable
    )
  end
end

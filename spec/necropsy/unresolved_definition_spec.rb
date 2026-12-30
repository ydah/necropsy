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

  it 'keeps calls made by same-name bodies defined on the same line' do
    report = analyze('a = Object.new; b = Object.new; def a.hook; :a; end; def b.hook; Job.fetch; end')
    expect(report.graph.matching_blockers('Job.load_default')).to include(have_attributes(kind: :uncertain_caller))
  end

  [
    'Job.new.define_singleton_method(name) { support }',
    'class Job; def install(name); define_singleton_method(name) { support }; end; end; Job.new.install(name)'
  ].each do |definition|
    it "uses the instance method table for #{definition}" do
      report = analyze(definition)
      expect(report.graph.matching_blockers('Job#hook')).to include(have_attributes(kind: :dynamic_singleton_definition))
      expect(report.graph.matching_blockers('Job#prepare')).not_to be_empty
      expect(report.graph.matching_blockers('Job.fetch')).to be_empty
    end
  end

  [
    'Job.new.define_singleton_method(:hook) { super() }',
    'def (Job.new).hook; super; end',
    'class Job; def install; def self.hook; super; end; end; end; Job.new.install'
  ].each do |definition|
    it "does not invent a class method for #{definition}" do
      report = analyze(definition)
      expect(report.graph.nodes['Job.hook']).to be_nil
      expect(report.graph.matching_blockers('Job#hook')).to include(have_attributes(kind: :dynamic_singleton_definition))
      expect(report.graph.matching_blockers('Job#base_value')).not_to be_empty
      expect(report.graph.matching_blockers('Job#spare')).to be_empty
    end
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

  it 'protects transitive calls through super in a computed definition' do
    source = <<~RUBY
      class Utility
        def self.called = :active
        def self.spare = :unused
      end
      class Job
        def self.hook = Utility.called
      end
      class Child < Job; end
      Child.define_singleton_method(name) { super() }
    RUBY
    graph = analyze(source).graph
    expect(graph.matching_blockers('Utility.called')).to include(have_attributes(kind: :uncertain_caller))
    expect(graph.matching_blockers('Utility.spare')).to be_empty
  end

  it 'retains broad protection for a proc rebound to an unknown receiver' do
    source = <<~RUBY
      class Installer
        def install(obj)
          obj.define_singleton_method(:hook, -> { support })
        end
        def support = :other
      end
    RUBY
    expect(analyze(source).graph.matching_blockers('Job#support')).to include(
      have_attributes(kind: :dynamic_singleton_definition, scope_kind: :global)
    )
  end

  it 'does not activate test-only method bodies in production' do
    report = analyze('def receiver.hook(arg = Job.fetch); support; end', file: 'spec/install_spec.rb')
    expect(report.findings.to_h { |f| [f.node.symbol_id, f.classification] }).to include(
      'Job#prepare' => :test_only_reachable, 'Job.load_default' => :test_only_reachable
    )
  end

  %w[send __send__ public_send].each do |dispatch|
    it "binds a singleton definition installed through #{dispatch}" do
      report = analyze(<<~RUBY, file: 'bin/run.rb')
        Job.#{dispatch}(:define_singleton_method, :perform) { fetch }
        Job.perform
      RUBY
      graph = report.graph
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      %w[Job.perform Job.fetch Job.load_default].each do |id|
        expect(report.reachability.runtime_paths).to have_key(graph.nodes.fetch(id).graph_id)
      end
      expect(graph.matching_blockers('Job#spare')).to be_empty
    end
  end

  [
    ['[1].map(&converter)', 'to_proc', '->(v) { v }'],
    ['Array(converter)', 'to_ary', '[]'],
    ['for value in converter; value; end', 'each', 'yield(1)'],
    ['[*converter]', 'to_a', '[]'],
    ['{**converter}', 'to_hash', '{}']
  ].each do |operation, method, implementation|
    it "retains #{method} in a singleton method with a dynamic name" do
      report = analyze(<<~RUBY, file: 'bin/run.rb')
        class Job
          def #{method} = #{implementation}
        end
        name = :hook
        Job.define_singleton_method(:"new_\#{name}") do
          converter = Job.new
          #{operation}
        end
        Job.new_hook
      RUBY
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include("Job##{method}")
      expect(report.graph.matching_blockers('Job#spare')).to be_empty
    end
  end
end

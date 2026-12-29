# frozen_string_literal: true

RSpec.describe 'method presence checks' do
  def analyze(source)
    with_project(files: { 'lib/job.rb' => source }, config: { entry_points: { extra: ['Caller.run'] } }) do |root|
      return Necropsy.analyze(root: root)
    end
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  it 'protects an override when removing it would expose an inherited method of the queried visibility' do
    source = <<~RUBY
      class Base
        private def run; end
        private def local; end
        def self.deliver; end
      end
      class Job < Base
        def run; end
        def local; end
        private_class_method def self.deliver; end
      end
      class Caller
        def self.run
          [Job.private_method_defined?(:run), Job.singleton_class.public_method_defined?(:deliver),
           Job.private_method_defined?(:local, false)]
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq([false, false, false])
    sandbox::Job.remove_method(:run, :local)
    sandbox::Job.singleton_class.remove_method(:deliver)
    expect(sandbox::Caller.run).to eq([true, true, false])
    expect(findings(analyze(source))).to include(
      'Job#run' => :blocked, 'Job.deliver' => :blocked, 'Job#local' => :unreachable
    )
  end

  it 'protects definitions Ruby reports present without treating their bodies as executed' do
    source = <<~RUBY
      class Base
        protected def run; end
        def inherited_job; end
        def inherited_nil; end
      end
      class Job < Base
        def perform; downstream; end
        private def downstream; end
        private def internal; end
        def self.perform; end
        private def hidden; end
        protected def restricted; end
        def visible; end
      end
      class Caller
        def self.run
          [Job.method_defined?(:perform), Job.method_defined?(:run), Job.private_method_defined?("internal"),
           Job.public_method_defined?(:inherited_job, false), Job.method_defined?(:inherited_nil, nil),
           Job.method_defined?(:hidden), Job.public_method_defined?(:restricted), Job.protected_method_defined?(:visible)]
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox.const_get(:Caller).run).to eq([true, true, true, false, false, false, false, false])
    with_project(files: { 'lib/job.rb' => source }, config: { entry_points: { extra: ['Caller.run'] } }) do |root|
      2.times do
        report = Necropsy.analyze(root: root)
        expect(findings(report)).to eq(
          'Job#perform' => :blocked, 'Base#run' => :blocked, 'Job#internal' => :blocked,
          'Job#downstream' => :unreachable, 'Job.perform' => :unreachable, 'Base#inherited_job' => :unreachable,
          'Base#inherited_nil' => :unreachable, 'Job#hidden' => :unreachable, 'Job#restricted' => :unreachable,
          'Job#visible' => :unreachable
        )
        checked = report.findings.find { |finding| finding.node.symbol_id == 'Job#perform' }
        expect(checked.actionability).to eq(:diagnostic)
        expect(checked.blockers).to contain_exactly(have_attributes(kind: :method_presence, message: 'perform'))
      end
    end
  end

  it 'uses known receivers, finite names and module lookup chains including a singleton class' do
    report = analyze(<<~RUBY)
      module Commands
        protected def mixed; end
        def skipped; end
      end
      class Job
        include Commands
        def start; end
        def stop; end
        def other; end
        def self.start; end
        private_class_method def self.build; end
        private def build; end
      end
      class Child < Job
        def start; end
      end
      class Caller
        def self.run(flag)
          klass = Job
          name = flag ? :start : :stop
          klass.public_method_defined?(name, false)
          Job.protected_method_defined?(:mixed, flag)
          Job.method_defined?(:skipped, false)
          klass.singleton_class.private_method_defined?(:build)
        end
      end
    RUBY

    expect(findings(report)).to eq(
      'Commands#mixed' => :blocked, 'Commands#skipped' => :unreachable, 'Job#start' => :blocked, 'Job#stop' => :blocked,
      'Job#other' => :unreachable, 'Job.start' => :unreachable, 'Job.build' => :blocked,
      'Job#build' => :unreachable, 'Child#start' => :unreachable
    )
  end

  it 'uses the known name or receiver to bound a dynamic check and keeps ordinary predicate dispatch' do
    report = analyze(<<~RUBY)
      class Job
        def self.public_method_defined?(name); super; end
        def run; end
        private def hidden; end
        def self.run; end
      end
      class Task
        private def run; end
        private def other; end
        private_class_method def self.run; end
      end
      class Caller
        def self.run(klass, name)
          Job.public_method_defined?(name)
          klass.private_method_defined?(:run)
          klass.method_defined?(name)
        end
      end
    RUBY

    expect(findings(report)).to eq(
      'Job#run' => :blocked, 'Job#hidden' => :unreachable, 'Job.run' => :unreachable,
      'Task#run' => :blocked, 'Task#other' => :unreachable, 'Task.run' => :unreachable
    )
    expect(report.graph.uncertainties('Caller.run')).not_to be_empty
  end

  it 'keeps test-only predicates diagnostic and handles implicit checks in class bodies' do
    files = {
      'lib/job.rb' => 'class Job; def work; end; def other; end; method_defined?(:work); end',
      'spec/job_spec.rb' => 'Job.method_defined?(:other)'
    }
    with_project(files: files) do |root|
      report = Necropsy.analyze(root: root)
      expect(findings(report)).to eq('Job#work' => :blocked, 'Job#other' => :unreachable)
      expect(report.graph.matching_blockers('Job#other', caller_domain: :test)).to include(have_attributes(kind: :method_presence))
    end
  end

  it 'keeps distinct checks on one line and limits a direct singleton check to singleton definitions' do
    report = analyze(<<~RUBY)
      class Base
        protected def prepare; end
        def run; end
      end
      class Job < Base
        def self.run; end
        private_class_method def self.skip; end
      end
      class Caller
        def self.run(klass)
          Job.protected_method_defined?(:prepare, false) || Job.protected_method_defined?(:prepare)
          klass.singleton_class.method_defined?(:run, false)
          klass.singleton_class.method_defined?(:skip)
        end
      end
    RUBY

    expect(findings(report)).to eq(
      'Base#prepare' => :blocked, 'Base#run' => :unreachable, 'Job.run' => :blocked, 'Job.skip' => :unreachable
    )
  end
end

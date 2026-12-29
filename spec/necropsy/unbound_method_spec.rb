# frozen_string_literal: true

RSpec.describe 'unbound method references' do
  def analyze(source, limit: 4)
    config = {
      cache: { enabled: false },
      entry_points: { extra: ['Caller.run'] },
      resolution: { ambiguity_limit: limit }
    }
    with_project(files: { 'app/job.rb' => source }, config: config) do |root|
      return Necropsy.analyze(root: root)
    end
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  it 'preserves ordinary dispatch when a class overrides the lookup API' do
    source = <<~RUBY
      class Job
        def self.instance_method(name); new; end
        def bind(obj); self; end
        def call; end
        def bind_call(obj); end
      end
      class Other
        def call; end
      end
      class Caller
        def self.run
          Job.instance_method(:callback).bind(Job.new).call
          Job.instance_method(:callback).bind_call(Job.new)
        end
      end
    RUBY

    expect(findings(analyze(source)).keys).not_to include('Job#bind', 'Job#call', 'Job#bind_call')
    expect(findings(analyze(source, limit: 1))).to include('Job#call' => :blocked)
  end

  it 'resolves a local alias when the class is declared in a later file' do
    files = {
      'lib/caller.rb' => 'class Caller; def self.run; klass = Job; klass.instance_method(:work); end; end',
      'lib/job.rb' => 'class Job; private def work; end; def self.work; end; end'
    }
    with_project(files: files, config: { entry_points: { extra: ['Caller.run'] } }) do |root|
      2.times do
        expect(findings(Necropsy.analyze(root: root))).to eq('Job.work' => :unreachable)
      end
    end
  end

  it 'keeps singleton targets when the object providing the singleton class is unknown' do
    source = <<~RUBY
      class Job
        private_class_method def self.run_job; end
      end
      class Task
        def self.run_job; end
      end
      class Caller
        def self.run(klass)
          klass.singleton_class.instance_method(:run_job).bind_call(klass)
        end
      end
    RUBY

    expect(findings(analyze(source))).to be_empty
    expect(findings(analyze(source, limit: 1))).to eq('Job.run_job' => :blocked, 'Task.run_job' => :blocked)
  end

  it 'does not fall through an unresolved inner constant to a class of the same name' do
    source = <<~RUBY
      class TARGET
        def run; end
        def self.work; end
      end
      class Job
        def run; end
        def self.work; end
      end
      class Caller
        TARGET = [Job].first
        def self.run
          TARGET.instance_method(:run).bind_call(Job.new)
          TARGET.singleton_class.instance_method(:work).bind_call(Job)
        end
      end
    RUBY

    expect(findings(analyze(source))).to be_empty
    expect(findings(analyze(source, limit: 1))).to include('Job#run' => :blocked, 'Job.work' => :blocked)
  end

  it 'follows aliases of singleton classes and keeps dynamic lookup on their own ancestors' do
    report = analyze(<<~RUBY)
      module Actions
        def work; end
      end
      class Job
        class << self
          include Actions
          def send_job; end
          def perform; end
        end
        def work; end
        def send_job; end
        def perform; end
      end
      class Caller
        def self.run(name)
          klass = Job
          metaclass = Job.singleton_class
          klass.singleton_class.instance_method(:send_job).bind_call(klass)
          metaclass.instance_method(:perform).bind_call(Job)
          Job.singleton_class.instance_method(name)
        end
      end
    RUBY

    expect(findings(report)).to eq(
      'Actions#work' => :blocked, 'Job#work' => :unreachable,
      'Job#send_job' => :unreachable, 'Job#perform' => :unreachable
    )
  end

  it 'protects methods looked up through a constant alias or made public in a subclass' do
    report = analyze(<<~RUBY)
      class Base
        private def hidden; end
      end
      class Job < Base
        public :hidden
      end
      class Task
        private def run_job; end
        private def hidden; end
      end
      class Unrelated
        private def hidden; end
      end
      SOURCE = Task
      class Caller
        def self.run(name)
          Job.public_instance_method(:hidden).bind_call(Job.new)
          SOURCE.instance_method(name)
        end
      end
    RUBY

    expect(findings(report)).to include(
      'Task#run_job' => :blocked, 'Base#hidden' => :blocked, 'Task#hidden' => :blocked, 'Unrelated#hidden' => :unreachable
    )
  end

  it 'distinguishes namespaced constant aliases from absolute ones' do
    report = analyze(<<~RUBY)
      class Job
        def root; end
        def nested; end
      end
      module Queueing
        class Job
          def root; end
          def nested; end
        end
        LOCAL = Job
        ROOT = ::Job
      end
      class Caller
        def self.run
          Queueing::LOCAL.instance_method(:nested)
          Queueing::ROOT.instance_method(:root)
        end
      end
    RUBY

    expect(findings(report)).to eq('Job#nested' => :unreachable, 'Queueing::Job#root' => :unreachable)
  end

  it 'keeps only the finite receiver classes when a local contains one of several classes' do
    report = analyze(<<~RUBY)
      class First
        private def deliver; end
      end
      class Second
        def deliver; end
      end
      class Unrelated
        def deliver; end
      end
      class Caller
        def self.run(flag)
          receiver = flag ? First : Second
          receiver.instance_method(:deliver)
        end
      end
    RUBY

    expect(findings(report)).to eq('Unrelated#deliver' => :unreachable)
  end

  it 'keeps a dynamic name scoped to the receiver lookup chain and visibility' do
    report = analyze(<<~RUBY)
      class Base
        private def inherited; end
      end
      class Job < Base
        def perform; end
        def self.perform; end
      end
      class SubJob < Job
        def only_on_child; end
      end
      class Task
        def visible; end
        private def hidden; end
      end
      class Caller
        def self.run(name)
          klass = Task
          [Job.instance_method(name), klass.public_instance_method(name)]
        end
      end
    RUBY

    expect(findings(report)).to eq(
      'Base#inherited' => :blocked, 'Job#perform' => :blocked, 'Task#visible' => :blocked,
      'Job.perform' => :unreachable, 'Task#hidden' => :unreachable, 'SubJob#only_on_child' => :unreachable
    )
  end

  it 'looks up instance methods when binding a callback, even with a same-name singleton method' do
    report = analyze(<<~RUBY)
      class Job
        def self.perform; end
        private def perform(arg); end
        def public_work; end
      end
      class Unrelated
        def self.bind; end
        def self.bind_call; end
        def self.call; end
      end
      class Caller
        def self.run
          Job.instance_method(:perform).bind_call(Job.new, :arg)
          Job.public_instance_method("public_work").bind(Job.new).call
        end
      end
    RUBY

    expect(findings(report)).to eq(
      'Job.perform' => :unreachable, 'Unrelated.bind' => :unreachable,
      'Unrelated.bind_call' => :unreachable, 'Unrelated.call' => :unreachable
    )
    graph = report.graph
    %w[bind_call call].each do |name|
      invocation = graph.call_sites.find { |site| site.message == name }
      expected = name == 'call' ? 'Job#public_work' : 'Job#perform'
      expect(graph.method_lookup(invocation).targets.map(&:symbol_id)).to eq([expected])
      expect(graph.resolve_call_site(invocation, rta: true).map(&:symbol_id)).to eq([expected])
      expect(graph.resolution_records(invocation.call_site_id).map { |record| record.resolution.target_definition_ids.length }).to eq([1, 1, 1])
    end
  end

  it 'respects public visibility with dynamic lookup and does not synthesize method_missing' do
    report = analyze(<<~RUBY)
      class Job
        private def hidden; end
        protected def shared; end
        def method_missing(name, *args); end
      end
      class Caller
        def self.run
          [Job.public_instance_method(:hidden), Job.public_instance_method(:shared), Job.instance_method(:missing)]
        end
      end
    RUBY

    expect(findings(report)).to include(
      'Job#hidden' => :unreachable, 'Job#shared' => :unreachable, 'Job#method_missing' => :unreachable
    )
  end

  it 'uses a known class in a local variable and preserves real singleton lookups' do
    report = analyze(<<~RUBY)
      class Job
        def self.perform; end
        def self.register; end
        def perform; end
        def register; end
      end
      class Other
        def perform; end
      end
      class Caller
        def self.run
          klass = Job
          [klass.instance_method(:perform), Job.singleton_class.instance_method(:register)]
        end
      end
    RUBY

    expect(findings(report)).to eq('Job.perform' => :unreachable, 'Job#register' => :unreachable, 'Other#perform' => :unreachable)
  end

  it 'resolves inherited and mixed-in targets without an observed allocation' do
    report = analyze(<<~RUBY)
      module Tasks
        protected def deliver; end
      end
      class Base
        private def perform; end
      end
      class Job < Base
        include Tasks
      end
      class Caller
        def self.run(flag)
          name = flag ? :perform : :deliver
          Job.instance_method(name)
        end
      end
    RUBY

    expect(findings(report)).to be_empty
    references = report.graph.call_sites.select { |site| site.metadata['symbol_reference'] }
    expect(references.map(&:message)).to contain_exactly('deliver', 'perform')
    references.each do |site|
      records = report.graph.resolution_records(site.call_site_id)
      expect(records.map(&:producer).map(&:to_s)).to contain_exactly('name_resolution', 'cha', 'rta')
      expect(records.map { |record| record.resolution.target_definition_ids.length }).to eq([1, 1, 1])
    end
  end

  it 'uses the implicit class receiver and rejects private and protected public lookups' do
    report = analyze(<<~RUBY)
      class Caller
        def self.run
          [instance_method(:work), self.public_instance_method(:visible),
           public_instance_method(:hidden), public_instance_method(:shared)]
        end
        private def work; end
        def visible; end
        private def hidden; end
        protected def shared; end
        def self.work; end
      end
    RUBY

    expect(findings(report)).to eq(
      'Caller#hidden' => :unreachable, 'Caller#shared' => :unreachable, 'Caller.work' => :unreachable
    )
  end

  it 'limits unresolved lookups to eligible instance methods' do
    source = <<~RUBY
      class Caller
        def self.run(klass)
          [klass.instance_method(:work), klass.public_instance_method(:finish)]
        end
      end
      class Job
        def self.work; end
        private def work; end
        def finish; end
      end
      class Other
        def work; end
        private def finish; end
      end
    RUBY

    excluded = { 'Job.work' => :unreachable, 'Other#finish' => :unreachable }
    expect(findings(analyze(source))).to eq(excluded)
    expect(findings(analyze(source, limit: 1))).to eq(
      excluded.merge('Job#work' => :blocked, 'Job#finish' => :blocked, 'Other#work' => :blocked)
    )
  end
end

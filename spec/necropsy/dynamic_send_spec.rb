# frozen_string_literal: true

RSpec.describe 'dynamic send with a known receiver' do
  def analyze(source, entry: 'Caller.run', tests: nil)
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

  it 'protects possible private targets and their callees through an implicit instance receiver' do
    report = analyze(<<~RUBY)
      class Helper
        def self.prepare; end
      end
      class Job
        def dispatch(name); send(name); end
        private def work; Helper.prepare; end
        def self.work; end
      end
      class Other
        def work; end
      end
      class Caller
        def self.run(name); Job.new.dispatch(name); end
      end
    RUBY

    expect(classifications(report)).to include(
      'Job#work' => :blocked, 'Helper.prepare' => :blocked, 'Job.work' => :unreachable, 'Other#work' => :unreachable
    )
    graph = report.graph
    expect(graph.matching_blockers('Job#work')).to contain_exactly(
      have_attributes(kind: :dynamic_dispatch, metadata: include('original_message' => 'send'))
    )
    payload = Necropsy::Diagnostics.new(report).why_not('Job#work')
    expect(payload.fetch('unknown_or_partial_blockers')).to contain_exactly(include('kind' => 'dynamic_dispatch'))
    expect(graph.matching_blockers('Helper.prepare')).to contain_exactly(have_attributes(kind: :uncertain_caller))
    expect(graph.edges_from(graph.nodes.fetch('Job#dispatch').graph_id)).to be_empty
    expect(graph.uncertainties(graph.nodes.fetch('Job#dispatch').graph_id)).to include('Dynamic dispatch at lib/jobs.rb:5')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'protects inherited and subclass singleton dispatch targets through self' do
    source = <<~RUBY
      class Job
        def self.dispatch(name); self.__send__(name); end
        private_class_method def self.prepare; :prepared; end
      end
      class Child < Job
        private_class_method def self.work; :worked; end
        def work; end
      end
      class Caller
        def self.run(name); Child.dispatch(name); end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run(:prepare)).to eq(:prepared)
    expect(sandbox::Caller.run(:work)).to eq(:worked)
    expect(classifications(analyze(source))).to include(
      'Job.prepare' => :blocked, 'Child.work' => :blocked, 'Child#work' => :unreachable
    )
  end

  it 'limits public_send on exact receiver aliases to the public methods on their lookup chains' do
    report = analyze(<<~RUBY)
      class Base
        def prepare; end
        def self.prepare; end
      end
      class Job < Base
        private def hidden; end
        protected def restricted; end
        private_class_method def self.hidden; end
      end
      class Child < Job
        def extra; end
        def self.extra; end
      end
      class Caller
        def self.run(name)
          target = Job.new
          target.public_send(name)
          klass = Job
          klass.public_send(name)
        end
      end
    RUBY

    expect(classifications(report)).to include(
      'Base#prepare' => :blocked, 'Base.prepare' => :blocked,
      'Job#hidden' => :unreachable, 'Job#restricted' => :unreachable, 'Job.hidden' => :unreachable,
      'Child#extra' => :unreachable, 'Child.extra' => :unreachable
    )
  end

  it 'protects targets on both instance and singleton hosts of a module' do
    report = analyze(<<~RUBY)
      module Dispatch
        def dispatch(name); self.send(name); end
      end
      class InstanceJob
        include Dispatch
        private def work; end
        def self.work; end
      end
      class SingletonJob
        extend Dispatch
        private_class_method def self.work; end
        def work; end
      end
      class Child < InstanceJob
        private def prepare; end
      end
      class Caller
        def self.run(name)
          Child.new.dispatch(name)
          SingletonJob.dispatch(name)
        end
      end
    RUBY

    expect(classifications(report)).to include(
      'InstanceJob#work' => :blocked, 'SingletonJob.work' => :blocked, 'Child#prepare' => :blocked,
      'InstanceJob.work' => :unreachable, 'SingletonJob#work' => :unreachable
    )
  end

  it 'keeps literal and finite names exact and unknown receivers unscoped' do
    report = analyze(<<~RUBY)
      class Job
        def prepare; end
        def start; end
        def stop; end
        def spare; end
      end
      class Caller
        def self.run(flag, receiver, unknown_name)
          Job.new.public_send(:prepare)
          name = flag ? :start : :stop
          Job.new.send(name)
          receiver.send(unknown_name)
        end
      end
    RUBY

    expect(classifications(report)).to eq('Job#spare' => :unreachable)
    expect(report.graph.blockers.map(&:kind)).not_to include(:dynamic_dispatch)
  end

  it 'keeps test source diagnostic and does not propagate dispatch from an unreachable caller' do
    report = analyze(<<~RUBY, entry: nil, tests: 'TestJob.new.send(name)')
      class Helper
        def self.prepare; end
      end
      class Job
        def work; Helper.prepare; end
      end
      class TestJob
        def work; end
      end
      class Caller
        def self.run(name); Job.new.send(name); end
      end
    RUBY

    expect(classifications(report)).to include(
      'Job#work' => :blocked, 'Helper.prepare' => :unreachable, 'TestJob#work' => :unreachable
    )
    expect(report.graph.matching_blockers('TestJob#work', caller_domain: :test)).to contain_exactly(
      have_attributes(kind: :dynamic_dispatch)
    )
  end
end

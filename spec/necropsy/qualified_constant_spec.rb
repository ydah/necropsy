# frozen_string_literal: true

RSpec.describe 'qualified constant receivers' do
  def analyze(source)
    config = { cache: { enabled: false }, entry_points: { extra: ['Caller.run'] } }
    with_project(files: { 'lib/job.rb' => source }, config: config) do |root|
      Necropsy.analyze(root: root)
    end
  end

  def findings(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  it 'uses the write site nesting for the value of both qualified and absolute assignments' do
    source = <<~RUBY
      module Registry; end
      module Setup
        class Worker
          def perform = :worker
          def other = :unused
        end
        class Backup
          def perform = :backup
        end
        ::Registry::JOB = Worker
        Registry::BACKUP = Backup
      end
      class Caller
        def self.run
          [Registry::JOB.method_defined?(:perform), Registry::BACKUP.public_method_defined?(:perform)]
        end
      end
    RUBY

    expect(findings(analyze(source))).to eq(
      'Setup::Worker#perform' => :blocked, 'Setup::Backup#perform' => :blocked, 'Setup::Worker#other' => :unreachable
    )
  end

  it 'resolves a namespace alias before looking up its nested constants' do
    source = <<~RUBY
      module Registry
        module Reports
          class Worker
            def perform = :worker
            def self.build = :worker
            def other = :unused
          end
        end
      end
      Jobs = Registry
      class Caller
        def self.run
          [Jobs::Reports::Worker.instance_method(:perform), Jobs::Reports::Worker.build]
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run.first.owner).to eq(sandbox::Registry::Reports::Worker)
    report = analyze(source)
    build = report.graph.call_sites.find { |site| site.message == 'build' }
    expect(report.graph.method_lookup(build).targets.map(&:symbol_id)).to eq(['Registry::Reports::Worker.build'])
    expect(findings(report)).to eq('Registry::Reports::Worker#other' => :unreachable)
  end

  it 'uses inherited constants through a qualified constructor' do
    source = <<~RUBY
      class Worker
        private def initialize = :ready
        def perform = :worker
      end
      class Base
        JOB = Worker
      end
      class Child < Base; end
      class Caller
        class Other
          def perform = :unused
        end
        JOB = Other
        def self.run
          Child::JOB.new.perform
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to eq(:worker)
    expect(findings(analyze(source))).to eq('Caller::Other#perform' => :unreachable)
  end

  it 'does not use a superclass constant when a mixin can shadow it' do
    source = <<~RUBY
      class Worker
        def perform = :worker
      end
      class Other
        def perform = :other
      end
      module Jobs
        JOB = Worker
      end
      class Base
        JOB = Other
      end
      class Child < Base
        include Jobs
      end
      class Caller
        def self.run
          Child::JOB.method_defined?(:perform)
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Child::JOB).to eq(sandbox::Worker)
    expect(findings(analyze(source))).to include('Worker#perform' => :blocked)
  end

  it 'uses the first lexical binding of the qualifier and supports an explicit top-level qualifier' do
    source = <<~RUBY
      module Registry
        class Worker
          def outer = :outer
          def inner = :unused
        end
      end
      class Caller
        class LocalBase
          class Worker
            def outer = :unused
            def inner = :inner
          end
        end
        class Registry < LocalBase; end
        def self.run
          [Registry::Worker.method_defined?(:inner), ::Registry::Worker.method_defined?(:outer)]
        end
      end
    RUBY

    expect(findings(analyze(source))).to eq(
      'Caller::LocalBase::Worker#inner' => :blocked, 'Registry::Worker#outer' => :blocked,
      'Caller::LocalBase::Worker#outer' => :unreachable, 'Registry::Worker#inner' => :unreachable
    )
  end

  it 'uses a known local namespace instead of a same-named top-level constant' do
    source = <<~RUBY
      module Registry
        class Worker
          def perform = :worker
        end
      end
      class Worker
        def perform = :unused
      end
      class Caller
        def self.run
          registry = Registry
          registry::Worker.method_defined?(:perform)
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to be(true)
    expect(findings(analyze(source))).to eq('Registry::Worker#perform' => :blocked, 'Worker#perform' => :unreachable)
  end

  it 'preserves ambiguity when a qualified constant has conflicting assignments' do
    source = <<~RUBY
      module Registry; end
      class Original
        def perform = :original
      end
      class Replacement
        def perform = :replacement
        def other = :unused
      end
      Registry::JOB = Original
      Registry::JOB = Replacement
      class Caller
        def self.run
          Registry::JOB.method_defined?(:perform)
        end
      end
    RUBY

    expect(findings(analyze(source))).to eq(
      'Original#perform' => :blocked, 'Replacement#perform' => :blocked, 'Replacement#other' => :unreachable
    )
  end

  it 'does not narrow an unknown qualifier to a same-named top-level constant' do
    source = <<~RUBY
      module Registry
        class Worker
          def perform = :worker
          def other = :unused
        end
      end
      class Worker
        def perform = :root
      end
      class Caller
        def self.run(registry)
          registry::Worker.method_defined?(:perform)
        end
      end
    RUBY

    expect(findings(analyze(source))).to eq(
      'Registry::Worker#perform' => :blocked, 'Worker#perform' => :blocked,
      'Registry::Worker#other' => :unreachable
    )
  end

  it 'accounts for a write with a dynamic qualifier without losing unrelated constants' do
    source = <<~RUBY
      class Worker
        def perform = :worker
        def other = :unused
      end
      module Registry; end
      registry = Registry
      registry::JOB = Worker
      class Caller
        def self.run
          Registry::JOB.method_defined?(:perform)
        end
      end
    RUBY

    sandbox = Module.new
    sandbox.module_eval(source)
    expect(sandbox::Caller.run).to be(true)
    expect(findings(analyze(source))).to eq('Worker#perform' => :blocked, 'Worker#other' => :unreachable)
  end
end

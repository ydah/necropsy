# frozen_string_literal: true

RSpec.describe 'interpolated method aliases' do
  def analyze(source, invocation)
    files = { 'lib/job.rb' => source, 'bin/run' => "#!/usr/bin/env ruby\nrequire_relative '../lib/job'\n#{invocation}\n" }
    with_project(files: files, config: { cache: { enabled: false } }) { |root| Necropsy.analyze(root: root) }
  end

  def classifications(report)
    report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
  end

  it 'visits the alias name expression and protects only the known private target and its callees' do
    source = <<~'RUBY_SOURCE'
      class Job
        def self.alias_name = :run

        private def perform = Helper.prepare
        private def unused = :unused
        alias :"#{alias_name}" :perform
      end

      class Helper
        def self.prepare = :ready
      end

      class Other
        def perform = :unrelated
      end
    RUBY_SOURCE

    report = analyze(source, 'Job.new.send(:run)')

    expect(report.graph.file_statuses.fetch('lib/job.rb')).to eq(:complete)
    expect(report.graph.call_sites).to include(have_attributes(message: 'alias_name'))
    expect(report.graph.definitions_for('Job#run')).to be_empty
    expect(classifications(report)).to eq(
      'Job#perform' => :blocked,
      'Helper.prepare' => :blocked,
      'Job#unused' => :unreachable,
      'Other#perform' => :unreachable
    )
  end

  it 'scopes an interpolated original name to the inherited instance method table' do
    source = <<~'RUBY_SOURCE'
      class Base
        private def perform = :ready
      end

      class Job < Base
        def self.original_name = :perform
        def self.spare = :unused
        alias :run :"#{original_name}"
      end

      class Other
        def perform = :unrelated
      end
    RUBY_SOURCE

    report = analyze(source, 'Job.new.send(:run)')

    expect(report.graph.call_sites).to include(have_attributes(message: 'original_name'))
    expect(report.graph.definitions_for('Job#run')).to be_empty
    expect(classifications(report)).to eq(
      'Base#perform' => :blocked,
      'Job.spare' => :unreachable,
      'Other#perform' => :unreachable
    )
  end

  it 'protects the private singleton target of alias_method with a computed name' do
    source = <<~RUBY_SOURCE
      class Job
        def self.alias_name = :run
        private def perform = :unused

        class << self
          private def perform = Helper.prepare
        end

        singleton_class.alias_method alias_name, :perform
      end

      class Helper
        def self.prepare = :ready
      end
    RUBY_SOURCE

    report = analyze(source, 'Job.send(:run)')

    expect(report.graph.definitions_for('Job.run')).to be_empty
    expect(classifications(report)).to eq(
      'Job.perform' => :blocked,
      'Helper.prepare' => :blocked,
      'Job#perform' => :unreachable
    )
  end

  it 'protects the initializer and its callees through a computed alias for Class#new' do
    source = <<~'RUBY_SOURCE'
      class Job
        def self.alias_name = :build

        class << self
          alias :"#{Job.alias_name}" new
        end
      end

      class Derived < Job
        private def initialize = Helper.prepare
        private def unused = :unused
      end

      class Helper
        def self.prepare = :ready
      end
    RUBY_SOURCE

    report = analyze(source, 'Derived.build')

    expect(report.graph.definitions_for('Job.build')).to be_empty
    expect(classifications(report)).to eq(
      'Derived#initialize' => :blocked,
      'Helper.prepare' => :blocked,
      'Derived#unused' => :unreachable
    )
  end

  it 'keeps a partial scan when Prism recovers an alias with a missing name' do
    source = <<~RUBY_SOURCE
      class Job
        def retained = :ready
        alias :copy @invalid
      end
    RUBY_SOURCE

    with_project(files: { 'lib/job.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)

      expect(scan.file_statuses.fetch('lib/job.rb')).to eq(:recovered)
      expect(scan.source_errors).not_to be_empty
      expect(scan.nodes.map(&:symbol_id)).to include('Job#retained')
      expect(scan.nodes.map(&:symbol_id)).not_to include('Job#copy')
    end
  end
end

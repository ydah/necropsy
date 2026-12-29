# frozen_string_literal: true

RSpec.describe 'Constructors delegating to super' do
  it 'rechecks delegation when an analyzer adds a super site after the first lookup' do
    constructor = node('Job.new', owner: 'Job', kind: :singleton_method)
    initializer = node('Job#initialize', owner: 'Job')
    site = call_site(
      caller_id: 'Caller#run', message: 'initialize', receiver_kind: :instance, receiver_name: 'Job',
      metadata: { 'implicit_from' => 'new' }
    )
    graph = graph_with(
      nodes: [constructor, initializer, node('Caller#run', owner: 'Caller')],
      call_sites: [site], class_infos: [class_info('Job')]
    )
    expect(graph.method_lookup(site).targets).to be_empty

    delegation = call_site(caller_id: constructor.graph_id, message: 'new', receiver_kind: :super)
    graph.apply_result(analyzer_result(derived_call_sites: [delegation]))

    expect(graph.method_lookup(site).targets).to eq([initializer])
  end

  it 'retains a private initializer and its calls when a singleton new forwards arguments' do
    source = <<~RUBY
      #!/usr/bin/env ruby
      class Job
        def self.new(value)
          super
        end

        private def initialize(value) = setup(value)
        private def setup(value) = value
        private def unused = nil
      end
      Job.new(:payload)
    RUBY

    with_project(files: { 'bin/work' => source }, config: { cache: { enabled: false } }) do |root|
      result = Necropsy.analyze(root: root)

      expect(result.findings.map { |finding| finding.node.symbol_id }).to contain_exactly('Job#unused')
    end
  end

  it 'uses the receiver of an inherited new and the arguments passed to super through a branch of class aliases' do
    source = <<~RUBY
      #!/usr/bin/env ruby
      class Parent
        def self.new
          super(payload: :ready)
        end

        private def initialize(payload:) = :unused
      end
      class Job < Parent
        private def initialize(payload:) = setup(payload)
        private def setup(value) = value
      end
      class Other < Parent
        private def initialize(payload:) = :unused
      end
      class Factory < Parent
        def self.new = Object.new
        private def initialize(payload:) = :unused
      end
      JOB = Job
      target = ENV['JOB'] ? JOB : Factory
      target.new
    RUBY

    with_project(files: { 'bin/work' => source }, config: { cache: { enabled: false } }) do |root|
      result = Necropsy.analyze(root: root)
      graph = result.graph
      site = graph.call_sites.find { |call| call.message == 'initialize' && call.metadata.key?('receiver_value_fact') }

      expect(graph.method_lookup(site).targets.map(&:symbol_id)).to eq(['Job#initialize'])
      expect(result.findings.map { |finding| finding.node.symbol_id }).to contain_exactly(
        'Parent#initialize', 'Other#initialize', 'Factory#initialize'
      )
    end
  end

  it 'follows a conditional super from an extended module and through a second new implementation' do
    source = <<~RUBY
      #!/usr/bin/env ruby
      module Wrapper
        def new(value)
          super(value) if value
        end
      end

      class Parent
        def self.new(value)
          super()
        end
      end
      class Job < Parent
        extend Wrapper

        private def initialize = setup
        private def setup = :ready
      end
      class Other < Parent
        extend Wrapper

        private def initialize = :unused
      end
      Job.new(:payload)
    RUBY

    with_project(files: { 'bin/work' => source }, config: { cache: { enabled: false } }) do |root|
      result = Necropsy.analyze(root: root)

      expect(result.findings.map { |finding| finding.node.symbol_id }).to contain_exactly('Other#initialize')
    end
  end

  it 'stops a super call at a new implementation that returns a different object' do
    source = <<~RUBY
      #!/usr/bin/env ruby
      class Parent
        def self.new = Result.allocate
      end
      class Job < Parent
        def self.new = super
        private def initialize = :unused
        def perform = :unused
      end
      class Result
        def perform = :actual
      end
      Job.new.perform
    RUBY

    with_project(files: { 'bin/work' => source }, config: { cache: { enabled: false } }) do |root|
      result = Necropsy.analyze(root: root)
      graph = result.graph
      initialize_call = graph.call_sites.find { |site| site.message == 'initialize' }
      perform_call = graph.call_sites.find { |site| site.message == 'perform' }

      expect(graph.method_lookup(initialize_call).targets).to be_empty
      expect(graph.method_lookup(perform_call)).not_to be_complete
      expect(graph.method_lookup(perform_call).targets.map(&:symbol_id)).to include('Result#perform')
      expect(result.findings.map { |finding| finding.node.symbol_id }).to include('Job#initialize')
    end
  end
end

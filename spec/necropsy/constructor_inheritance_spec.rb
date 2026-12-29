# frozen_string_literal: true

RSpec.describe 'Constructors on inherited receivers' do
  def analyze(source)
    with_project(files: { 'bin/work' => "#!/usr/bin/env ruby\n#{source}" }, config: { cache: { enabled: false } }) do |root|
      Necropsy.analyze(root: root)
    end
  end

  def findings_for(source)
    analyze(source).findings.map { |finding| finding.node.symbol_id }
  end

  it 'reaches the subclass initializer from a class method using a relative new' do
    source = <<~RUBY
      class Parent
        def self.create = new
        def self.build = self.new
      end
      class Job < Parent
        private def initialize = setup
        private def setup = :ready
      end
      class Task < Parent
        private def initialize = configure
        private def configure = :ready
      end
      Job.create
      Task.build
    RUBY

    expect(findings_for(source)).to be_empty
  end

  it 'reaches a class initializer from a factory in an extended module' do
    source = <<~RUBY
      module Factory
        def build = self.new
      end
      class Parent
        extend Factory
      end
      class Job < Parent
        private def initialize = setup
        private def setup = :ready
      end
      Job.build
    RUBY

    expect(findings_for(source)).to be_empty
  end

  it 'follows a subclass constructor override reached through an inherited factory' do
    source = <<~RUBY
      class Parent
        def self.build = new
        def self.new = :parent
      end
      class Job < Parent
        private_class_method def self.new = prepare
        private_class_method def self.prepare = :ready
        private def initialize = :unused
      end
      Job.build
    RUBY

    expect(findings_for(source)).to contain_exactly('Job#initialize')
  end

  it 'keeps a constant new in an inherited factory bound to the named class' do
    source = <<~RUBY
      class Parent
        def self.build = Parent.new
        private def initialize = :ready
      end
      class Job < Parent
        private def initialize = :unused
      end
      Job.build
    RUBY

    expect(findings_for(source)).to contain_exactly('Job#initialize')
  end

  it 'keeps initialization and its downstream calls when the superclass is unknown' do
    source = <<~RUBY
      class Parent; end
      class Job < [Parent].first
        private def initialize = setup
        private def setup = :ready
      end
      Job.new
    RUBY

    expect(findings_for(source)).to be_empty
  end

  it 'keeps an initializer as a possible target under dynamic class changes' do
    source = <<~RUBY
      module Behavior; end
      class Job
        include [Behavior].first
        private def initialize = setup
        private def setup = :ready
      end
      class Task
        private def initialize(value) = configure(value)
        private def configure(value) = value
      end
      body = 'def self.new; super(:ready); end'
      Task.class_eval(body)
      Job.new
      Task.new
    RUBY

    result = analyze(source)
    graph = result.graph
    sites = graph.call_sites.select(&:synthetic_initialize?).to_h { |site| [site.receiver_name, site] }
    %w[Job Task].each do |owner|
      lookup = graph.method_lookup(sites.fetch(owner))
      expect(lookup.status).to eq(:partial)
      expect(lookup.targets.map(&:symbol_id)).to include("#{owner}#initialize")
    end
    expect(result.findings).to be_empty
  end

  it 'reaches initialization through an alias of a custom new that calls super' do
    source = <<~RUBY
      class Parent
        class << self
          def new = super(:payload)
          alias build new
          def new = :override
        end
      end
      class Job < Parent
        private def initialize(value) = setup(value)
        private def setup(value) = value
      end
      Job.build
    RUBY

    result = analyze(source)
    expect(result.findings.map(&:node)).to contain_exactly(have_attributes(symbol_id: 'Parent.new', line: 6))
  end

  it 'starts super after the inherited constructor captured by an alias' do
    source = <<~RUBY
      class Base
        def self.new = super(:payload)
      end
      class Parent < Base
        class << self
          alias build new
        end
      end
      class Job < Parent
        def self.new = :unused
        private def initialize(value) = setup(value)
        private def setup(value) = value
      end
      Job.build
    RUBY

    result = analyze(source)
    graph = result.graph
    call = graph.call_sites.find(&:synthetic_initialize?)

    expect(graph.method_lookup(call).targets.map(&:symbol_id)).to eq(['Job#initialize'])
    expect(result.findings.map(&:node)).to contain_exactly(have_attributes(symbol_id: 'Job.new'))
  end
end

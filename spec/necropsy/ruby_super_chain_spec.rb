# frozen_string_literal: true

RSpec.describe 'Ruby super lookup' do
  def analyze(files)
    with_project(files: files) { |root| Necropsy.analyze(root: root) }
  end

  it 'continues singleton lookup through Class, Module and their mixins' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module Factory
        def create = helper
        def helper = :made
      end
      class Class
        include Factory
        def describe = :description
      end
      class Module
        def register = :ok
      end
      class Host
        def self.create = super
        def self.describe = super
        def self.register = super
      end
      Host.create
      Host.describe
      Host.register
    RUBY
    expect(report.findings).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'checks inherited singleton methods before Class even without a scanned Object' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class BasicObject
        def self.fetch = :inherited
      end
      class Class
        def fetch = :shadowed
      end
      class Host; end
      Host.fetch
    RUBY
    expect(report.findings.map { |finding| finding.node.symbol_id }).to eq(['Class#fetch'])
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'reaches Object and Kernel on class objects and BasicObject on instances' do
    report = analyze('bin/run.rb' => <<~RUBY)
      class Object
        def ident = :object
      end
      module Kernel
        def log = :logged
      end
      class BasicObject
        def core = :basic
      end
      class Host
        def self.ident = super
        def self.log = super
        def core = super
      end
      Host.ident
      Host.log
      Host.new.core
    RUBY
    expect(report.findings).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps the implicit Kernel mixin when Object is outside the scan' do
    report = analyze('bin/run.rb' => <<~RUBY)
      module Kernel
        def dispatch = help
        def help = :ok
      end
      class Host
        def dispatch = super
      end
      Host.new.dispatch
    RUBY
    expect(report.findings).to be_empty
  end

  it 'preserves uncertainty when the superclass alias is defined after its use in scan order' do
    report = analyze(
      'lib/parent.rb' => 'class Parent; def run = helper; def helper = 1; end; BP = Parent',
      'lib/assign.rb' => 'AP = BP',
      'bin/run.rb' => <<~RUBY
        require_relative '../lib/parent'
        require_relative '../lib/assign'
        class Child < AP; def run = super; end
        Child.new.run
      RUBY
    )
    expect(report.findings.select(&:actionable?)).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end
end

# frozen_string_literal: true

RSpec.describe 'Kernel collection conversions' do
  def analyze(expression, definitions, entry: 'bin/main.rb')
    with_project(files: { 'lib/items.rb' => definitions, entry => "require_relative '../lib/items'\n#{expression}\n" }) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def runtime_methods(report)
    report.graph.method_nodes.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  def actionable_methods(report)
    report.actionable_candidates.map { |finding| finding.node.symbol_id }
  end

  ['Array(item)', 'Kernel.Array(item)', 'self.Array(item)', '::Kernel.public_send(:Array, item)'].each do |expression|
    it "prefers a private to_ary over to_a in #{expression}" do
      report = analyze("item = Items.new; Other.new; #{expression}", <<~RUBY)
        class Items
          private def to_ary = [1]
          private def to_a = [2]
        end
        class Other
          def to_ary = [3]
        end
      RUBY

      expect(runtime_methods(report)).to include('Items#to_ary')
      expect(actionable_methods(report)).to include('Items#to_a', 'Other#to_ary')
    end
  end

  it 'uses to_a when to_ary returns nil and honors a local Enumerable override' do
    report = analyze('Array(Items.new)', <<~RUBY)
      class Items
        include Enumerable
        private def to_ary = nil
        private def to_a = [2]
        def each = yield(3)
      end
    RUBY

    expect(runtime_methods(report)).to include('Items#to_ary', 'Items#to_a')
    expect(actionable_methods(report)).to include('Items#each')
  end

  [
    'Object.new.send(:Array, item); receiver = Object.new; receiver.__send__(:Hash, item)',
    'kernel = Kernel; kernel.Array(item); kernel.Hash(item)',
    'kernel = ::Kernel; kernel.public_send(:Array, item); kernel.send(:Hash, item)'
  ].each do |expression|
    it "recognizes the Kernel receiver in #{expression}" do
      report = analyze('Runner.run', <<~RUBY)
        class Items
          private def to_ary = [1]
          private def to_hash = {}
        end
        class Runner
          def self.run
            item = Items.new
            #{expression}
          end
        end
      RUBY

      expect(runtime_methods(report)).to include('Items#to_ary', 'Items#to_hash')
    end
  end

  it 'respects private dispatch and local overrides when sending conversion messages' do
    report = analyze(<<~CALLS, <<~RUBY)
      item = Items.new
      Object.new.public_send(:Array, item) rescue nil
      Object.new.Hash(item) rescue nil
      Local.new.send(:Array, item)
      receiver = Local.new
      receiver.__send__(:Hash, item)
    CALLS
      class Items
        def to_ary = []
        def to_hash = {}
      end
      class Local
        def Array(item) = nil
        def Hash(item) = nil
      end
    RUBY

    expect(actionable_methods(report)).to include('Items#to_ary', 'Items#to_hash')
  end

  it 'follows native Enumerable#to_a to a private each only on the fallback receiver' do
    report = analyze('item = ARGV.empty? ? Items.new : Rows.new; Array(item)', <<~RUBY)
      class Items
        include Enumerable
        private def each = yield(1)
      end
      class Rows
        include Enumerable
        def to_ary = [2]
        def each = yield(3)
      end
    RUBY

    expect(runtime_methods(report)).to include('Items#each', 'Rows#to_ary')
    expect(actionable_methods(report)).to include('Rows#each')
  end

  it 'treats fallback after an unknown conversion result as possible' do
    report = analyze('Array(Items.new); Array(Rows.new); Other.new', <<~RUBY)
      class Items
        def to_ary = ENV['EMPTY'] ? nil : [1]
        private def to_a = [2]
      end
      class Rows
        include Enumerable
        def to_ary = ENV['EMPTY'] ? nil : [3]
        def each = yield(4)
      end
      class Other
        def to_a = [5]
        def each = yield(6)
      end
    RUBY

    expect(runtime_methods(report)).to contain_exactly('Items#to_ary', 'Rows#to_ary')
    expect(actionable_methods(report)).not_to include('Items#to_a', 'Rows#each')
    expect(actionable_methods(report)).to include('Other#to_a', 'Other#each')
  end

  it 'uses only to_hash for both instance and singleton Hash operands' do
    report = analyze('Hash(Items.new); Kernel.Hash(Rows)', <<~RUBY)
      class Items
        private def to_hash = {}
        def to_h = {}
      end
      class Rows
        def self.to_hash = {}
        def to_hash = {}
      end
    RUBY

    expect(runtime_methods(report)).to include('Items#to_hash', 'Rows.to_hash')
    expect(actionable_methods(report)).to include('Items#to_h', 'Rows#to_hash')
  end

  it 'does not infer unrelated to_a methods for a wrapped object without any converters' do
    report = analyze('Array(Items.new); Other.new', <<~RUBY)
      class Items; end
      class Other
        def to_ary = []
        def to_a = []
      end
    RUBY

    expect(actionable_methods(report)).to include('Other#to_ary', 'Other#to_a')
  end

  it 'follows custom availability checks without assuming either array converter runs' do
    report = analyze('Array(Items.new)', <<~RUBY)
      class Items
        def respond_to?(name, *) = name == :to_a
        def to_ary = [1]
        def to_a = [2]
      end
    RUBY

    expect(runtime_methods(report)).to contain_exactly('Items#respond_to?')
    expect(actionable_methods(report)).not_to include('Items#to_ary', 'Items#to_a')
  end

  it 'rejects a wrong-arity converter without falling back to to_a' do
    report = analyze('Array(Items.new) rescue nil', <<~RUBY)
      class Items
        def to_ary(required) = []
        def to_a = []
      end
    RUBY

    expect(actionable_methods(report)).to include('Items#to_ary', 'Items#to_a')
  end

  it 'bypasses conversions for instances of the required native type, including subclasses' do
    report = analyze('Array(Items.new); Hash(Options.new)', <<~RUBY)
      class Items < Array
        def to_ary = []
        def to_a = []
      end
      class Options < Hash
        def to_hash = {}
      end
    RUBY

    expect(actionable_methods(report)).to include('Items#to_ary', 'Items#to_a', 'Options#to_hash')
  end

  it 'distinguishes a local override and a shadowed Kernel from the native module function' do
    report = analyze('Runner.new.run', <<~RUBY)
      class Items
        def to_ary = []
        def to_hash = {}
      end
      class Runner
        module Kernel
          def self.Hash(item) = nil
        end
        def Array(item) = nil
        def run = [Array(Items.new), Kernel.Hash(Items.new), ::Kernel.Array(Items.new)]
      end
    RUBY

    expect(runtime_methods(report)).to include('Runner#Array', 'Runner::Kernel.Hash', 'Items#to_ary')
    expect(actionable_methods(report)).to include('Items#to_hash')
  end

  it 'does not treat overridden conversions or calls on other objects as native' do
    report = analyze('Runner.new.run; Kernel.Hash(Items.new); Runner.Array(Items.new)', <<~RUBY)
      module Kernel
        def self.Hash(item) = nil
      end
      class Runner
        def self.Array(item) = nil
        def Array(item) = nil
        def run = Array(Items.new)
      end
      class Items
        def to_ary = []
        def to_hash = {}
      end
    RUBY

    expect(actionable_methods(report)).to include('Items#to_ary', 'Items#to_hash')
  end

  it 'distinguishes a replacement Kernel instance method from the native module function' do
    report = analyze('Array(Items.new); Kernel.Array(Rows.new)', <<~RUBY)
      module Kernel
        def Array(item) = nil
      end
      class Items; def to_ary = []; end
      class Rows; def to_ary = []; end
    RUBY

    expect(runtime_methods(report)).to include('Rows#to_ary')
    expect(actionable_methods(report)).to include('Items#to_ary')
  end

  it 'keeps the conversion tied to the test caller' do
    report = analyze('Hash(Items.new)', 'class Items; private def to_hash = {}; end', entry: 'spec/items_spec.rb')

    expect(runtime_methods(report)).to be_empty
    expect(report.findings.first.classification).to eq(:test_only_reachable)
  end

  it 'keeps a test-only to_ary from suppressing the production fallback' do
    with_project(files: {
                   'lib/items.rb' => 'class Items; private def to_a = [1]; end',
                   'bin/main.rb' => "require_relative '../lib/items'\nArray(Items.new)",
                   'spec/items_spec.rb' => 'class Items; def to_ary = [2]; end'
                 }) do |root|
      report = Necropsy.analyze(root: root)
      expect(runtime_methods(report)).to include('Items#to_a')
    end
  end
end

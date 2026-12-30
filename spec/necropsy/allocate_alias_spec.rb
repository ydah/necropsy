# frozen_string_literal: true

RSpec.describe 'Aliases of Class#allocate' do
  def analyze(body, expression)
    library = <<~RUBY
      #{body}
      class Item
        private def initialize = raise('unexpected initialization')
        private def to_s = 'item'
        private def to_proc = ->(x) { x }
        private def to_ary = []
        private def to_hash = {}
      end
      class Other
        private def to_s = 'other'
        private def to_proc = ->(x) { x }
        private def to_ary = []
        private def to_hash = {}
      end
    RUBY
    main = <<~RUBY
      value = #{expression}
      Array(value)
      Hash(value)
      [1].map(&value)
      String(value)
    RUBY
    scope = Module.new
    scope.module_eval(library)
    actual = scope.module_eval(main)
    with_project(files: { 'lib/allocation.rb' => library, 'bin/run.rb' => "require_relative '../lib/allocation'\n#{main}" }) do |root|
      report = Necropsy.analyze(root: root)
      expect_valid_analysis(report)
      expect(report.graph.call_sites.none?(&:synthetic_initialize?)).to be(true)
      alive = report.reachability.runtime_alive.map { |id| report.graph.nodes.fetch(id).symbol_id }
      used, unused = actual == 'item' ? %w[Item Other] : %w[Other Item]
      hooks = %w[to_s to_proc to_ary to_hash]
      expect(alive).to include(*hooks.map { |name| "#{used}##{name}" })
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include(*hooks.map { |name| "#{unused}##{name}" })
    end
  end

  it 'follows a native alias captured before the singleton allocate override' do
    analyze(<<~RUBY, 'Factory.owner.public_send(:allocate)')
      class Item
        class << self
          alias raw allocate; def allocate = raw
        end
      end
      class Factory
        def self.owner = Item
      end
    RUBY
  end

  it 'uses the subclass as the receiver of an inherited alias' do
    analyze(<<~RUBY, 'Item.build')
      class Parent
        class << self
          alias_method :build, :allocate
        end

        def self.allocate = Other.allocate
      end
      class Item < Parent; end
    RUBY
  end

  it 'uses the inherited override captured before the alias was declared' do
    analyze(<<~RUBY, 'Item.build')
      class Parent
        def self.allocate = Other.allocate
      end
      class Item < Parent
        class << self
          alias build allocate
        end

        def self.allocate = super
      end
    RUBY
  end
end

# frozen_string_literal: true

RSpec.describe 'conversions of factory return values' do
  def analyze(body, expression)
    library = <<~RUBY
      class Callback
        private def to_proc = ->(x) { x }
        private def to_ary = []
        private def to_hash = {}
        private def to_s = 'callback'
      end
      class Other
        private def to_s = 'other'
        private def to_proc = ->(x) { x }
        private def to_ary = []
        private def to_hash = {}
      end
      class Factory
        #{body}
      end
    RUBY
    main = <<~RUBY
      require_relative '../lib/factory'
      value = begin
        #{expression}
      end
      [1].map(&value)
      Array(value)
      Hash(value)
      String(value)
    RUBY
    with_project(files: { 'lib/factory.rb' => library, 'bin/run.rb' => main }) do |root|
      report = Necropsy.analyze(root: root)
      expect_valid_analysis(report)
      report.actionable_candidates.map { |finding| finding.node.symbol_id }
    end
  end

  def expect_conversions(ids)
    expect(ids & %w[Callback#to_proc Callback#to_ary Callback#to_hash]).to be_empty
    expect(ids).to include('Other#to_proc', 'Other#to_ary', 'Other#to_hash')
  end

  [
    'Factory.method(:build).call',
    'Factory.method(:build)[]',
    'Factory.public_method(:build).call',
    'Factory.new.method(:build).call',
    'Factory.instance_method(:build).bind(Factory.new).call',
    'Factory.instance_method(:build).bind_call(Factory.new)',
    'Factory.new.call',
    'Factory.call'
  ].each do |expression|
    it "uses the result of #{expression} for conversions" do
      ids = analyze(<<~RUBY, expression)
        def self.build = Callback.new
        def build = Callback.new
        def self.call = Callback.new
        def call = Callback.new
        def other = Other.new
      RUBY
      expect_conversions(ids)
    end
  end

  ['alias build original', 'alias_method :build, :original', 'alias first original; alias build first'].each do |declaration|
    it "uses the captured body for #{declaration} after redefinition" do
      ids = analyze(<<~RUBY, 'Factory.build')
        class << self
          def original = Callback.new
          #{declaration}
          def original = Other.new
        end
      RUBY
      expect_conversions(ids)
    end
  end

  [
    'def self.build = create; def self.create = Callback.new',
    'def self.build = wrap; def self.wrap = create; def self.create = Callback.new',
    'def self.build; value = create; discard; value; end; def self.create = Callback.new; def self.discard = Other.new',
    'def self.build = ARGV.empty? ? create : nil; def self.create = Callback.new',
    'def self.build = ARGV.empty? ? create : again; def self.again = build; def self.create = Callback.new',
    'class << self; def custom = create; alias build custom; def create = Callback.new; end'
  ].each do |body|
    it "follows returned calls in #{body}" do
      expect_conversions(analyze(body, 'Factory.build'))
    end
  end

  it 'terminates on recursive factory results without inventing a receiver' do
    ids = analyze('def self.build = again; def self.again = build', 'Factory.build')
    expect(ids).to include('Callback#to_proc', 'Other#to_proc')
  end

  [
    ['def self.build(value) = value', 'Factory.build(Callback.new)'],
    ['def self.build(value:) = value', 'Factory.build(value: Callback.new)'],
    ['def self.build(value = Callback.new) = value', 'Factory.build'],
    ['def self.build(value: Other.new) = value', 'Factory.build(value: Callback.new)'],
    ['def self.build(value, chosen = value) = chosen', 'Factory.send(:build, Callback.new)'],
    ['def self.build(*values) = values.last', 'Factory.build(Other.new, Callback.new)'],
    ['def self.build((_, value)) = value', 'Factory.build([Other.new, Callback.new])'],
    ['class << self; def pass(value) = value; alias build pass; end', 'Factory.build(Callback.new)'],
    ['def self.build(value) = value; def self.make = Callback.new', 'Factory.build(Factory.make)'],
    ['def self.build(value) = value', 'Factory.build(Factory.build(Callback.new))']
  ].each do |body, expression|
    it "converts the returned parameter of #{expression}" do
      expect_conversions(analyze(body, expression))
    end
  end

  it 'terminates when a returned argument refers to the same computation' do
    ids = analyze('def self.pass(arg) = arg; def self.build = pass(build)', 'Factory.build')
    expect(ids).to include('Callback#to_proc', 'Other#to_proc')
  end

  [
    ['[Callback.new, Other.new]', 'Factory.items.first'],
    ['[Other.new, Callback.new]', 'Factory.items.last'],
    ['[Other.new, Callback.new]', 'Factory.items[1]'],
    ['[Callback.new, Other.new]', 'Factory.items.fetch(-2)'],
    ['[Other.new, Callback.new]', 'Factory.items.at(1)'],
    ['{ skip: Other.new, use: Callback.new }', 'Factory.items[:use]'],
    ['{ use: Callback.new, skip: Other.new }', 'Factory.items.dig(:use)'],
    ['[Callback.new, Other.new]', 'Factory.select_item'],
    ['[Callback.new, Other.new]', 'Factory.pass(Factory.items.first)']
  ].each do |items, expression|
    it "uses just the element read by #{expression}" do
      expect_conversions(analyze(<<~RUBY, expression))
        def self.items = #{items}
        def self.select_item = items[0]
        def self.pass(value) = value
      RUBY
    end
  end

  ['Factory.items.first(1)', 'Factory.items[2]', 'Factory.items[:missing]', 'Factory.items[0, 1]'].each do |expression|
    it "does not infer an element as the result of #{expression}" do
      ids = analyze('def self.items = [Callback.new]', expression)
      expect(ids).to include('Callback#to_proc', 'Callback#to_ary', 'Callback#to_hash')
    end
  end

  {
    'items.reverse!' => ['[Other.new, Callback.new]', 'items.first'],
    'items[0] = Callback.new' => ['[Other.new]', 'items[0]'],
    'items.clear; items << Callback.new' => ['[Other.new]', 'items.last'],
    'items.unshift(Callback.new)' => ['[Other.new]', 'items.at(0)'],
    'items.prepend(Callback.new)' => ['[Other.new]', 'items.fetch(0)'],
    'items.clear; items.append(Callback.new)' => ['[Other.new]', 'items.dig(0)'],
    'copy = items; copy[0] = Callback.new' => ['[Other.new]', 'items.first'],
    'items.send(:reverse!)' => ['[Other.new, Callback.new]', 'items.first'],
    'items.shift' => ['[Other.new, Callback.new]', 'items.first'],
    'items.rotate!(-1)' => ['[Other.new, Callback.new]', 'items.first'],
    'items.replace([Callback.new])' => ['[Other.new]', 'items.first']
  }.each do |edit, (returned, reader)|
    it "uses #{reader} after #{edit}" do
      ids = analyze("def self.items = #{returned}", "items = Factory.items; #{edit}; #{reader}")
      expect_conversions(ids)
      expect(ids).to include('Other#to_s')
      expect(ids).not_to include('Callback#to_s')
    end
  end

  ['items[0] = items.shift', 'items[0] = items.delete_at 0', 'items[0] = items[1] = items.shift'].each do |edit|
    it "applies the nested edit first in #{edit}" do
      ids = analyze('def self.items = [Callback.new, Other.new]', "items = Factory.items; #{edit}; items.first")
      expect(ids & %w[Callback#to_proc Callback#to_ary Callback#to_hash Callback#to_s]).to be_empty
    end
  end

  it 'preserves the value selected before mutating the returned array' do
    ids = analyze('def self.items = [Callback.new, Other.new]', 'items = Factory.items; value = items.first; items.reverse!; value')
    expect_conversions(ids)
    expect(ids).to include('Other#to_s')
    expect(ids).not_to include('Callback#to_s')
  end

  it 'preserves the earlier read within the value assigned to an element' do
    expression = 'items = Factory.items; items[0] = (value = items.first; Other.new); value'
    ids = analyze('def self.items = [Callback.new]', expression)
    expect_conversions(ids)
  end

  {
    'items[:key] = Factory.make' => ['{ key: Other.new }', 'items[:key]'],
    'items.store(:key, Factory.pass(Callback.new))' => ['{ key: Other.new }', 'items.fetch(:key)'],
    'items.update(key: Factory.make)' => ['{ key: Other.new }', 'items[:key]'],
    'items.replace({ "key" => Factory.make })' => ['{ "key" => Other.new }', 'items["key"]'],
    'items[0] = Factory.make' => ['[Other.new]', 'items.first'],
    'items.unshift(Factory.pass(Callback.new))' => ['[Other.new]', 'items.first'],
    'items.insert(0, Factory.make)' => ['[Other.new]', 'items.first'],
    'items.replace([Factory.make])' => ['[Other.new]', 'items.first'],
    'items << Factory.make' => ['[Other.new]', 'items.last']
  }.each do |edit, (collection, read)|
    it "uses the factory result written by #{edit}" do
      ids = analyze(<<~RUBY, "items = Factory.items; #{edit}; #{read}")
        def self.items = #{collection}
        def self.make = Callback.new
        def self.pass(value) = value
      RUBY
      expect_conversions(ids)
      expect(ids).to include('Other#to_s')
      expect(ids).not_to include('Callback#to_s')
    end
  end

  ['items[:key] && Callback.new', 'items[:key] || Factory.make', 'Callback.new.tap { |v| v }'].each do |rhs|
    it "retains both possible entries for a write of #{rhs}" do
      ids = analyze(<<~RUBY, "items = Factory.items; items[:key] = (#{rhs}); items[:key]")
        def self.items = { key: Other.new }
        def self.make = Callback.new
      RUBY
      expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
    end
  end

  it 'bounds a write whose source reads back from the same collection' do
    ids = analyze('def self.items = [Callback.new]', 'items = Factory.items; read = -> { items.first }; items[0] = read.call; read.call')
    expect_conversions(ids)
  end

  [
    'writer = :store; items.send(writer, :key, Factory.make)',
    'writer = ARGV.empty? ? :store : :fetch; items.public_send(writer, :key, Factory.make)',
    'items.method(:store).call(:key, Factory.make)',
    'items.public_method(:[]=)[:key, Factory.make]',
    'writer = items.method(:store); writer.call(:key, Factory.make)'
  ].each do |operation|
    it "keeps possible values through #{operation}" do
      ids = analyze(<<~RUBY, "items = Factory.items; #{operation}; items.fetch(:key)")
        def self.items = { key: Other.new }
        def self.make = Callback.new
      RUBY
      expect(ids & %w[Callback#to_s Callback#to_proc Other#to_s Other#to_proc]).to be_empty
    end
  end

  it 'attaches a reflected writer to the collection it was bound to' do
    ids = analyze(<<~RUBY, 'a = Factory.items; b = Factory.items; writer = a.method(:[]=); writer.call(0, Other.new); b.first')
      def self.items = [Callback.new]
    RUBY
    expect_conversions(ids)
  end

  it 'retains an element written through a bound array writer' do
    ids = analyze('def self.items = [nil]', 'a = Factory.items; a.method(:[]=).call(0, Callback.new); a.first')
    expect_conversions(ids)
  end

  [
    ['{ key: Other.new }', 'items[:key] = Other.new', 'items[:key] = Factory.make', 'items[:key]'],
    ['[Other.new]', 'items.push(Other.new)', 'items[0] = Factory.make', 'items.first']
  ].each do |collection, edit, update, read|
    it "keeps a new producer when #{edit} exhausts the edit history" do
      body = "def self.items = #{collection}; def self.make = Callback.new"
      repeated = "#{edit}; " * 24
      ids = analyze(body, "items = Factory.items; #{repeated} #{update}; #{read}")
      expect(ids & %w[Callback#to_s Callback#to_proc]).to be_empty
      before = analyze(body, "items = Factory.items; #{repeated} selected = #{read}; #{update}; selected")
      expect(before).to include('Callback#to_s', 'Callback#to_proc')
    end
  end

  it 'falls back to possible values if a compacted write follows a different value' do
    changes = 'items[:key] = Callback.new; items[:key] = Other.new; items[:key] = Callback.new;'
    expression = "items = Factory.items; #{changes} selected = items[:key]; #{changes * 4} selected"
    ids = analyze('def self.items = {}', expression)
    expect(ids & %w[Callback#to_proc Callback#to_s]).to be_empty
  end

  [
    'items.replace(items.merge(key: Factory.make))',
    'items.update(items.merge(key: Callback.new))',
    'items.merge!(key: Other.new) { |_, _, _| Factory.make }',
    'items.merge!(key: Other.new) { |_, _, _| Callback.new }',
    'items.update(key: Other.new) { |_, _, _| Factory.pass(Callback.new) }'
  ].each do |operation|
    it "retains incoming values in #{operation}" do
      ids = analyze(<<~RUBY, "items = Factory.items; #{operation}; items[:key]")
        def self.items = { key: Other.new }
        def self.make = Callback.new
        def self.pass(input) = input
      RUBY
      expect(ids & %w[Callback#to_s Callback#to_proc]).to be_empty
    end
  end

  [
    ['{ key: Other.new, selected: Callback.new }', 'items[:key] = Factory.choose(items[:selected]); items[:key]'],
    ['[Other.new, Callback.new]', 'items[0] = Factory.choose(items[1]); items.first']
  ].each do |collection, operation|
    it "preserves a selection that crosses a factory boundary for #{operation}" do
      ids = analyze(<<~RUBY, "items = Factory.items; #{operation}")
        def self.items = #{collection}
        def self.choose(input) = ARGV.empty? ? input : Other.new
      RUBY
      expect(ids & %w[Callback#to_s Callback#to_proc Other#to_s Other#to_proc]).to be_empty
    end
  end

  [
    "op = :store; #{'items.send(op, :key, Factory.make); ' * 8} items[:key] = Callback.new",
    "#{(1..7).map { |i| "items[:k#{i}] = Other.new" }.join('; ')}; items[:key] = (items[:other] = Other.new; Callback.new)"
  ].each_with_index do |operations, index|
    it "retains new types beyond the precise write limit for sequence #{index + 1}" do
      ids = analyze(<<~RUBY, "items = Factory.items; #{operations}; items[:key]")
        def self.items = { key: Other.new }
        def self.make = Other.new
      RUBY
      expect(ids & %w[Callback#to_proc Callback#to_s]).to be_empty
    end
  end

  it 'preserves possible converters when a write value may alias the selected element' do
    expression = 'items = Factory.items; items[0] = items.first.itself; items.first'
    ids = analyze('def self.items = [Callback.new]', expression)
    expect_conversions(ids)
  end

  it 'retains both converters after a conditional write to the returned array' do
    ids = analyze('def self.items = [Other.new]', 'items = Factory.items; items[0] = Callback.new if ARGV.empty?; items.first')
    expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
  end

  {
    'items[:key] = Callback.new' => ['{ key: Other.new }', 'items[:key]'],
    'copy = items; copy.store(:new, Callback.new)' => ['{ key: Other.new }', 'items.fetch(:new)'],
    'items.replace({ key: Callback.new })' => ['{ key: Other.new }', 'items.dig(:key)'],
    'items.merge!(key: Callback.new)' => ['{ key: Other.new }', 'items[:key]'],
    'items.update({ "key" => Callback.new })' => ['{ "key" => Other.new }', 'items["key"]'],
    'items["key"] = Other.new' => ['{ key: Callback.new, "key" => Other.new }', 'items[:key]'],
    'items[:key] = Other.new' => ['{ key: Other.new, "key" => Callback.new }', 'items["key"]'],
    'items[:key] = Other.new; items[:key] = Callback.new' => ['{}', 'items.fetch(:key)']
  }.each do |edit, (returned, reader)|
    it "uses the selected hash entry after #{edit}" do
      ids = analyze("def self.items = #{returned}", "items = Factory.items; #{edit}; #{reader}")
      expect_conversions(ids)
      expect(ids).to include('Other#to_s')
      expect(ids).not_to include('Callback#to_s')
    end
  end

  {
    'items[ARGV.empty? ? :key : :other] = Callback.new' => ':key',
    'name = ARGV.empty? ? "key" : "other"; items.store(name, Callback.new)' => '"key"',
    'items.merge!(key: Callback.new) { |_, _, incoming| incoming }' => ':key',
    'items.update({ key: Callback.new }) { |_, old, _| old }' => ':key'
  }.each do |edit, key|
    it "keeps both possible values for a hash conflict after #{edit}" do
      ids = analyze('def self.items = { key: Other.new, "key" => Other.new }', "items = Factory.items; #{edit}; items[#{key}]")
      expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
    end
  end

  it 'distinguishes string and symbol keys when a named key is assigned' do
    expression = 'items = Factory.items; key = :key; items[key] = Callback.new; items[key]'
    ids = analyze('def self.items = { key: Other.new, "key" => Other.new }', expression)
    expect_conversions(ids)
  end

  [
    'items[key] = (key.replace("second"); Callback.new); items["first"]',
    'items.store(key, (key.replace("second"); Callback.new)); items["second"]',
    'key.replace("second"); items[key] = Callback.new; items[key]',
    'Factory.change(key); items[key] = Callback.new; items["first"]',
    'Factory.change(key); items.merge!(key => Callback.new); items["second"]'
  ].each do |operation|
    it "keeps both possible string entries for #{operation}" do
      ids = analyze(<<~RUBY, "items = Factory.items; key = 'first'; #{operation}")
        def self.items = { "first" => Other.new, "second" => Other.new }
        def self.change(key) = key.replace('second')
      RUBY
      expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
    end
  end

  it 'keeps symbol entries separate from writes with a mutable string key' do
    ids = analyze('def self.items = { key: Callback.new }', 'items = Factory.items; key = "key"; items[key] = Other.new; items[:key]')
    expect_conversions(ids)
  end

  it 'allows any of the possible symbol keys to be read after a conditional assignment' do
    ids = analyze(<<~RUBY, 'items = Factory.items; key = ARGV.empty? ? :a : :b; items.update(key => Callback.new); items[key]')
      def self.items = { a: nil, b: nil, c: Other.new, "a" => Other.new }
    RUBY
    expect_conversions(ids)
  end

  [
    ['[nil]', 'items[0] = Callback.new if ARGV.empty?; items.first'],
    ['{ key: nil }', 'items[:key] = Callback.new if ARGV.empty?; items[:key]']
  ].each do |collection, operation|
    it "retains a possible converter when the previous element is nil in #{collection}" do
      ids = analyze("def self.items = #{collection}", "items = Factory.items; #{operation}")
      expect_conversions(ids)
    end
  end

  it 'retains only the requested key across alternative hash factories' do
    ids = analyze(<<~RUBY, 'Factory.items[:key]')
      def self.left = { key: Callback.new, "key" => Other.new }
      def self.right = { key: Callback.new, "key" => nil }
      def self.items = ARGV.empty? ? left : right
    RUBY
    expect_conversions(ids)
  end

  it 'keeps all possible values for a single entry across alternative hash factories' do
    ids = analyze(<<~RUBY, 'Factory.items.fetch(:key)')
      def self.left = { key: Callback.new }
      def self.right = { key: Other.new }
      def self.items = ARGV.empty? ? left : right
    RUBY
    expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
  end

  it 'retains both possible values from a conditional returned hash write' do
    expression = 'items = Factory.items; items["key"] = Callback.new if ARGV.empty?; items["key"]'
    ids = analyze('def self.items = { "key" => Other.new }', expression)
    expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
  end

  it 'retains writes through a conditional choice of factories' do
    ids = analyze(<<~RUBY, 'items = ARGV.empty? ? Factory.items : Factory.more; items[:key] = Callback.new; items[:key]')
      def self.items = { key: Other.new }
      def self.more = [Other.new]
    RUBY
    expect(ids & %w[Callback#to_proc Callback#to_s]).to be_empty
  end

  it 'preserves the original hash entry if the factory overrides its writer' do
    ids = analyze(<<~RUBY, 'items = Factory.items; items.replace({ key: Callback.new }); items[:key]')
      def self.items
        result = { key: Other.new }
        def result.replace(*) = nil
        result
      end
    RUBY
    expect(ids & %w[Other#to_proc Other#to_s]).to be_empty
  end

  [
    'items.singleton_class.alias_method(:store, :ignore)',
    'items.singleton_class.prepend(Writer)',
    'table = items.singleton_class; items[:other] = Other.new; table.prepend(Writer)',
    'items.singleton_class.include(Writer)',
    'items.extend(Writer)',
    'items.instance_eval { def store(*) = nil }',
    'items.singleton_class.class_eval { define_method(:store) { |*| nil } }',
    'items.singleton_class.class_eval { def store(*) = nil }'
  ].each do |definition|
    it "preserves the original hash entry after #{definition}" do
      expression = <<~'RUBY'
        items = Factory.items
        items.store(:key, Other.new)
        result = items[:key]
        "#{result}"
        result
      RUBY
      ids = analyze(<<~RUBY, expression)
        module Writer
          def store(*) = nil
        end

        def self.items
          items = { key: Callback.new }
          def items.ignore(*) = nil
          #{definition}
          items
        end
      RUBY
      expect(ids & %w[Callback#to_proc Callback#to_s]).to be_empty
    end
  end

  it 'keeps the original value when a hash writer was already overridden inside the factory' do
    ids = analyze(<<~RUBY, 'items = Factory.items; items[:key] = Other.new; items[:key]')
      def self.items
        items = { key: Callback.new }
        def items.[]=(*); end
        items[:other] = Other.new
        items
      end
    RUBY
    expect(ids & %w[Callback#to_s Callback#to_proc]).to be_empty
  end

  it 'keeps the requested entry across alternative hash literals' do
    ids = analyze('def self.items = ARGV.empty? ? { key: Callback.new } : { key: Callback.new, other: Other.new }', 'Factory.items[:key]')
    expect_conversions(ids)
  end

  it 'retains the original entry when a mixin overrides a write inside a factory' do
    ids = analyze(<<~RUBY, 'Factory.items[:key]')
      module Writer
        def []=(*); end
      end
      def self.items
        items = { key: Callback.new }
        items.extend(Writer)
        items[:key] = Other.new
        items
      end
    RUBY
    expect(ids & %w[Callback#to_s Callback#to_proc]).to be_empty
  end

  %w[dup clone].each do |copy|
    it "preserves the entries of a #{copy} after a writer mixin" do
      ids = analyze(<<~RUBY, 'Factory.items[:key]')
        module Writer
          def []=(*); end
        end
        def self.items
          items = { key: Callback.new }
          items.singleton_class.prepend(Writer)
          items.#{copy}
        end
      RUBY
      expect_conversions(ids)
    end
  end

  it 'still narrows a write through an unmodified hash writer' do
    ids = analyze(<<~RUBY, 'items = Factory.items; items.store(:key, Callback.new); items[:key]')
      def self.items
        items = { key: Other.new }
        def items.ignore(*) = nil
        items.singleton_class.alias_method(:clear, :ignore)
        items
      end
    RUBY
    expect_conversions(ids)
  end

  it 'preserves the hash entry selected before its replacement' do
    expression = 'items = Factory.items; items[:key] = (value = items[:key]; Other.new); value'
    ids = analyze('def self.items = { key: Callback.new }', expression)
    expect_conversions(ids)
  end

  it 'keeps both values when a captured hash read may run around a write' do
    expression = 'items = Factory.items; read = -> { items[:key] }; read.call; items[:key] = Callback.new; read.call'
    ids = analyze('def self.items = { key: Other.new }', expression)
    expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
  end

  it 'uses writes inside a method without degrading an unconditional edit' do
    ids = analyze(<<~RUBY, 'Factory.select_item')
      def self.items = [Other.new, Callback.new]
      def self.select_item
        copy = items
        copy.reverse!
        copy.first
      end
    RUBY
    expect_conversions(ids)
  end

  it 'keeps elements reachable after repeated writes' do
    ids = analyze(<<~RUBY, 'Factory.select_item')
      def self.items = [Other.new, Other.new, Callback.new]
      def self.select_item
        copy = items
        2.times { copy.shift }
        copy.first
      end
    RUBY
    expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
  end

  it 'terminates on recursive element reads' do
    ids = analyze('def self.items = items.first', 'Factory.items.first')
    expect(ids).to include('Callback#to_proc', 'Other#to_proc')
  end

  it 'follows an overridden reader on a returned array' do
    ids = analyze(<<~RUBY, 'Factory.items.first')
      class ::Array
        def first = Callback.new
      end
      def self.items = [Other.new]
    RUBY
    expect(ids & %w[Callback#to_proc Callback#to_ary Callback#to_hash]).to be_empty
  end

  it 'ignores readers from unrelated classes when selecting a returned array element' do
    ids = analyze(<<~RUBY, 'Factory.items.first')
      def first = Other.new
      def self.items = [Callback.new]
    RUBY
    expect_conversions(ids)
  end

  [
    ['items = [Other.new]; items[0] = Callback.new', 'Factory.items.first'],
    ['items = [Other.new]; other = items; other[0] = Callback.new', 'Factory.items[0]'],
    ['items = [Callback.new]; items << items', 'Factory.items.first'],
    ['items = []; items << Callback.new', 'Factory.pass(*Factory.items)'],
    ['items = {}; items[:item] = Callback.new', 'Factory.items[:item]'],
    ['items = {}; items[:item] = Callback.new', 'Factory.take(**Factory.items)']
  ].each do |setup, expression|
    it "reads the final entries of a returned collection after #{setup} through #{expression}" do
      ids = analyze(<<~RUBY, expression)
        def self.items
          #{setup}
          items
        end
        def self.pass(item) = item
        def self.take(item:) = item
      RUBY
      expect_conversions(ids)
    end
  end

  it 'retains the original and changed entries of a conditionally updated factory array' do
    ids = analyze('def self.items; items = [Other.new]; items.tap { |a| a[0] = Callback.new }; items; end', 'Factory.items.first')
    expect(ids & %w[Callback#to_proc Callback#to_s Other#to_proc Other#to_s]).to be_empty
  end

  [
    ['def items.first = Callback.new', 'Factory.items.first'],
    ['def items.[](i) = Callback.new', 'Factory.items[0]'],
    ['items.define_singleton_method(:last) { Callback.new }', 'Factory.items.last'],
    ['items.singleton_class.define_method(:fetch) { |key| Callback.new }', 'Factory.items.fetch(0)'],
    ['class << items; def at(i) = Callback.new; end', 'Factory.items.at(0)']
  ].each do |definition, expression|
    it "retains the converter returned by #{definition} in the factory" do
      ids = analyze("def self.items; items = [Other.new]; #{definition}; items; end", expression)
      expect(ids & %w[Callback#to_proc Callback#to_ary Callback#to_hash Callback#to_s]).to be_empty
    end
  end

  it 'keeps a custom result local to its selector' do
    ids = analyze('def self.items; items = [Callback.new]; def items.first = Other.new; items; end', 'Factory.items.last')
    expect_conversions(ids)
  end

  [
    'flag = true; flag ||= items.reverse!',
    'flag = false; flag &&= items.reverse!',
    '@flag = true; @flag ||= items.reverse!',
    'flags = [false]; flags[0] &&= items.reverse!',
    'Factory.none&.call(items.reverse!)',
    'Factory.none&.value = items.reverse!',
    'Factory.none&.value ||= items.reverse!',
    'Factory.none&.value += items.reverse!'
  ].each do |operation|
    it "keeps the original array if Ruby skips #{operation}" do
      ids = analyze(<<~RUBY, "items = Factory.items; #{operation}; items.first")
        def self.items = [Callback.new, Other.new]
        def self.none = nil
      RUBY
      expect(ids & %w[Callback#to_proc Callback#to_ary Callback#to_hash Callback#to_s]).to be_empty
    end
  end

  ['items.reverse!&.size', 'flags = [false]; flags[(items.reverse!; 0)] ||= true'].each do |operation|
    it "always evaluates the receiver and index of #{operation}" do
      ids = analyze('def self.items = [Other.new, Callback.new]', "items = Factory.items; #{operation}; items.first")
      expect_conversions(ids)
    end
  end

  [
    'items = Factory.items; read = -> { items.first }; read.call; read.call',
    'items = Factory.items; read = -> { items[0] }; read.call; items = Factory.items; read.call',
    'items = [Other.new]; read = -> { items[0] }; read.call; items = Factory.items; read.call',
    'items = Factory.items; read = -> { items[0] }; result = read.call; items = [Other.new]; read.call; result',
    'items = Factory.items; read = -> { items[0] }; read.call; items = Factory.more; read.call'
  ].each do |expression|
    it "links the returned element to its producer for #{expression}" do
      ids = analyze(<<~RUBY, expression)
        def self.items = [Callback.new, Other.new]
        def self.more = [Callback.new]
      RUBY
      expect_conversions(ids)
      expect(ids).not_to include('Callback#to_s')
    end
  end

  it 'retains writes to a returned array in a later invocation' do
    expression = 'items = []; edit = -> { items[0] = Callback.new; items[0] }; edit.call; items = Factory.items; edit.call'
    ids = analyze('def self.items = [Other.new]', expression)
    expect(ids & %w[Callback#to_s Callback#to_proc Callback#to_hash Callback#to_ary]).to be_empty
  end

  it 'keeps edits to both returned arrays used at one lambda call site' do
    ids = analyze('def self.items = []', <<~RUBY)
      items = Factory.items
      read = -> { items.first }
      items << Callback.new
      String(read.call)
      items = Factory.items
      items << Other.new
      read.call
    RUBY
    expect(ids & %w[Callback#to_s Other#to_s]).to be_empty
  end

  [
    'Factory.owner.new',
    'Factory.owner&.new',
    'Factory.public_send(:owner).new',
    'Factory.owner.public_send(:new)',
    'klass = Factory.owner; klass.new',
    'Factory.build',
    'Factory.types.first.new'
  ].each do |expression|
    it "converts the instance built from the returned class in #{expression}" do
      ids = analyze(<<~RUBY, expression)
        def self.owner = Callback
        def self.types = [Callback, Other]
        def self.build = owner.new
      RUBY
      expect_conversions(ids)
      expect(ids).not_to include('Callback#to_s')
      expect(ids).to include('Other#to_s')
    end
  end

  [
    ['def self.owner = Callback', 'Factory.owner.allocate'],
    ['def self.make = Callback.allocate', 'Factory.make'],
    ['def Other.new = Callback.allocate; def self.owner = Other', 'Factory.owner.new'],
    ['def self.owner = Other; def Other.allocate = Callback.new', 'Factory.owner.allocate'],
    ['def self.owner = Callback; def Callback.new = allocate', 'Factory.owner.new'],
    ['def self.owner = Callback; def Callback.new = Other.new', 'Factory.owner.allocate']
  ].each do |definition, expression|
    it "converts #{expression} with #{definition}" do
      ids = analyze(definition, expression)
      expect_conversions(ids)
      expect(ids).not_to include('Callback#to_s')
      expect(ids).to include('Other#to_s')
    end
  end

  it 'retains a class selected from a literal array when its reader has no Ruby definition' do
    expect_conversions(analyze('', '[Callback, Other].first.new'))
  end

  it 'does not assume that a returned class uses the native constructor' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      def self.owner = Other
      def Other.new = Callback.new
    RUBY
    expect_conversions(ids)
  end

  it 'ignores unrelated constructor overrides for a returned class' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      def self.owner = Callback
      def Other.new = allocate
    RUBY
    expect_conversions(ids)
  end

  it 'keeps conversions of each class returned on different paths' do
    ids = analyze('def self.owner = ARGV.empty? ? Callback : Other', 'Factory.owner.new')
    expect(ids & %w[Callback#to_s Callback#to_proc Other#to_s Other#to_proc]).to be_empty
  end

  it 'terminates on recursive constructor receivers' do
    ids = analyze('def self.owner = owner.new', 'Factory.owner.new')
    expect(ids).to include('Callback#to_s', 'Other#to_s')
  end

  ['super', 'super()', 'super(:item)'].each do |delegation|
    it "follows a constructor that returns #{delegation}" do
      ids = analyze(<<~RUBY, 'Factory.owner.new')
        class ::Callback
          def self.new = #{delegation}
          def initialize(*) = nil
        end
        def self.owner = Callback
      RUBY
      expect_conversions(ids)
      expect(ids).not_to include('Callback#to_s')
    end
  end

  it 'follows super when the parent constructor returns a different class' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class Parent
        def self.new = Callback.new
      end
      class Child < Parent
        def self.new = super
        def to_s = 'unused'
      end
      def self.owner = Child
    RUBY
    expect_conversions(ids)
    expect(ids).to include('Factory::Child#to_s')
  end

  ['def new = native_new', 'def new; return native_new; end', 'alias new native_new'].each do |definition|
    it "converts the native constructor result through #{definition}" do
      ids = analyze(<<~RUBY, 'Factory.owner.new')
        class ::Callback
          class << self
            alias native_new new
            #{definition}
          end
        end
        def self.owner = Callback
      RUBY
      expect_conversions(ids)
      expect(ids).not_to include('Callback#to_s')
      expect(ids).to include('Other#to_s')
    end
  end

  it 'keeps the actual receiver when the native constructor alias is inherited' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class ::Other
        class << self
          alias native_new new
          def new = native_new
        end
      end
      class Child < Other
        private def to_proc = ->(input) { input }
        private def to_s = 'child'
      end
      def self.owner = Child
    RUBY
    expect(ids & %w[Factory::Child#to_proc Factory::Child#to_s]).to be_empty
    expect(ids).to include('Callback#to_proc', 'Callback#to_s', 'Other#to_proc', 'Other#to_s')
  end

  it 'keeps an aliased native result among alternative constructor results' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class ::Callback
        class << self
          alias native_new new
          def new = native_new
        end
      end
      class Alternate
        private def to_proc = ->(input) { input }
        private def to_s = 'alternate'
      end
      def self.owner = ARGV.empty? ? Callback : Alternate
    RUBY
    expect(ids & %w[Callback#to_proc Callback#to_s Factory::Alternate#to_proc Factory::Alternate#to_s]).to be_empty
    expect(ids).to include('Other#to_proc', 'Other#to_s')
  end

  it 'uses an override of an inherited alias when the wrapper dispatches to it' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class Parent
        class << self
          alias native_new new
          def new = native_new
        end
      end
      class Child < Parent
        def self.native_new = Callback.new
        private def to_proc = ->(input) { input }
        private def to_s = 'unused'
      end
      def self.owner = Child
    RUBY
    expect_conversions(ids)
    expect(ids).not_to include('Callback#to_s')
    expect(ids).to include('Factory::Child#to_proc', 'Factory::Child#to_s')
  end

  it 'uses the captured custom constructor body through a returned alias' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class ::Other
        class << self
          def new = Callback.new
          alias build new
          alias new build
        end
      end
      def self.owner = Other
    RUBY
    expect_conversions(ids)
    expect(ids).not_to include('Callback#to_s')
    expect(ids).to include('Other#to_s')
  end

  it 'terminates when a constructor returns a call to an alias of itself' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class ::Callback
        class << self
          def new = again
          alias again new
        end
      end
      def self.owner = Callback
    RUBY
    expect(ids).to include('Callback#to_proc', 'Other#to_proc')
  end

  it 'keeps the native result when only the other branch overrides new' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class Indirect
        def self.new = Other.new
      end
      def self.owner = ARGV.empty? ? Callback : Indirect
    RUBY
    expect(ids & %w[Callback#to_s Callback#to_proc Other#to_s Other#to_proc]).to be_empty
  end

  [
    'klass = ARGV.empty? ? Bridge : Factory.owner; klass.new',
    'klass = Factory.owner; klass = Bridge if ARGV.empty?; klass.public_send(:new)',
    'klass = ARGV.empty? ? Maker.new : Factory.owner; klass.new',
    '[Bridge].first.new'
  ].each do |expression|
    it "retains the direct alternative in #{expression}" do
      ids = analyze(<<~RUBY, expression)
        class ::Bridge
          def self.new = Callback.new
        end
        class ::Maker
          def new = Callback.new
        end
        def self.owner = Other
      RUBY
      expect(ids & %w[Callback#to_s Callback#to_proc Callback#to_ary Callback#to_hash]).to be_empty
    end
  end

  [
    ['def self.new(item) = Callback.new', 'def self.new = super(:fixed)', ''],
    ['def self.new(item) = item', 'def self.new = super(Callback.new)', ''],
    ['def self.new(item) = item', 'def self.new(_arg) = super(Callback.new)', 'Other.new'],
    ['def self.new(item:) = item', 'def self.new = super(item: Callback.new)', ''],
    ['def self.new(item) = item', 'def self.new(item) = super', 'Callback.new'],
    ['def self.new(item) = item', 'def self.new(item) = super(item)', 'Callback.new'],
    ['def self.new(item:) = item', 'def self.new(item) = super(item: item)', 'Callback.new'],
    ['def self.new(item) = item', 'def self.new(item:) = super(item)', 'item: Callback.new'],
    ['def self.new(item) = item', 'def self.new(item = Callback.new) = super(item)', ''],
    ['def self.new(item) = item', 'def self.new(...) = super(...)', 'Callback.new'],
    ['def self.new(first, last) = last', 'def self.new(*values) = super(*values)', 'Other.new, Callback.new'],
    ['def self.new(item) = item', 'def self.new(a, b) = super(b)', 'Other.new, Callback.new'],
    ['def self.new(item) = item', 'def self.new(a, b) = super(a)', 'Callback.new, Other.new'],
    ['def self.new(item) = item', 'def self.new(a, b) = super(a) {}', 'Callback.new, Other.new'],
    ['def self.new = Callback.new', 'def self.new = super; def self.new = super', '']
  ].each do |parent, child, args|
    it "uses the actual super arguments in #{child} calling #{parent}" do
      ids = analyze(<<~RUBY, "Factory.owner.new(#{args})")
        class Parent
          #{parent}
        end
        class Child < Parent
          #{child}
        end
        def self.owner = Child
      RUBY
      expect_conversions(ids)
      expect(ids).not_to include('Callback#to_s')
    end
  end

  ['def self.new(...) = super', 'def self.new(*args) = super(*args)', 'def self.new(...) = super(...)'].each do |delegate|
    it "tracks a returned positional argument through two levels of #{delegate}" do
      ids = analyze(<<~RUBY, 'Factory.owner.new(Other.new, Callback.new)')
        class Parent
          def self.new(first, second) = second
        end
        class Child < Parent
          #{delegate}
        end
        class Grandchild < Child
          #{delegate}
        end
        def self.owner = Grandchild
      RUBY
      expect_conversions(ids)
      expect(ids).not_to include('Callback#to_s')
    end
  end

  [
    'if ARGV.empty?; super(Callback.new); else; super(Other.new); end',
    'return super(Callback.new) if ARGV.empty?; super(Other.new)',
    '1.times { return super(Callback.new) if ARGV.empty? }; super(Other.new)'
  ].each do |branches|
    it "keeps both values when delegation branches meet at one super call in #{branches}" do
      ids = analyze(<<~RUBY, 'Factory.owner.new')
        class Parent
          def self.new(item) = item
        end
        class Middle < Parent
          def self.new(...) = super
        end
        class Child < Middle
          def self.new
            #{branches}
          end
        end
        def self.owner = Child
      RUBY
      expect(ids & %w[Callback#to_s Callback#to_proc Other#to_s Other#to_proc]).to be_empty
    end
  end

  it 'distinguishes the returned super call from an earlier invocation' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class Parent
        def self.new(item) = item
      end
      class Child < Parent
        def self.new
          result = super(Callback.new)
          super(Other.new)
          result
        end
      end
      def self.owner = Child
    RUBY
    expect_conversions(ids)
  end

  it 'keeps the argument counts of each branch paired with their own forwarded values' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class Parent
        def self.new(*args) = args.last
      end
      class Middle < Parent
        def self.new(...) = super(...)
      end
      class Child < Middle
        def self.new
          ARGV.empty? ? super(Other.new, Callback.new) : super(Callback.new)
        end
      end
      def self.owner = Child
    RUBY
    expect_conversions(ids)
  end

  it 'uses the new argument count after reordering arguments before super' do
    ids = analyze(<<~RUBY, 'Factory.owner.new(Callback.new)')
      class Parent
        def self.new(first, second) = second
      end
      class Child < Parent
        def self.new(...) = super
      end
      class Grandchild < Child
        def self.new(item) = super(Other.new, item)
      end
      def self.owner = Grandchild
    RUBY
    expect_conversions(ids)
  end

  it 'retains a return that exits before calling the parent constructor' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class Child
        def self.new
          super((return Callback.new if ARGV.empty?))
        end
      end
      def self.owner = Child
    RUBY
    expect(ids & %w[Callback#to_proc Callback#to_ary Callback#to_hash Callback#to_s]).to be_empty
  end

  [
    'def self.new; super(1.times { return Callback.new }); end',
    'def self.new; super(Other.new.tap { return Callback.new }); end',
    'def self.new(_item = (return Callback.new if ARGV.empty?)) = super'
  ].each do |definition|
    it "can return before the parent constructor is reached in #{definition}" do
      ids = analyze(<<~RUBY, 'Factory.owner.new')
        class Parent
          def self.new(_item) = Other.new
        end
        class Child < Parent
          #{definition}
        end
        def self.owner = Child
      RUBY
      expect(ids & %w[Callback#to_s Callback#to_proc Callback#to_ary Callback#to_hash]).to be_empty
    end
  end

  [
    'later = -> { return Other.new }',
    'later = lambda { return Other.new }',
    'define_method(:later) { return Other.new }'
  ].each do |definition|
    it "keeps local returns inside #{definition}" do
      ids = analyze("def self.build; #{definition}; Callback.new; end", 'Factory.build')
      expect_conversions(ids)
    end
  end

  [
    ['item', 'item', 'Factory.build(Callback.new)'],
    ['', '[Callback.new]', 'Factory.build.first'],
    ['', '{ item: Callback.new }', 'Factory.build[:item]'],
    ['', 'new', 'Callback.build']
  ].each do |parameters, result, expression|
    ['0.times { return Other.new }', ''].each do |block|
      it "retains #{expression} when a #{block.empty? ? 'default' : 'block'} return is skipped" do
        arguments = [parameters, ('flag = (return Other.new if ARGV.empty?)' if block.empty?)].compact.reject(&:empty?)
        owner = result == 'new' ? 'Callback' : 'self'
        ids = analyze("def #{owner}.build(#{arguments.join(', ')}); #{block}; #{result}; end", expression)
        expect(ids & %w[Callback#to_proc Callback#to_s]).to be_empty
      end
    end
  end

  it 'keeps the possible normal and early returns when wide blocks exhaust the flow budget' do
    blocks = '1.times { return Other.new if Process.pid < 0 }; ' * 35
    ids = analyze("def self.build; #{blocks} Callback.new; end", 'Factory.build')

    expect(ids & %w[Callback#to_proc Callback#to_s Other#to_proc Other#to_s]).to be_empty
  end

  it 'keeps the supplied parameter and the alternative return of a short circuit' do
    ids = analyze('def self.build(item = nil) = item || Callback.new', 'Factory.build(Other.new)')
    expect(ids & %w[Other#to_proc Other#to_s]).to be_empty
  end

  it 'uses the matching local for either branch of a method result' do
    ids = analyze('def self.build(left, right) = ARGV.empty? ? left : right', 'Factory.build(Callback.new, Other.new)')
    expect(ids & %w[Callback#to_proc Other#to_proc Callback#to_s Other#to_s]).to be_empty
  end

  [
    'return super',
    'Other.new; super',
    'super(-> { return Other.new })',
    'super(lambda { return Other.new })'
  ].each do |body|
    it "keeps the instance returned through #{body}" do
      ids = analyze(<<~RUBY, 'Factory.owner.new')
        class ::Callback
          def self.new; #{body}; end
          def initialize(*) = nil
        end
        def self.owner = Callback
      RUBY
      expect_conversions(ids)
      expect(ids).not_to include('Callback#to_s')
    end
  end

  it 'keeps early and ordinary results of an overriding constructor' do
    ids = analyze(<<~RUBY, 'Factory.owner.new')
      class ::Callback
        def self.new = super(1.times { return Other.new if ARGV.empty? })
        def initialize(*) = nil
      end
      def self.owner = Callback
    RUBY
    expect(ids & %w[Callback#to_s Callback#to_proc Other#to_s Other#to_proc]).to be_empty
  end

  it 'does not drop private conversion hooks when the constructor result exceeds the dispatch limit' do
    source = <<~RUBY
      class Factory
        def self.new = Target.allocate
        private def to_s = 'unused'
        private def to_proc = ->(input) { input }
      end
      class Target
        private def to_s = 'target'
        private def to_proc = ->(input) { input }
      end
      value = Factory.new
      [1].map(&value)
      String(value)
    RUBY
    with_project(files: { 'bin/run.rb' => source }, config: { resolution: { ambiguity_limit: 1 } }) do |root|
      report = Necropsy.analyze(root: root)
      expect_valid_analysis(report)
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids & %w[Target#to_s Target#to_proc]).to be_empty
    end
  end
end

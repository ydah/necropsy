# frozen_string_literal: true

RSpec.describe 'conversions after lexical block writes' do
  def analyze(operation, conversion)
    source = <<~RUBY
      class Original
        private def to_s = 'original'
      end
      class Replacement
        private def to_str = nil
        private def to_s = 'replacement'
      end
      class Unused
        private def to_s = 'unused'
      end
      value = Original.new
      #{operation}
      #{conversion}
    RUBY

    with_project(files: { 'bin/run.rb' => source }, config: { cache: { enabled: false } }) do |root|
      Necropsy.analyze(root: root).tap { |report| expect_valid_analysis(report) }
    end
  end

  [
    '1.times { value = Replacement.new }',
    '(-> { value = Replacement.new }).call',
    'lambda { value = Replacement.new }.call',
    '[1].each(&lambda { |_item| value = Replacement.new })',
    'def invoke(fn) = fn.call; invoke(lambda { value = Replacement.new })',
    'write = lambda { value = Replacement.new }; write.call',
    '[Replacement.new].each { |item| value = item }',
    '1.times { [Replacement.new].each { value = _1 } }',
    '1.times { if ARGV.empty?; value = Replacement.new; break; end }',
    'other = Original.new; 2.times { value = other; other = Replacement.new }',
    '(->(item) { value = item }).call(Replacement.new)',
    'write = -> { value = Replacement.new }; write.call',
    'write = -> { value = Replacement.new }; write.dup.call',
    'write = -> { value = Replacement.new }; write.clone.call',
    'write = ->(item) { value = item }; write[Replacement.new]'
  ].each do |operation|
    it "retains String converters after #{operation}" do
      findings = analyze(operation, 'String(value)').actionable_candidates.map { |finding| finding.node.symbol_id }

      expect(findings).to include('Unused#to_s')
      expect(findings).not_to include('Original#to_s', 'Replacement#to_str', 'Replacement#to_s')
    end
  end

  it 'retains interpolation conversions after a block writes the operand' do
    report = analyze('[Replacement.new].each { |item| value = item }', <<~'RUBY')
      "#{value}"
    RUBY

    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Replacement#to_s')
  end

  [
    '1.times { |value| value = Replacement.new }',
    '1.times { -> { value = Replacement.new } }',
    'write = -> { value = Replacement.new }',
    '(->(value) { value = Replacement.new }).call(nil)'
  ].each do |operation|
    it "keeps the original receiver through #{operation}" do
      findings = analyze(operation, 'String(value)').actionable_candidates.map { |finding| finding.node.symbol_id }

      expect(findings).to include('Replacement#to_str', 'Replacement#to_s')
      expect(findings).not_to include('Original#to_s')
    end
  end

  [
    ['rows = [value]; edit = -> { rows << Replacement.new }; edit.call', 'rows.first', 'rows.last'],
    ['rows = { a: value }; edit = -> { rows[:b] = Replacement.new }; edit.call', 'rows[:a]', 'rows[:b]'],
    ['rows = [[value]]; edit = -> { rows[0] << Replacement.new }; edit.call', 'rows[0][0]', 'rows[0][1]'],
    ['rows = [value]; edit = ->(item) { rows << item }; edit.call(Replacement.new)', 'rows.first', 'rows.last']
  ].each do |operation, before, added|
    it "keeps captured container entries after #{operation}" do
      report = analyze(operation, "String(#{before}); String(#{added})")
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Original#to_s', 'Replacement#to_s')
      expect(ids).to include('Unused#to_s')
    end
  end

  it 'reads a captured assignment source at the time of invocation' do
    report = analyze('other = Original.new; edit = -> { value = other }; other = Replacement.new; edit.call', 'String(value)')
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Replacement#to_s')
  end

  it 'does not spend the flow budget revisiting a pure stored lambda' do
    operation = "read = -> { 1 + 2 + 3 + 4 + 5 + 6 }\n#{'read.call;' * 80}"
    report = analyze(operation, 'String(value)')
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Original#to_s')
  end

  [
    '1.times { rows[0] << Replacement.new }',
    '1.times { rows[0][0] = Replacement.new }',
    '1.times { inner[0] = Replacement.new }',
    '(-> { rows[0] << Replacement.new }).call'
  ].each do |operation|
    it "keeps both the original and written inputs across #{operation}" do
      report = analyze("inner = [value]; rows = [inner].dup; #{operation}", 'String(inner[0]); String(rows[0].last)')
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Original#to_s', 'Replacement#to_s')
      expect(ids).to include('Unused#to_s')
    end
  end

  [
    ['rows = [value]; 1.times { rows = [Replacement.new] }', 'rows.first'],
    ['rows = { key: value }; 1.times { rows = { key: Replacement.new } }', 'rows[:key]'],
    ['rows = [[value]]; 1.times { rows = [[Replacement.new]] }', 'rows[0][0]'],
    ['rows = [value]; rows.tap { |row| row[0] = Replacement.new }', 'rows.first'],
    ['rows = [[value]]; rows[0].tap { _1[0] = Replacement.new }', 'rows[0][0]'],
    ['rows = [[value]]; [value].each { |item| rows[0][0] = Replacement.new }', 'rows[0][0]']
  ].each do |operation, expression|
    it "retains possible inputs after #{operation}" do
      report = analyze(operation, "String(#{expression})")
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Original#to_s', 'Replacement#to_s')
      expect(ids).to include('Unused#to_s')
    end
  end

  it 'keeps custom tap yields open when resolving the block parameter' do
    report = analyze(<<~RUBY, 'value.tap { |item| item.run }')
      class Original
        def run = nil
        def tap = yield Replacement.new
      end
      class Replacement
        def run = nil
      end
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Replacement#run')
  end

  [
    'break [Replacement.new]',
    'break [Replacement.new] if ARGV.empty?',
    'items = [Replacement.new]; break items'
  ].each do |body|
    it "retains the return value of tap with #{body}" do
      report = analyze("items = [value].tap { #{body} }", 'String(items[0])')
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Replacement#to_s')
    end
  end

  ['def edit.dup = -> { nil }; edit.dup.call', 'def edit.call = nil; edit.call'].each do |operation|
    it "preserves the original entries with #{operation}" do
      report = analyze("items = [value]; edit = -> { items[0] = Replacement.new }; #{operation}", 'String(items[0])')
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Original#to_s')
    end
  end

  [
    'candidate = value; edit = -> { items[0] = candidate }; candidate = Replacement.new; edit.call',
    'edit = -> { items[0] = Replacement.new }; items = [value]; edit.call',
    'edit = ->(item) { items[0] = item }; edit.call(value); edit.call(Replacement.new)',
    'edit = -> { items << Replacement.new }; edit.call; items.shift; edit.call',
    'edit = -> { items[0] = Replacement.new }; [value].each { |items| edit.call }',
    'edit = -> { items[0] = Replacement.new }; value.tap { edit.call }'
  ].each do |operation|
    it "uses captured inputs at invocation in #{operation}" do
      report = analyze("items = [value]; #{operation}", 'String(items[0])')
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Replacement#to_s')
      expect(ids).to include('Unused#to_s')
    end
  end

  it 'bounds recursive updates to captured containers' do
    report = analyze('items = [value]; edit = -> { items[0] = Replacement.new; edit.call if ARGV.any? }; edit.call', 'String(items[0])')
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Replacement#to_s')
  end

  [
    'items = []; read = -> { items << value; String(value) }; read.call; value = Replacement.new; read.call',
    'items = [value]; read = -> { String(items.first); items[0] = Replacement.new }; read.call; read.call',
    'read = -> { String(value) }; read.call; value = Replacement.new; read.call',
    'items = [value]; read = -> { items[0] = value; value }; String(read.call); value = Replacement.new; String(read.call)'
  ].each do |operation|
    it "keeps every observed receiver in #{operation}" do
      ids = analyze(operation, '').actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Original#to_s', 'Replacement#to_s')
      expect(ids).to include('Unused#to_s')
    end
  end

  [
    'items = nil; edit = -> { items[0] = Replacement.new }; items = [value]; edit.call',
    'items = [value]; edit = ->(item) { items[0] = item }; 1.times { edit.call(Replacement.new) }',
    'items = [value]; edit = ->(item) { items[0] = item }; Replacement.new.tap { |r| edit.call(r) }'
  ].each do |operation|
    it "binds the current array and arguments in #{operation}" do
      ids = analyze(operation, 'String(items[0])').actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Replacement#to_s')
      expect(ids).to include('Unused#to_s')
    end
  end

  it 'keeps the flow budget for subsequent calls after repeated lambda writes' do
    operation = "items = [value]; write = -> { items[0] = Replacement.new; 1 + 2 + 3 + 4 + 5 }\n#{'write.call;' * 15}"
    ids = analyze(operation, 'String(value)').actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).not_to include('Original#to_s')
  end

  it 'merges call receivers and destructured arguments from distinct invocations' do
    report = analyze(<<~RUBY, '')
      class Original
        def hit = true
        def to_proc = ->(item) { item }
      end
      class Replacement
        def hit = true
        def to_proc = ->(item) { item }
      end
      class Worker
        def self.accept((item, _)) = [1].map(&item)
      end
      read = -> { value.hit; Worker.accept([value, nil]) }
      read.call
      value = Replacement.new
      read.call
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids & %w[Original#hit Original#to_proc Replacement#hit Replacement#to_proc]).to be_empty
  end

  it 'binds the argument independently of a shadowed container captured by the lambda' do
    operation = 'items = [value]; edit = ->(item) { items[0] = item }; [Replacement.new].each { |items| edit.call(items) }'
    ids = analyze(operation, 'String(items[0])').actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).not_to include('Replacement#to_s')
  end

  [
    'items = [value]; result = (items[0] = Replacement.new)',
    'items = {key: value}; result = (items[:key] = Replacement.new)',
    'items = [value]; edit = -> { items[0] = value }; value = Replacement.new; result = edit.call',
    'def value.item=(_item); Original.new; end; result = (value.item = Replacement.new)',
    'def value.item=(_item); Original.new; end; result = (value&.item = Replacement.new)',
    'def value.[]=(_k, _v); Original.new; end; result = (value[0] = Replacement.new)'
  ].each do |operation|
    it "returns the assigned value for #{operation}" do
      ids = analyze(operation, 'String(result)').actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Replacement#to_s')
      expect(ids).to include('Unused#to_s')
    end
  end

  it 'keeps the method return value for an explicit call to []=' do
    operation = 'class Box; def []=(_k, _v); Original.new; end; end; result = Box.new.[]=(0, Replacement.new)'
    ids = analyze(operation, 'String(result)').actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).not_to include('Original#to_s')
    expect(ids).to include('Replacement#to_s')
  end

  it 'keeps the factory as the only source of an assigned result' do
    report = analyze(<<~RUBY, 'String(result)')
      class Box
        def self.make = Replacement.new
        def []=(_key, _value)
          Original.new
        end
      end
      result = (Box.new[0] = Box.make)
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).not_to include('Replacement#to_s')
    expect(ids).to include('Original#to_s')
  end

  [
    'items = ([value] if ARGV.empty?); items[0] = Replacement.new; result = items.first',
    'items = ({key: value} if ARGV.empty?); items[:key] = Replacement.new; result = items[:key]',
    'items = []; edit = -> { items[0] = Replacement.new; items[0] }; items = ([value] if ARGV.empty?); result = edit.call',
    'items = []; edit = -> { items[0] = Replacement.new }; items = ([value] if ARGV.empty?); edit.call; result = items[0]',
    'array = [value]; items = (array if ARGV.empty?); items[0] = Replacement.new; result = array.first'
  ].each do |operation|
    it "retains updates to a possibly nil collection in #{operation}" do
      ids = analyze(operation, 'String(result)').actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Replacement#to_s')
      expect(ids).to include('Unused#to_s')
    end
  end

  [
    'fn = lambda { |_item| value.render }; value = Replacement.new; [1].each(&fn)',
    'items = [value]; [1].each(&lambda { |_item| items[0] = Replacement.new }); items[0].render'
  ].each do |operation|
    it "retains the receiver of an escaped lambda through #{operation}" do
      source = <<~RUBY
        class Original
          def render = nil
        end
        class Replacement
          def render = nil
        end
        value = Original.new
        #{operation}
      RUBY

      with_project(files: { 'bin/run.rb' => source }) do |root|
        report = Necropsy.analyze(root: root)
        expect_valid_analysis(report)
        expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Replacement#render')
      end
    end
  end
end

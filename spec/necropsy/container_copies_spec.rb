# frozen_string_literal: true

RSpec.describe 'conversions after copying literal containers' do
  def analyze(operation, overrides: '')
    source = <<~RUBY
      class Original
        private def to_s = 'original'
        private def to_proc = ->(item) { item }
      end
      class Replacement
        private def to_s = 'replacement'
        private def to_proc = ->(item) { item }
      end
      #{overrides}
      #{operation}
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  %w[dup clone].product([['[Original.new]', '0'], ['{ item: Original.new }', ':item']]).each do |operation, (literal, key)|
    it "uses the replacement in a #{operation} of #{literal} for String conversion" do
      report = analyze("source = #{literal}; copy = source.#{operation}; copy[#{key}] = Replacement.new; String(copy[#{key}])")
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).to include('Original#to_s')
      expect(ids).not_to include('Replacement#to_s')
    end

    it "retains a write made before the #{operation} of #{literal}" do
      report = analyze("source = #{literal}; source[#{key}] = Replacement.new; copy = source.#{operation}; String(copy[#{key}])")
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).to include('Original#to_s')
      expect(ids).not_to include('Replacement#to_s')
    end

    it "keeps the original separate from the #{operation} of #{literal} for block conversion" do
      report = analyze("source = #{literal}; copy = source.#{operation}; source[#{key}] = Replacement.new; item = copy[#{key}]; [1].map(&item)")
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Replacement#to_proc')
      expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Original#to_proc').graph_id)
    end
  end

  it 'reaches the replacement block converter after a copy write' do
    report = analyze('a = [Original.new]; v = a.dup; v[0] = Replacement.new; v = v[0]; [1].map(&v)')
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Replacement#to_proc').graph_id)
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Original#to_proc')
  end

  [
    ['def source.dup = []', '[Original.new]', 'dup', '0'],
    ['class << source; def dup = []; end', '[Original.new]', 'dup', '0'],
    ['1.times { def source.dup = []; end }', '[Original.new]', 'dup', '0'],
    ['def source.[](index) = Replacement.new', '[Original.new]', 'clone', '0'],
    ['', '[Original.new]', 'dup', '0', 'class Array; def dup = []; end'],
    ['', '{ item: Original.new }', 'clone', ':item', 'class Hash; def initialize_copy(*) = clear; end'],
    ['', '[Original.new]', 'clone', '0', 'class Object; def initialize_clone(*) = clear; end'],
    ['', '[Original.new]', 'dup', '0', 'List = Array; List.define_method(:dup) { [] }']
  ].each do |setup, literal, operation, key, overrides|
    it "does not claim the original converter with #{overrides || setup}" do
      report = analyze("source = #{literal}; #{setup}; String(source.#{operation}[#{key}])", overrides: overrides)
      expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Original#to_s').graph_id)
    end
  end

  it 'keeps nested member identity in a shallow copy of a frozen array' do
    statements = Prism.parse('member = [Original.new]; source = [member].freeze; copy = source.clone; copy[0]').value.statements
    flow = Necropsy::FlowInterpreter.new(constant_resolver: ->(name) { name }).analyze(statements)

    expect(flow.fact_for(statements.body[2])).not_to equal(flow.fact_for(statements.body[1]))
    expect(flow.return_fact).to equal(flow.fact_for(statements.body.first))
  end

  it 'keeps a frozen clone unchanged when a write is attempted' do
    statements = Prism.parse('copy = [Original.new].freeze.clone; copy[0] = Replacement.new; copy[0]').value.statements
    flow = Necropsy::FlowInterpreter.new(constant_resolver: ->(name) { name }).analyze(statements)

    expect(flow.return_fact).to have_attributes(values: ['Original'])
  end

  it 'can write to a dup of a frozen literal' do
    report = analyze('copy = [Original.new].freeze.dup; copy[0] = Replacement.new; item = copy[0]; [1].map(&item)')
    expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Replacement#to_proc').graph_id)
  end

  %w[dup clone].each do |operation|
    it "retains reads of the original after an overridden #{operation}" do
      report = analyze("source = [Original.new]; def source.#{operation} = super; source.#{operation}; String(source[0])")
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Original#to_s')
    end

    it "preserves both possible origins for a #{operation} after a branch" do
      report = analyze(<<~RUBY)
        original = [Original.new]
        rows = [original]
        source = ARGV.empty? ? rows : [original.dup]
        rows[0] = source[0].#{operation}
        source[0] << Replacement.new
        String(rows.first.first)
        String(source.last.last)
      RUBY
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Original#to_s', 'Replacement#to_s')
    end
  end

  [
    'items = [[Original.new]]; def items.first = [Replacement.new]; items.first[0]',
    'items = [Original.new]; def items.first = [Replacement.new]; items.first[0]',
    'items = []; def items.[](i) = [Replacement.new]; items[0][0]',
    'items = [[Original.new]]; def items.first = Replacement.new; items.first',
    'items = [Original.new]; def items.tap = Replacement.new; items.tap {}',
    'items = [[Original.new]]; def items.first = [Replacement.new]; items.clone.first[0]',
    'items = [[Original.new]]; def items.initialize_copy(*) = replace([[Replacement.new]]); items.clone[0][0]',
    'items = { a: Original.new }; def items.dup = Replacement.new; items.dup',
    'items = { a: Original.new }; def items.fetch(*) = [Replacement.new]; items.fetch(:a)[0]',
    'items = [[Original.new]]; def items.first = [Replacement.new]; begin; items << Original.new; rescue; end; items.first[0]',
    'items = [[Original.new]]; def items.first = [Replacement.new]; row = ARGV.empty? ? items : [[Original.new]]; row.first[0]',
    'items = [[Original.new]]; items.define_singleton_method(:last) { [Replacement.new] }; items.last[0]',
    'items = [[Original.new]]; 1.times { def items.[](index) = [Replacement.new] }; items[-1][0]',
    'items = { a: [Original.new] }; def items.[](index) = [Replacement.new]; items[:b] = nil; items[:a][0]',
    'items = [Original.new]; def items.tap = [Replacement.new]; items.tap {}[0]',
    'items = [Original.new]; def items.tap = yield [Replacement.new]; items.tap { |row| row }[0]',
    'items = [Original.new]; def items.tap = yield [Original.new]; items.tap { [Replacement.new] }[0]',
    'items = []; def items.tap = yield; row = items.tap do; [Replacement.new]; rescue; []; end; row[0]',
    'items = [Original.new]; def items.tap = yield [Original.new]; items.tap { |row| [Replacement.new] }[0]',
    'items = [Original.new]; items.define_singleton_method(:first, &-> { [Replacement.new] }); items.first[0]',
    'items = [[Original.new]]; def items.dup = [[Replacement.new]]; items.dup[0][0]',
    'items = [[Original.new]]; def items.initialize_clone(*) = replace([[Replacement.new]]); items.clone[0][0]'
  ].each do |operation|
    it "keeps converters selected from custom container results in #{operation}" do
      report = analyze("item = (#{operation}); String(item); [1].map(&item)")
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).not_to include('Replacement#to_s', 'Replacement#to_proc')
    end
  end

  it 'does not apply a singleton override to other arrays' do
    report = analyze(<<~RUBY)
      items = [[Original.new]]
      def items.first = [Replacement.new]
      String([[Original.new]].first[0])
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Replacement#to_s')
  end

  it 'keeps the native copy when a singleton override is conditional' do
    report = analyze(<<~RUBY)
      items = [Original.new]
      def items.dup = [Replacement.new] if ARGV.any?
      String(items.dup[0])
    RUBY
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Original#to_s', 'Replacement#to_s')
  end

  it 'does not inherit a singleton reader on dup' do
    report = analyze('items = [Original.new]; def items.first = Replacement.new; String(items.dup.first)')
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Replacement#to_s')
  end

  %w[initialize_clone initialize_copy].each do |hook|
    it "keeps the native clone populated by super in #{hook}" do
      report = analyze("items = [Original.new]; def items.#{hook}(*); super; [Replacement.new]; end; String(items.clone[0])")
      ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(ids).to include('Replacement#to_s')
      expect(ids).not_to include('Original#to_s')
    end

    ['replace([Replacement.new]); return nil', 'super; self[0] = Replacement.new; [Ignored.new]'].each do |body|
      it "uses clone writes before the final expression in #{hook} with #{body}" do
        report = analyze(<<~RUBY)
          class Ignored
            private def to_s = 'ignored'
            private def to_proc = ->(item) { item }
          end
          items = [Original.new]
          def items.#{hook}(*); #{body}; end if ARGV.any?
          item = items.clone[0]
          String(item)
          [1].map(&item)
        RUBY
        ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
        expect(ids).to include('Ignored#to_s', 'Ignored#to_proc')
        expect(ids).not_to include('Original#to_s', 'Original#to_proc', 'Replacement#to_s', 'Replacement#to_proc')
      end
    end
  end

  it 'lets a later super replace earlier clone hook writes' do
    report = analyze(<<~RUBY)
      items = [Original.new]
      def items.initialize_clone(*)
        replace([Replacement.new])
        super
      end
      String(items.clone[0])
    RUBY
    ids = report.actionable_candidates.map { |finding| finding.node.symbol_id }
    expect(ids).to include('Replacement#to_s')
    expect(ids).not_to include('Original#to_s')
  end

  it 'ignores the value returned by a clone hook' do
    report = analyze('items = [Original.new]; def items.initialize_clone(*) = [Replacement.new]; String(items.clone[0])')
    expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).to include('Replacement#to_s')
    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Original#to_s').graph_id)
  end

  ['selected.first', 'selected[1].first'].each do |expression|
    it "preserves a singleton reader on #{expression} after a possible alias write" do
      report = analyze(<<~RUBY)
        left = [Original.new]
        left << left
        right = [Original.new]
        right << right
        def left.first = Replacement.new
        selected = ARGV.empty? ? left : right
        selected[0] = Original.new
        String(#{expression})
      RUBY
      expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Replacement#to_s')
    end
  end
end

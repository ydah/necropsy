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
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  [
    '1.times { value = Replacement.new }',
    '(-> { value = Replacement.new }).call',
    '[Replacement.new].each { |item| value = item }',
    '1.times { [Replacement.new].each { value = _1 } }',
    '1.times { if ARGV.empty?; value = Replacement.new; break; end }',
    'other = Original.new; 2.times { value = other; other = Replacement.new }',
    '(->(item) { value = item }).call(Replacement.new)',
    'write = -> { value = Replacement.new }; write.call',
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
end

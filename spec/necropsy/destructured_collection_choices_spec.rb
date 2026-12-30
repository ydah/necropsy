# frozen_string_literal: true

RSpec.describe 'conversions of branch-selected destructured arguments' do
  [
    ['Left.new', 'Right.new', ''],
    ['Factory.left', 'Factory.right', ''],
    ['Factory.left', 'Right.new', ''],
    ['[Factory.left]', '[Factory.right]', '.first'],
    ['{ value: Factory.left }', '{ value: Factory.right }', '[:value]']
  ].each do |left, right, reader|
    it "retains the converters selected through #{left} and #{right}" do
      source = <<~RUBY
        class Left
          private def to_s = 'left'
        end
        class Right
          private def to_s = 'right'
        end
        class Ignored
          private def to_s = 'ignored'
        end
        class Factory
          def self.left = Left.new
          def self.right = Right.new
          def self.select((value, _)) = value
        end
        items = ARGV.empty? ? [#{left}, Ignored.new] : [#{right}, Ignored.new]
        String(Factory.select(items)#{reader})
      RUBY

      with_project(files: { 'bin/run.rb' => source }) do |root|
        report = Necropsy.analyze(root: root)
        expect_valid_analysis(report)

        statuses = report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
        expect(statuses).to include('Left#to_s' => :blocked, 'Right#to_s' => :blocked, 'Ignored#to_s' => :unreachable)
      end
    end
  end

  it 'follows both forwarded parameters through a nested pattern' do
    source = <<~RUBY
      class Left
        private def to_proc = ->(value) { value }
      end
      class Right
        private def to_proc = ->(value) { value }
      end
      class Ignored
        private def to_proc = ->(value) { value }
      end
      class Consumer
        def self.consume(((_, callback), _)) = [1].map(&callback)
        def self.forward(left, right)
          consume(ARGV.empty? ? [[Ignored.new, left]] : [[Ignored.new, right]])
        end
      end
      Consumer.forward(Left.new, Right.new)
    RUBY

    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect_valid_analysis(report)

      candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(candidates).not_to include('Left#to_proc', 'Right#to_proc')
      expect(candidates).to include('Ignored#to_proc')
    end
  end
end

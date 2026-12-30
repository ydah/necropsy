# frozen_string_literal: true

RSpec.describe 'conversions of elements from returned arrays' do
  [
    ['ARGV.empty? ? [A.new] : [B.new, C.new]', 'String(Data.items.first)', %w[A B]],
    ['ARGV.empty? ? [A.new] : [B.new, C.new]', 'String(Data.items.last)', %w[A C]],
    ['ARGV.empty? ? [A.new] : [B.new, C.new]', 'String(Data.items.at(1))', %w[C]],
    ['ARGV.empty? ? [] : [B.new, C.new]', 'String(Data.items.first)', %w[B]],
    ['return [A.new] if ARGV.empty?; return [B.new, C.new]', 'String(Data.items.first)', %w[A B]],
    ['ARGV.empty? ? [A.new] : [B.new]', 'String(Data.items.first)', %w[A B]],
    ['ARGV.empty? ? [A.new] : [B.new]', 'Data.consume(*Data.items)', %w[A B]],
    ['ARGV.empty? ? [B.new] : [B.new, C.new]', 'Data.trailing(*Data.items, A.new)', %w[A]]
  ].each do |body, expression, used|
    it "tracks #{expression} when the producer runs #{body}" do
      files = {
        'lib/data.rb' => <<~RUBY,
          class A
            private def to_s = 'A'
            private def to_proc = ->(item) { item }
          end
          class B
            private def to_s = 'B'
            private def to_proc = ->(item) { item }
          end
          class C
            private def to_s = 'C'
            private def to_proc = ->(item) { item }
          end
          class Data
            def self.items
              #{body}
            end
            def self.consume(item) = [1].map(&item)
            def self.trailing(*, item) = [1].map(&item)
          end
        RUBY
        'bin/run.rb' => "require_relative '../lib/data'\n#{expression}\n",
        '.necropsy.yml' => "cache:\n  enabled: true\n"
      }
      with_project(files: files) do |root|
        %i[miss hit].each do |status|
          report = Necropsy.analyze(root: root)
          expect_valid_analysis(report)
          expect(report.project.scan_cache_status).to eq(status)
          conversion = expression.start_with?('String') ? 'to_s' : 'to_proc'
          symbols = %w[A B C].map { |name| "#{name}##{conversion}" }
          candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id } & symbols
          expect(candidates).to match_array(symbols - used.map { |name| "#{name}##{conversion}" })
        end
      end
    end
  end
end

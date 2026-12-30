# frozen_string_literal: true

RSpec.describe 'conversions through forwarded returns' do
  [
    ['def self.run(value) = wrap(value)', 'Data.run(A.new)', %w[A]],
    ['def self.run(value) = wrap(value)', 'Data.run(Data.run(A.new))', %w[A]],
    ['def self.run(value) = wrap(wrap(value))', 'Data.run(Data.run(A.new))', %w[A]],
    ['def self.run(value) = wrap(wrap(value))', 'Data.run(Data.run(B.new)); Data.run(Data.run(A.new))', %w[A]],
    ['def self.run(value) = wrap(wrap(run(value)))', 'Data.run(A.new)', []],
    ['def self.again(value) = wrap(value); def self.run(value) = again(again(value))', 'Data.run(A.new)', %w[A]],
    ['def self.run(value) = wrap(value)', 'Data.run(Data.run(B.new)); Data.run(Data.run(A.new))', %w[A]],
    ['def self.run(value) = wrap(value)', 'Data.run(B.new); Data.run(A.new)', %w[A]],
    ['def self.run(value:) = wrap(value)', 'Data.run(value: A.new)', %w[A]],
    ['def self.run(*values) = wrap(values.last)', 'Data.run(B.new, A.new)', %w[A]],
    ['def self.run(value) = wrap(value)', 'Data.run(Data.items)[:a]', %w[A]],
    ['def self.run(value) = wrap(wrap(value))', 'Data.run(Data.items)[:a]', %w[A]],
    ['def self.run(value) = wrap(value)', 'Data.run({a: A.new, b: B.new})[:a]', %w[A]],
    ['def self.run(value) = [wrap(value), wrap(B.new)].first', 'Data.run(A.new)', %w[A]],
    ['def self.run(value) = ARGV.empty? ? wrap(value) : wrap(B.new)', 'Data.run(A.new)', %w[A B]],
    ['def self.run(value) = ARGV.empty? ? wrap(value) : run(value)', 'Data.run(A.new)', %w[A]],
    ['def self.run(value) = run(value)', 'Data.run(A.new)', []],
    ['def self.run = Child', 'Data.run.new(A.new)', %w[A]]
  ].each do |definition, expression, used|
    it "tracks #{expression} through #{definition}" do
      files = {
        'lib/data.rb' => <<~RUBY,
          class A
            private def to_s = 'A'
          end
          class B
            private def to_s = 'B'
          end
          class Data
            def self.wrap(item) = item
            def self.items = {a: A.new, b: B.new}
            #{definition}
          end
          class Parent
            def self.new(value) = value
          end
          class Child < Parent
            def self.new(value) = super(Data.wrap(value))
          end
        RUBY
        'bin/run.rb' => "require_relative '../lib/data'\nString(begin; #{expression}; end)\n",
        '.necropsy.yml' => "cache:\n  enabled: true\n"
      }
      with_project(files: files) do |root|
        %i[miss hit].each do |status|
          report = Necropsy.analyze(root: root)
          expect_valid_analysis(report)
          expect(report.project.scan_cache_status).to eq(status)
          candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }.grep(/#to_s\z/)
          expect(candidates).to match_array((%w[A B] - used).map { |name| "#{name}#to_s" })
        end
      end
    end
  end
end

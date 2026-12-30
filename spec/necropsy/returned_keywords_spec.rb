# frozen_string_literal: true

RSpec.describe 'element conversions through returned keyword hashes' do
  [
    ['items', 'items', 'Data.wrap(a: A.new, b: B.new)[:a]', %w[A]],
    ['items', 'items', 'Data.wrap(**{a: A.new, b: B.new})[:b]', %w[B]],
    ['items', 'items', 'Data.wrap(**Data.items)[:a]', %w[A]],
    ['items', 'items', 'Data.wrap(a: Data.replacement, b: B.new)[:a]', %w[C]],
    ['items', 'items', 'Data.wrap("a" => A.new, a: B.new)["a"]', %w[A]],
    ['items', 'items', 'Data.wrap("a" => A.new, a: B.new)[:a]', %w[B]],
    ['items', 'items', 'Data.wrap("a" => B.new, **Data.string_items)["a"]', %w[A]],
    ['items', 'items', 'Data.wrap(**Data.string_items, "a" => B.new)["a"]', %w[B]],
    ['items', 'items', 'Data.wrap("a" => Data.replacement)["a"]', %w[C]],
    ['items', 'items', 'Data.public_send(:wrap, a: A.new, b: B.new)[:a]', %w[A]],
    ['first, items', 'items', 'Data.wrap(B.new, a: A.new)[:a]', %w[A]],
    ['first, items', 'first', 'Data.wrap({a: C.new}, a: A.new)[:a]', %w[C]],
    ['*rest, items', 'items', 'Data.wrap(B.new, a: A.new)[:a]', %w[A]],
    ['**items', 'items', 'Data.wrap(a: A.new, b: B.new)[:a]', %w[A]],
    ['**items', 'items', 'Data.wrap(**Data.string_items)["a"]', %w[A]],
    ['a:, **items', 'items', 'Data.wrap(a: A.new, b: B.new)[:a]', []],
    ['a:, **items', 'items', 'Data.wrap(a: A.new, b: B.new)[:b]', %w[B]],
    ['items', 'items[:a] = Data.replacement; items', 'Data.wrap(a: A.new, b: B.new)[:a]', %w[C]],
    ['items', '{a: C.new}', 'Data.wrap(a: A.new, b: B.new)[:a]', %w[C]]
  ].each do |parameters, body, expression, used|
    it "tracks #{expression} through wrap(#{parameters}) with body #{body}" do
      files = {
        'lib/data.rb' => <<~RUBY,
          class A
            private def to_s = 'A'
          end
          class B
            private def to_s = 'B'
          end
          class C
            private def to_s = 'C'
          end
          class Data
            def self.items = {a: A.new, b: B.new}
            def self.string_items = {'a' => A.new, a: C.new}
            def self.replacement = C.new
            def self.wrap(#{parameters})
              #{body}
            end
          end
        RUBY
        'bin/run.rb' => "require_relative '../lib/data'\nString(#{expression})\n",
        '.necropsy.yml' => "cache:\n  enabled: true\n"
      }
      with_project(files: files) do |root|
        %i[miss hit].each do |status|
          report = Necropsy.analyze(root: root)
          expect_valid_analysis(report)
          expect(report.project.scan_cache_status).to eq(status)
          if used.one?
            target = report.graph.nodes.fetch("#{used.first}#to_s")
            expect(report.reachability.runtime_paths).to have_key(target.graph_id)
          end
          candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }.grep(/#to_s\z/)
          expect(candidates).to match_array((%w[A B C] - used).map { |name| "#{name}#to_s" })
        end
      end
    end
  end

  it 'preserves keyword packing without putting invalid key bytes in the scan cache or reports' do
    files = {
      'lib/data.rb' => 'class Data; def self.wrap(items) = items.size; end',
      'bin/run.rb' => <<~'RUBY',
        require_relative '../lib/data'
        Data.wrap("\xff" => 1)
      RUBY
      '.necropsy.yml' => "cache:\n  enabled: true\n"
    }
    with_project(files: files) do |root|
      %i[miss hit].each do |status|
        report = Necropsy.analyze(root: root)
        expect_valid_analysis(report)
        expect(report.project.scan_cache_status).to eq(status)
        expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Data.wrap').graph_id)
        expect { JSON.parse(report.to_json(include_graph: true)) }.not_to raise_error
      end
    end
  end
end

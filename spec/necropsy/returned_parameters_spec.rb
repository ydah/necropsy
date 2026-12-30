# frozen_string_literal: true

RSpec.describe 'element conversions through a returned parameter' do
  [
    ['items', 'Data.wrap(Data.hash)[:a]', %w[A]],
    ['items', 'value = Data.hash; value[:a] = Data.replacement; Data.wrap(value)[:a]', %w[C]],
    ['items', 'value = Data.array; value.reverse!; Data.wrap(value).first', %w[B]],
    ['items', 'value = Data.hash; shared = value; shared[:a] = C.new; Data.wrap(value)[:a]', %w[C]],
    ['items', 'value = Data.hash; out = Data.forward value, value[:a] = C.new; out[:a]', %w[C]],
    ['items', 'value = Data.hash; value[:a] = C.new; Data.named(items: value)[:a]', %w[C]],
    ['items', 'value = ARGV.empty? ? Data.hash : Data.hash; value[:a] = C.new; Data.wrap(value)[:a]', %w[A C]],
    ['items', "value = Data.hash; #{'value[:a] = B.new; ' * 8}value[:a] = C.new; Data.wrap(value)[:a]", %w[A B C]],
    ['items', 'value = Data.hash; value[:a] = C.new if ARGV.empty?; Data.wrap(value)[:a]', %w[A C]],
    ['items', 'value = Data.hash; picked = Data.wrap(value)[:a]; value[:a] = C.new; picked', %w[A]],
    ['items', 'value = Data.hash; value[:a] = B.new; Data.wrap(value) { value[:a] = C.new }[:a]', %w[B]],
    ['items[:a] = B.new; items', 'value = Data.hash; value[:a] = C.new; Data.wrap(value)[:a]', %w[B]],
    ['items', 'value = Data.hash; value[:a] = C.new; out = Data.wrap(value); out[:a] = B.new; out[:a]', %w[B]],
    ['items[:a] = Data.replacement; items', 'Data.wrap(Data.hash)[:a]', %w[C]],
    ['items[:a] = Data.replacement; items', 'Data.wrap({a: A.new, b: B.new})[:a]', %w[C]],
    ['items', 'Data.wrap(Data.array).first', %w[A]],
    ['items.method(:store).call(:a, Data.replacement); items', 'Data.wrap(Data.hash)[:a]', %w[A C]],
    ['put = items.public_method(:[]=); put[0, Data.replacement]; items', 'Data.wrap(Data.array).first', %w[A C]],
    ['items', 'Data.select([Data.array, Data.array]).first', %w[B C]],
    ['items', 'Data.select([[A.new], [A.new]]).first', %w[B C]],
    ['items', 'Data.right([[A.new], [B.new, C.new]]).last', %w[C]],
    ['items', 'Data.right([A.new, {a: B.new, b: A.new}])[:a]', %w[B]],
    ['items', 'Data.right([A.new, [Data.replacement]]).first', %w[C]],
    ['items', 'Data.right(Data.pair).first', %w[B]],
    ['items', 'Data.right(Data.pair).last', %w[C]],
    ['items', 'Data.right(Data.ordered).last', %w[B]],
    ['items', 'Data.right(Data.keyed)[:a]', %w[C]],
    ['items[0] = Data.replacement; items', 'Data.wrap(Data.array).first', %w[C]],
    ['items[0] = Data.replacement; items', 'Data.wrap([A.new, B.new]).first', %w[C]],
    ['items', 'Data.wrap({"a" => Data.replacement})["a"]', %w[C]],
    ['items', 'Data.wrap([Data.replacement]).first', %w[C]],
    ['items', 'Data.wrap({a: ARGV.empty? ? A.new : Data.replacement})[:a]', %w[A C]],
    ['items[:a] = Data.replacement; items', 'result = Data.wrap(Data.hash); result[:a] = B.new; result[:a]', %w[B]],
    ['return items if ARGV.empty?; items[:a] = Data.replacement; items', 'Data.wrap(Data.hash)[:a]', %w[A C]],
    ['items.rotate!; items', 'Data.rotate(2).first', %w[A B C]],
    ['items', 'Data.wrap(Data.recursive)[:a]', %w[A]]
  ].each do |body, expression, used|
    it "tracks #{expression} from a wrapper that runs #{body}" do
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
            def self.hash = {a: A.new, b: B.new}
            def self.array = [A.new, B.new]
            def self.replacement = C.new
            def self.wrap(items)
              #{body}
            end
            def self.forward(items, _later) = wrap(items)
            def self.named(items:) = items
            def self.pair = [A.new, [B.new, Data.replacement]]
            def self.ordered = [B.new, Data.array]
            def self.keyed = [A.new, {a: Data.replacement, b: B.new}]
            def self.right((_, items)) = items
            def self.select((left, right))
              left[0] = B.new
              right[0] = C.new
              ARGV.empty? ? left : right
            end
            def self.rotate(count)
              count.zero? ? [A.new, B.new, C.new] : wrap(rotate(count - 1))
            end
            def self.recursive
              ARGV.empty? ? hash : wrap(recursive)
            end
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

  it 'leaves unrelated scalar hash values out of the exported graph' do
    files = {
      'lib/data.rb' => 'class Data; def self.wrap(items) = nil; end',
      'bin/run.rb' => "require_relative '../lib/data'\nData.wrap({ a: 'not-a-receiver' })"
    }
    with_project(files: files) do |root|
      report = Necropsy.analyze(root: root)
      expect_valid_analysis(report)
      expect(JSON.generate(report.to_h(include_graph: true))).not_to include('not-a-receiver')
    end
  end

  [
    ['*args', '[Item.new]', 'items(n - 1, *items(n - 1))', 'items(1).first'],
    ['**args', '{x: Item.new}', 'items(n - 1, **items(n - 1))', 'items(1)[:x]']
  ].each do |arguments, base, recursion, expression|
    it "stops at recursive #{arguments} while preserving a concrete return" do
      files = {
        'lib/item.rb' => <<~RUBY,
          class Item
            private def to_s = 'item'
            def self.items(n, #{arguments})
              return #{base} if n.zero?
              #{recursion}
            end
          end
        RUBY
        'bin/run.rb' => "require_relative '../lib/item'\nString(Item.#{expression})"
      }
      with_project(files: files) do |root|
        2.times do
          report = Necropsy.analyze(root: root)
          expect_valid_analysis(report)
          expect(report.actionable_candidates.map { |finding| finding.node.symbol_id }).not_to include('Item#to_s')
        end
      end
    end
  end
end

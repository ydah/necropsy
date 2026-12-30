# frozen_string_literal: true

RSpec.describe 'element conversions through returned collection parameters' do
  [
    ['a = first, b = outer([a, a]).first, items = [b]', 'Factory.wrap.first', %w[First]],
    ['a = first, b = outer([a, a]).first, items = [b]', 'Factory.wrap(Second.new).first', %w[Second]],
    ['a = first, b = outer({ key: a })[:key], items = [b]', 'ChildFactory.forward.first', %w[Second]],
    ['a = first, b = outer([a]).first, c = outer([b]).first, items = [c]', 'Factory.wrap.first', %w[First]],
    ['item', 'Factory.wrap(Second.new)[:key]', %w[Second], '{ key: item }'],
    ['item', 'Factory.wrap(Second.new)["key"]', %w[Second], '{ "key" => item }'],
    ['item', 'Factory.wrap(Second.new)[:key]', %w[First], '{ key: first }'],
    ['item', 'ChildFactory.forward(First.new)[:key]', %w[Second], '{ key: first }'],
    ['item', 'Factory.wrap(Second.new)[:key]', %w[Second], '{ key: outer({ key: item })[:key] }'],
    ['item, other = first', 'Factory.wrap(Second.new).first', %w[First Second], '[ARGV.empty? ? item : other]'],
    ['item', 'Factory.wrap(Second.new).first', %w[First Second], '[ARGV.empty? ? item : first]'],
    ['item', 'Factory.wrap(Second.new)[:key]', %w[First Second], '{ key: ARGV.empty? ? item : first }'],
    ['item', 'Factory.wrap(Second.new)[:key]', %w[First Second], 'outer({ key: ARGV.empty? ? item : first })'],
    ['item', 'Factory.wrap(Second.new).first', %w[First Second], '(v = [item]; def v.first = First.new; v)'],
    ['item', 'Factory.wrap(Second.new)[:key]', %w[First Second], '(v = { key: item }; def v.[](k) = First.new; v)'],
    ['item = first, items = [outer([item]).first]', 'Factory.wrap.first', %w[First]],
    ['item = first, items = [outer([item]).first]', 'ChildFactory.forward.first', %w[Second]],
    ['item = first, items = [outer([item]).first]', 'Factory.forward(Second.new).first', %w[Second]],
    ['item = first, items = [outer([item]).first]', 'Factory.wrap(Factory.second).first', %w[Second]],
    ['item = first, items = [outer([item]).first]', 'Factory.wrap(nil).first', []],
    ['item = first, items = { key: outer({ key: item })[:key] }', 'Factory.wrap[:key]', %w[First]],
    ['item = first, items = [outer([outer([item]).first]).first]', 'Factory.wrap(Second.new).first', %w[Second]],
    ['item', 'Factory.wrap(Second.new).first', %w[Second], 'outer([item])'],
    ['item', 'Factory.wrap(Second.new).first', %w[Second], 'outer(outer([item]))'],
    ['item', 'Factory.wrap(Second.new).first', %w[Second], 'outer([outer([item]).first])'],
    ['item', 'Factory.wrap(Second.new).first', %w[Second], '[item]'],
    ['item', 'Factory.wrap(Second.new).first', %w[Second], '[outer([item]).first]'],
    ['items = [outer([first, unused]).first, unused]', 'Factory.wrap.first', %w[First]],
    ['items: [outer([first]).first, unused]', 'ChildFactory.forward.first', %w[Second]],
    ['items = { selected: pair.first }', 'Factory.wrap[:selected]', %w[First]],
    ['items = [outer([outer([first]).last]).first]', 'Factory.wrap.first', %w[First]],
    ['items', 'Factory.wrap({selected: Factory.pair.first})[:selected]', %w[First]],
    ['items = [wrap.fetch(0)]', 'Factory.wrap.fetch(0)', []],
    ['items = [ARGV.empty? ? wrap.fetch(0) : first]', 'Factory.wrap.fetch(0)', %w[First], 'items', :blocked],
    ['items = { selected: first, other: unused }', 'Factory.wrap[:selected]', %w[First]],
    ['items = [first, unused]', 'Factory.wrap.first', %w[First]],
    ['item, items = [item, unused]', 'Factory.wrap(Second.new).first', %w[Second]],
    ['item = first, items = [item, second].reverse', 'Factory.wrap.first', %w[Second]],
    ['item = first, items = [item, second].reverse', 'Factory.wrap.last', %w[First]],
    ['item = first, items = [item, second].itself', 'Factory.wrap.first', %w[First]],
    ['item = first, items = [item, unused]', 'Factory.wrap.first', %w[First]],
    ['item = first, items = [item, unused]', 'Factory.wrap(Factory.second).first', %w[Second]],
    ['item = first, items = [item, unused]', 'ChildFactory.forward.first', %w[Second]],
    ['item = first, items = [item, unused]', 'Factory.forward(Second.new).first', %w[Second]],
    ['item = first, items = [item, unused]', 'Factory.wrap(nil).first', []],
    ['item = first, items = [item, unused]', 'Factory.wrap(Unused.new, [Second.new]).first', %w[Second]],
    ['item: first, items: { selected: item }', 'ChildFactory.wrap[:selected]', %w[Second]],
    ['item: first, items: { selected: item }', 'ChildFactory.forward[:selected]', %w[Second]],
    ['item: first, items: { selected: item }', 'Factory.forward(item: nil)[:selected]', []],
    ['items: first', 'Factory.forward(items: Second.new)', %w[Second]],
    ['items: first', 'Factory.forward(items: nil)', []],
    ['items: first', 'ChildFactory.forward', %w[Second], 'items', :blocked],
    ['item: first, items: { selected: item }', 'Factory.wrap(item: Second.new)[:selected]', %w[Second]],
    ['item: first, items: { "selected" => item }', 'Factory.forward(item: Factory.second)["selected"]', %w[Second]],
    ['item = first, other = item, items = [other]', 'Factory.wrap(Second.new).first', %w[Second]],
    ['item = first, items = [item, unused]', 'Factory.wrap(Second.new)', %w[Second], 'inner(items)'],
    ['item = wrap(Second.new), items = [item]', 'Factory.wrap', %w[Second], 'inner(items)', :blocked],
    ['item = (ARGV.empty? ? wrap : first), items = [item]', 'Factory.wrap', %w[First], 'inner(items)', :blocked],
    ['item: first, items: [item]', 'ChildFactory.forward', %w[Second], 'inner(items)', :blocked],
    ['item: first, items: [item]', 'Factory.forward(item: Factory.second)', %w[Second], 'inner(items)', :blocked],
    ['item: first, items: [item]', 'Factory.forward(items: [Second.new])', %w[Second], 'inner(items)'],
    ['item = first, items = (ARGV.empty? ? [item] : [second])', 'Factory.wrap', %w[First Second], 'inner(items)'],
    ['a = first, b = second, items = (ARGV.empty? ? [a] : [b])', 'Factory.wrap', %w[First Second], 'inner(items)'],
    ['items: [first, unused]', 'Factory.wrap.first', %w[First]],
    ['items = [first, unused]', 'ChildFactory.wrap.first', %w[Second]],
    ['items = [first, unused]', 'ChildFactory.forward.first', %w[Second]],
    ['items: [first, unused]', 'ChildFactory.forward.first', %w[Second]],
    ['items: [first, unused]', 'Factory.forward_child.first', %w[Second]],
    ['items: [first, unused]', 'Factory.forward_child(items: [First.new]).first', %w[First]],
    ['items = [first, unused]', 'Factory.wrap([Second.new, Unused.new]).first', %w[Second]],
    ['items', 'Factory.wrap(ARGV.empty? ? { selected: First.new, other: Unused.new } : { selected: Second.new })[:selected]',
     %w[First Second]],
    ['items', 'Factory.wrap(ARGV.empty? ? [First.new, Unused.new] : [Second.new]).first', %w[First Second]],
    ['items = (ARGV.empty? ? [first] : { ignored: unused })', 'Factory.wrap.first', %w[First], 'items', :blocked],
    ['items = (ARGV.empty? ? nil : [first])', 'Factory.wrap&.first', %w[First], 'items', :blocked],
    ['item = (ARGV.empty? ? first : ENV.fetch("X", nil)), items = [item]', 'Factory.wrap.first', %w[First], 'items', :blocked],
    ['item = (ARGV.empty? ? ENV.fetch("X", nil) : first), items = [item]', 'Factory.wrap.first', %w[First], 'items', :blocked],
    ['items = [ARGV.empty? ? first : ENV.fetch("X", nil)]', 'Factory.wrap.first', %w[First], 'items', :blocked],
    ['item = (ARGV.empty? ? first : unknown), items = [item]', 'Factory.wrap.first', %w[First], 'items', :blocked],
    ['item = (ARGV.empty? ? unknown : first), items = [item]', 'Factory.wrap.first', %w[First], 'items', :blocked],
    ['items = (ARGV.empty? ? [first, unused] : nil)', 'Factory.wrap&.first', %w[First], 'items', :blocked],
    ['item = first, items = (ARGV.empty? ? [item, unused] : nil)', 'Factory.forward&.first', %w[First], 'items', :blocked],
    ['items: (ARGV.empty? ? { selected: first } : nil)', 'ChildFactory.forward&.dig(:selected)', %w[Second], 'items', :blocked],
    ['item = first, items = (ARGV.empty? ? [item, unused] : nil)', 'Factory.wrap', %w[First], 'inner(items)', :blocked],
    ['items', 'Factory.wrap(ARGV.empty? ? [First.new] : nil)&.first', %w[First], 'items', :blocked],
    ['items = (ARGV.empty? ? [first] : nil)', 'Factory.wrap([Second.new])&.first', %w[Second]],
    ['items = (ARGV.empty? ? [first, unused] : [second])', 'Factory.wrap.first', %w[First Second]]
  ].each do |parameters, expression, expected, body, status|
    it "tracks converters in String(#{expression}) with #{parameters} through #{body || 'items'}" do
      library = <<~SOURCE
        class First
          private def to_s = 'first'
        end
        class Second
          private def to_s = 'second'
        end
        class Unused
          private def to_s = 'unused'
        end
        class Factory
          def self.first = First.new
          def self.second = Second.new
          def self.unused = Unused.new
          def self.unknown = ENV['X']
          def self.wrap(#{parameters}) = #{body || 'items'}
          def self.inner((one, _)) = one
          def self.outer(items) = items
          def self.pair = [First.new, Unused.new]
          def self.forward(...) = wrap(...)
          def self.forward_child(...) = ChildFactory.wrap(...)
        end
        class ChildFactory < Factory
          def self.first = Second.new
        end
      SOURCE
      files = { 'lib/factory.rb' => library, 'bin/run.rb' => "require_relative '../lib/factory'\nString(#{expression})\n" }
      with_project(files: files, config: { cache: { enabled: true } }) do |root|
        %i[miss hit].each do |phase|
          report = Necropsy.analyze(root: root)
          expect_valid_analysis(report)
          expect(report.project.scan_cache_status).to eq(phase)
          reachable = %w[First Second Unused].select do |owner|
            report.reachability.runtime_paths.key?(report.graph.nodes.fetch("#{owner}#to_s").graph_id)
          end
          expect(reachable).to match_array(expected.one? && status != :blocked ? expected : [])
          candidates = report.actionable_candidates.filter_map do |finding|
            finding.node.owner if finding.node.name == 'to_s'
          end
          expect(candidates).to match_array(%w[First Second Unused] - expected)
        end
      end
    end
  end

  it 'keeps a chain of collection defaults proportional to its source' do
    sizes = [2, 5].map do |depth|
      parameters = ['a0 = [1]']
      depth.times { |i| parameters << "a#{i + 1} = [a#{i}, a#{i}, a#{i}]" }
      source = <<~RUBY
        class Factory
          def self.wrap(#{parameters.join(', ')}) = a#{depth}
        end
        Factory.wrap.first
      RUBY
      with_project(files: { 'bin/run.rb' => source }) do |root|
        JSON.generate(Necropsy.analyze(root: root).graph.method_signatures).bytesize
      end
    end

    expect(sizes.last).to be < 3 * sizes.first
  end
end

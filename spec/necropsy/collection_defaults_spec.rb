# frozen_string_literal: true

RSpec.describe 'element conversions through returned collection parameters' do
  [
    ['items = { selected: first, other: unused }', 'Factory.wrap[:selected]', %w[First]],
    ['items = [first, unused]', 'Factory.wrap.first', %w[First]],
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
    ['items = (ARGV.empty? ? [first, unused] : [second])', 'Factory.wrap.first', %w[First Second]]
  ].each do |parameters, expression, expected|
    it "tracks converters in String(#{expression}) with #{parameters}" do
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
          def self.wrap(#{parameters}) = items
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
          expect(reachable).to match_array(expected.one? ? expected : [])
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

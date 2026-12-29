# frozen_string_literal: true

RSpec.describe 'RuboCop node pattern methods' do
  def scan_source(source)
    scan_project(create_project(files: { 'lib/cop.rb' => source }))
  end

  it 'records literal matcher and search declarations on descendant cops and follows their calls' do
    source = <<~SOURCE
      class CustomBase < RuboCop::Cop::Base; end
      class Check < CustomBase
        private
        def_node_matcher :literal?, <<~PATTERN
          (int _)
        PATTERN
        self.def_node_search 'literals', pattern, limit: default_limit
      end
      Check.new.literal?(input)
      Check.new.literals(input)
    SOURCE
    root = create_project(files: { 'bin/check.rb' => source })
    report = Necropsy.analyze(root: root)
    matcher = report.graph.nodes.fetch('Check#literal?')
    search = report.graph.nodes.fetch('Check#literals')
    expect(matcher).to have_attributes(defined_via: :def_node_matcher, visibility: :public, line: 4)
    expect(search).to have_attributes(defined_via: :def_node_search, visibility: :public, line: 7)
    expect(report.reachability.runtime_alive).to include(matcher.graph_id, search.graph_id)
    expect(report.graph.call_sites.map(&:message)).to include('pattern', 'default_limit')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'preserves physical identities for explicit macro extensions including shorthand in RuboCop' do
    scan = scan_source(<<~SOURCE)
      module Patterns
        extend ::RuboCop::AST::NodePattern::Macros
        def_node_search :matches, "(int _)"
        def_node_search :matches, "(int _)"
      end
      module RuboCop
        module Custom
          extend NodePattern::Macros
          def_node_matcher :value?, "(int _)"
        end
      end
    SOURCE

    matches = scan.nodes.select { |node| node.symbol_id == 'Patterns#matches' }
    expect(matches.map(&:definition_id).uniq.size).to eq(2)
    expect(scan.nodes.map(&:symbol_id)).to include('RuboCop::Custom#value?')
  end

  it 'limits dynamic name uncertainty to the declaring owner and visits argument expressions' do
    scan = scan_source(<<~SOURCE)
      class Checker < RuboCop::Cop::Cop
        def_node_matcher computed_name, pattern_source
      end
    SOURCE

    expect(scan.semantic_blockers).to include(
      have_attributes(kind: :dynamic_generated_methods, scope_kind: :owner, scope_value: 'Checker')
    )
    expect(scan.call_sites.map(&:message)).to include('computed_name', 'pattern_source')
  end

  it 'keeps unrelated methods, receivers, instance calls and incomplete declarations as ordinary calls' do
    scan = scan_source(<<~SOURCE)
      module Other
        extend NodePattern::Macros
        def_node_search :not_a_cop, "(int _)"
      end
      class Unrelated
        include RuboCop::AST::NodePattern::Macros
        def_node_matcher :instance_mixin, "(int _)"
      end
      class Checker < RuboCop::Cop::Base
        Other.def_node_matcher :explicit, "(int _)"
        def_node_search :missing
        def run
          def_node_matcher :inside_method, "(int _)"
        end
      end
    SOURCE

    expect(scan.nodes.select(&:method?).map(&:symbol_id)).to eq(['Checker#run'])
    expect(scan.call_sites.map(&:message).grep(/\Adef_node_/).size).to eq(5)
  end
end

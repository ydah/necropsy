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

  it 'follows implicit matcher and search predicates from a RuboCop callback' do
    source = <<~RUBY
      class Checker < RuboCop::Cop::Base
        def_node_matcher :candidate?, '(send #offending_receiver? :=== _)'
        def_node_search :matches?, <<~PATTERN
          (send $#captured? :=== [!#excluded? {"#quoted?" /#regexp?/ #Matcher.allowed? node_predicate?}]) # with #comment?
        PATTERN
        def_node_matcher :unused?, '(send #spare _ _)'

        def on_send(node)
          candidate?(node)
          matches?(node)
        end

        private

        def offending_receiver?(node) = helper(node)
        def captured?(node) = node
        def excluded?(node) = node
        def helper(node) = node
        def spare(node) = node
      end
    RUBY
    root = create_project(files: { 'lib/cop.rb' => source }, config: { frameworks: ['rubocop'] })
    report = Necropsy.analyze(root: root)
    alive = %w[candidate? matches? offending_receiver? captured? excluded? helper].map do |name|
      report.graph.nodes.fetch("Checker##{name}").graph_id
    end

    expect(report.reachability.runtime_alive).to include(*alive)
    search = report.graph.nodes.fetch('Checker#matches?')
    sites = report.graph.call_sites.select { |site| site.caller_id == search.graph_id }
    expect(sites).to contain_exactly(
      have_attributes(message: 'captured?', receiver_kind: :implicit, receiver_name: 'Checker'),
      have_attributes(message: 'excluded?', receiver_kind: :implicit, receiver_name: 'Checker')
    )
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).to include('Checker#spare')
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'treats a generated event handler as a RuboCop callback' do
    source = <<~RUBY
      class Checker < RuboCop::Cop::Base
        def_node_matcher :on_send, '#allowed?'
        def_node_search :after_block, '#found?'
        private def allowed?(node) = true
        private def found?(node) = true
      end
    RUBY
    root = create_project(files: { 'lib/cop.rb' => source }, config: { frameworks: ['rubocop'] })
    report = Necropsy.analyze(root: root)
    expect(report.reachability.runtime_alive).to include(
      *%w[on_send after_block allowed? found?].map { |name| report.graph.nodes.fetch("Checker##{name}").graph_id }
    )
  end

  it 'resolves qualified matcher predicates from the generated method namespace' do
    source = <<~RUBY
      module Matcher
        module_function

        def allowed?(node) = downstream(node)
        def downstream(node) = node
        def absolute?(node) = node
      end
      module Rules
        module Matcher
          def self.allowed?(node) = node
          def self.explicit?(node) = node
        end
        class Checker < RuboCop::Cop::Base
          module Tools
            def self.allowed?(node) = node
          end

          def_node_matcher :candidate?, <<~PATTERN
            (send {#Matcher.allowed? #::Matcher.absolute? #Rules::Matcher.explicit? #Tools.allowed?} :=== _)
          PATTERN
          def on_send(node) = candidate?(node)
          private def allowed?(node) = node
        end
      end
    RUBY
    root = create_project(files: { 'lib/cop.rb' => source }, config: { frameworks: ['rubocop'] })
    report = Necropsy.analyze(root: root)
    graph = report.graph
    matcher = graph.nodes.fetch('Rules::Checker#candidate?')
    sites = graph.call_sites.select { |site| site.caller_id == matcher.graph_id }

    expect(sites).to all(have_attributes(receiver_kind: :constant, file: matcher.file, line: matcher.line))
    expect(sites.map { |site| [site.receiver_name, site.message] }).to contain_exactly(
      ['Matcher', 'allowed?'], ['Matcher', 'absolute?'], ['Rules::Matcher', 'explicit?'], ['Rules::Checker::Tools', 'allowed?']
    )
    alive = %w[Matcher.allowed? Matcher.downstream Matcher.absolute? Rules::Matcher.explicit? Rules::Checker::Tools.allowed?]
    expect(report.reachability.runtime_alive).to include(*alive.map { |name| graph.nodes.fetch(name).graph_id })
    dead = %w[Rules::Matcher.allowed? Rules::Checker#allowed?].map { |name| graph.nodes.fetch(name).graph_id }
    expect(report.reachability.runtime_alive & dead).to be_empty
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'skips qualified-looking text in large regexp literals, strings and comments, and rejects malformed receivers' do
    regexp_contents = '#Matcher.regexp? ' * 8_192
    scan = scan_source(<<~RUBY)
      module Matcher; end
      class Checker < RuboCop::Cop::Base
        def_node_matcher :candidate?, <<~'PATTERN'
          (str {/#{regexp_contents}\\/#Matcher.regexp?/ "#Matcher.quoted?" #Matcher.allowed?}) # see #Matcher.comment?
        PATTERN
        def_node_matcher :invalid?, '#Matcher::.allowed?'
      end
    RUBY

    expect(scan.call_sites).to contain_exactly(have_attributes(message: 'allowed?', receiver_kind: :constant, receiver_name: 'Matcher'))
  end

  it 'protects possible private predicates and their callees when a used matcher pattern is dynamic' do
    source = <<~RUBY
      class Checker < RuboCop::Cop::Base
        def_node_matcher :candidate?, pattern_source
        def on_send(node) = candidate?(node)
        private def possible?(node) = Utility.new.handle(node)
      end
      class Utility
        def handle(node) = node
        private def unrelated = :unused
      end
    RUBY
    root = create_project(files: { 'lib/cop.rb' => source }, config: { frameworks: ['rubocop'] })
    report = Necropsy.analyze(root: root)
    graph = report.graph
    matcher = graph.nodes.fetch('Checker#candidate?')
    expect(graph.matching_blockers('Checker#possible?')).to include(
      have_attributes(kind: :dynamic_dispatch, scope_value: 'Checker', metadata: include('caller_id' => matcher.graph_id))
    )
    expect(graph.matching_blockers('Utility#handle')).to include(have_attributes(kind: :uncertain_caller))
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).to include('Utility#unrelated')
  end

  it 'keeps macro overrides and lexically shadowed extensions as ordinary calls' do
    scan = scan_source(<<~RUBY)
      class Custom < RuboCop::Cop::Base
        def self.def_node_matcher(name, pattern) = [name, pattern]
        def_node_matcher :ignored, '(int _)'
        def_node_search :generated, '(int _)'
      end
      module RuboCop
        module Local
          module NodePattern
            module Macros; end
          end
          module Check
            extend NodePattern::Macros
            def_node_search :ignored, '(int _)'
          end
        end
      end
    RUBY

    expect(scan.nodes.select { |node| %i[def_node_matcher def_node_search].include?(node.defined_via) }.map(&:symbol_id))
      .to eq(['Custom#generated'])
    expect(scan.call_sites.map(&:message)).to include('def_node_matcher', 'def_node_search')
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

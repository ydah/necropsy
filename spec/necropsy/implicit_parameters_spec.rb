# frozen_string_literal: true

RSpec.describe 'implicit parameters in generated methods' do
  def analyze(macro, receiver, body, arguments)
    source = <<~RUBY
      class Callback
        private def to_proc = ->(value) { value }
      end
      class Other
        private def to_proc = ->(value) { value }
      end
      class Consumer
        def self.take(value) = [1].map(&value)
        #{macro}(:run) { #{body} }
      end
      #{receiver}.run(#{arguments})
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      findings = report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
      definition = report.graph.nodes.fetch(macro == 'define_method' ? 'Consumer#run' : 'Consumer.run')
      [findings, report.graph.method_signatures.fetch(definition.graph_id)]
    end
  end

  def skip_without_implicit_it
    parameters = Prism.parse('proc { it }').value.statements.body.first.block.parameters
    skip 'Prism does not recognize the implicit it parameter' unless parameters&.type == :it_parameters_node
  end

  [%w[define_method Consumer.new], %w[define_singleton_method Consumer]].each do |macro, receiver|
    it "binds the first numbered parameter in #{macro}" do
      findings, signature = analyze(macro, receiver, 'Consumer.take(_1)', 'Callback.new')

      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
      expect(signature).to include('complete' => true, 'minimum_positionals' => 1, 'maximum_positionals' => 1)
    end

    it "binds the second numbered parameter in #{macro}" do
      findings, signature = analyze(macro, receiver, 'copy = _2; [1].map(&copy)', 'Other.new, Callback.new')

      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
      expect(signature).to include('complete' => true, 'minimum_positionals' => 2, 'maximum_positionals' => 2)
    end

    it "binds the implicit it parameter in #{macro}" do
      skip_without_implicit_it

      findings, signature = analyze(macro, receiver, 'copy = it; Consumer.take(copy)', 'Callback.new')

      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
      expect(signature).to include('complete' => true, 'minimum_positionals' => 1, 'maximum_positionals' => 1)
    end
  end

  it 'separates an implicit it parameter from a normal local named it' do
    skip_without_implicit_it

    findings, = analyze('define_method', 'Consumer.new', 'copy = it; it = Other.new; Consumer.take(copy)', 'Callback.new')

    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  it 'does not forward an outer implicit parameter from a nested block or lambda' do
    skip_without_implicit_it

    body = <<~RUBY
      it
      [Other.new].each { Consumer.take(it) }
      -> { Consumer.take(it) }.call(Other.new)
      1.times { Consumer.take(it) }
    RUBY
    findings, = analyze('define_method', 'Consumer.new', body, 'Callback.new')

    expect(findings).to include('Callback#to_proc' => :unreachable)
    expect(findings).not_to have_key('Other#to_proc')
  end
end

# frozen_string_literal: true

RSpec.describe 'frozen literal flow' do
  def fact(source, **limits)
    interpreter = Necropsy::FlowInterpreter.new(constant_resolver: ->(name) { name }, **limits)
    interpreter.analyze(Prism.parse(source).value.statements).return_fact
  end

  it 'resolves frozen registries without hiding the freeze calls or marking unrelated methods live' do
    source = <<~RUBY
      class Fast
        def perform; end
      end
      class Slow
        def perform; end
      end
      class ArrayJob
        def execute; end
      end
      class Other
        def execute; end
      end
      class Dispatcher
        HANDLERS = { fast: Fast.new, slow: Slow.new }.freeze
        JOBS = [ArrayJob.new].freeze
        def self.run
          [HANDLERS.fetch(:fast).perform, JOBS[0].execute]
        end
      end
    RUBY

    with_project(files: { 'lib/job.rb' => source }, config: { entry_points: { extra: ['Dispatcher.run'] } }) do |root|
      report = Necropsy.analyze(root: root)
      sites = report.graph.call_sites
      expect(sites.count { |site| site.message == 'freeze' }).to eq(2)
      { 'perform' => 'Fast#perform', 'execute' => 'ArrayJob#execute' }.each do |message, target|
        lookup = report.graph.method_lookup(sites.find { |site| site.message == message })
        expect(lookup).to be_complete
        expect(lookup.targets.map(&:symbol_id)).to eq([target])
      end
      expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }).to eq(
        'Other#execute' => :unreachable, 'Slow#perform' => :unreachable
      )
    end
  end

  it 'preserves literal strings, symbols and word and symbol list elements' do
    expect(fact('"fast".freeze')).to eq(fact('"fast"'))
    expect(fact(':fast.freeze')).to eq(fact(':fast'))
    expect(fact('%w[fast slow].freeze[1]')).to have_attributes(kind: :string_set, values: ['slow'])
    expect(fact('%i[fast slow].freeze[0]')).to have_attributes(kind: :symbol_set, values: ['fast'])
  end

  it 'leaves overrides, unsupported calls, and incomplete literals unknown' do
    [
      'Handler.new.freeze', 'registry.freeze', 'items = []; def items.freeze; :other; end; items.freeze',
      '[1].freeze(2)', '{}.freeze { :other }', '{ fast: Fast.new, **extra }.freeze', '[*items].freeze',
      '%w[one two three four five six seven eight nine].freeze'
    ].each { |source| expect(fact(source)).to have_attributes(kind: :unknown, exact: false) }

    expect(fact('[1].freeze', max_steps: 2)).to have_attributes(kind: :unknown, origin: 'step_budget')
  end
end

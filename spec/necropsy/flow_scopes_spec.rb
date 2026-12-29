# frozen_string_literal: true

RSpec.describe Necropsy::FlowInterpreter do
  def analyze_flow(source)
    parsed = Prism.parse(source)
    expect(parsed.errors).to be_empty
    program = parsed.value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(program)
    [result, program.statements.body.last]
  end

  it 'keeps local facts across declarations that introduce their own locals' do
    result, call = analyze_flow(<<~RUBY)
      service = OriginalService.new
      def configure(service = DefaultService.new)
        service = MethodService.new
      end
      class Configuration
        service = ClassService.new
      end
      module Defaults
        service = ModuleService.new
      end
      class << Configuration
        service = SingletonService.new
      end
      service.run
    RUBY

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :instance_types, values: ['OriginalService'], exact: true)
  end

  it 'keeps the enclosing budget available after a large nested body' do
    filler = "setup\n" * described_class::DEFAULT_MAX_STEPS
    result, call = analyze_flow(<<~RUBY)
      class Configuration
        #{filler}
      end
      service = OriginalService.new
      service.run
    RUBY

    expect(result.issues).to be_empty
    expect(result.fact_for(call.receiver)).to have_attributes(kind: :instance_types, values: ['OriginalService'], exact: true)
  end

  it 'ignores nested scope writes when widening a loop' do
    result, call = analyze_flow(<<~RUBY)
      service = OriginalService.new
      while active?
        def configure
          service = MethodService.new
        end
      end
      service.run
    RUBY

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :instance_types, values: ['OriginalService'], exact: true)
  end

  it 'widens locals when an unsupported loop calls a closure that can write them' do
    result, call = analyze_flow(<<~RUBY)
      service = OriginalService.new
      while active?
        (-> { service = ReplacementService.new }).call
      end
      service.run
    RUBY

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :unknown, exact: false)
  end

  [
    'class Configuration < (service = ReplacementService.new; Base); end',
    'class (service = ReplacementService.new; Outer)::Nested::Configuration; end',
    'module (service = ReplacementService.new; Outer)::Configuration; end',
    'class << (service = ReplacementService.new; Configuration); end',
    'def (service = ReplacementService.new).configure; end'
  ].each do |declaration|
    it "evaluates the outer expression in `#{declaration}`" do
      result, call = analyze_flow(<<~RUBY)
        service = OriginalService.new
        #{declaration}
        service.run
      RUBY

      expect(result.fact_for(call.receiver)).to have_attributes(kind: :instance_types, values: ['ReplacementService'], exact: true)
    end
  end

  it 'widens a captured local assigned by a singleton definition receiver inside a block' do
    result, call = analyze_flow(<<~RUBY)
      service = OriginalService.new
      items.each do
        def (service = ReplacementService.new).configure; end
      end
      service.run
    RUBY

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :unknown, exact: false, origin: 'block_write')
  end

  it 'widens mutable constant aliases across an executing namespace body' do
    source = <<~RUBY
      SELECTOR = 'original'
      selector = SELECTOR
      class Setup
        SELECTOR.replace('replacement')
      end
      Service.public_send(selector)
    RUBY

    with_project(files: { 'lib/configuration.rb' => source }, config: { cache: { enabled: false } }) do |root|
      finite_calls = scan_project(root).call_sites.select { |call| call.metadata['finite_dynamic_dispatch'] }

      expect(finite_calls).to be_empty
    end
  end

  it 'analyzes a singleton class body after its enclosing scope has exhausted its budget' do
    filler = "setup\n" * described_class::DEFAULT_MAX_STEPS
    source = <<~RUBY
      class Service; end
      class Configuration
        #{filler}
        class << self
          service = Service.new
          service.run
        end
      end
    RUBY

    with_project(files: { 'lib/configuration.rb' => source }, config: { cache: { enabled: false } }) do |root|
      site = scan_project(root).call_sites.find { |call| call.message == 'run' }

      expect(site.metadata.fetch('receiver_value_fact')).to include(
        'kind' => 'instance_types', 'values' => ['Service'], 'exact' => true
      )
    end
  end
end

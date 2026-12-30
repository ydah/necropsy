# frozen_string_literal: true

RSpec.describe Necropsy::FlowInterpreter do
  it 'decodes escaped strings and widens invalid text before it reaches a report' do
    source = Prism.parse('name = "per\x66orm"; bytes = "\xFF"').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)

    expect(result.fact_for(source.statements.body.first).values).to eq(['perform'])
    expect(result.return_fact.exact).to be(false)
  end

  it 'tracks a direct constructor through a local receiver' do
    source = Prism.parse('service = Services::Runner.new; service.call').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: ['Services::Runner'],
      exact: true
    )
    expect(result.issues).to eq([])
  end

  it 'joins alternative containers by type while keeping all possible entries' do
    source = Prism.parse('items = flag ? [Red.new] : [Blue.new]; items.first; items[0]').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)

    expect(result.fact_for(source.statements.body[1].receiver).summary).to eq('type' => 'array')
    expect(result.return_fact).to have_attributes(kind: :instance_types, values: %w[Blue Red])
  end

  it 'tracks a reversed array as a separate container with shared members' do
    statements = Prism.parse('member = [Left.new]; source = [member, Right.new].freeze; copy = source.reverse; copy[1]').value.statements
    flow = described_class.new(constant_resolver: ->(name) { name }).analyze(statements)

    expect(flow.fact_for(statements.body[2])).not_to equal(flow.fact_for(statements.body[1]))
    expect(flow.return_fact).to equal(flow.fact_for(statements.body.first))
  end

  it 'keeps identity for Array#itself' do
    statements = Prism.parse('source = [Left.new]; source.itself').value.statements
    flow = described_class.new(constant_resolver: ->(name) { name }).analyze(statements)

    expect(flow.return_fact).to equal(flow.fact_for(statements.body.first))
  end

  [
    'def source.%s = []',
    'source.singleton_class.class_eval { def %s = []; end }',
    'target = flag ? source : []; def target.%s = []',
    'target = flag ? source : nil; def target.%s = []'
  ].product(%w[reverse itself]).each do |setup, name|
    it "widens the result after #{format(setup, name)}" do
      statements = Prism.parse("source = [Left.new]; #{format(setup, name)}; source.#{name}").value.statements
      flow = described_class.new(constant_resolver: ->(constant) { constant }).analyze(statements)

      expect(flow.return_fact).to have_attributes(kind: :unknown, exact: false)
    end
  end

  it 'does not restore a precise type after merging an array with a mixed container' do
    source = Prism.parse('other = flag ? [1] : { id: 1 }; items = second ? [1] : other; items').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)

    expect(result.return_fact.summary).to be_nil
  end

  ['row = [row]; ', 'row = [row, row, row, row]; '].each do |row|
    it "keeps shared choices bounded for #{row} with overridden array readers" do
      source = "row = [Item.new]; #{row * 6} a = flag ? row : nil; a#{'.first' * 7}"
      joins = []
      flow = described_class.new(
        constant_resolver: ->(name) { name }, native_array_iterators: [],
        on_uncertain_join: ->(_result, values) { joins << values }
      ).analyze(Prism.parse(source).value.statements)

      expect(flow.issues).to be_empty
      expect(joins.last.map(&:values)).to include(['Item'])
      expect(joins.map(&:size).max).to be <= 4
    end
  end

  it 'records exact literal array element types and call block presence for protocol summaries' do
    source = <<~RUBY
      class Item
        def <=>(other) = 0
      end
      class Client
        def run
          items = [Item.new, Item.new]
          items.sort
          items.map { |item| item }
          items.map
        end
      end
    RUBY

    with_project(files: { 'app/protocols.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      calls = scan.call_sites.select { |site| %w[sort map].include?(site.message) }
      sort = calls.find { |site| site.message == 'sort' }
      maps = calls.select { |site| site.message == 'map' }.sort_by { |site| site.metadata['block_kind'] }

      expect(sort.metadata.dig('receiver_value_fact', 'summary', 'element_fact')).to include(
        'kind' => 'instance_types', 'values' => ['Item'], 'exact' => true
      )
      expect(maps.map { |site| site.metadata['block_kind'] }).to contain_exactly('literal', 'none')
    end
  end

  it 'widens to unknown when its step budget is exhausted' do
    source = Prism.parse('first = A.new; second = B.new; second.call').value
    result = described_class.new(constant_resolver: ->(name) { name }, max_steps: 2).analyze(source.statements)

    expect(result.return_fact).to have_attributes(kind: :unknown, exact: false, origin: 'step_budget')
    expect(result.issues).to eq(['step_budget'])
  end

  it 'lets a single pass visit a wide scope without enlarging explicit limits' do
    limit = described_class::DEFAULT_MAX_STEPS
    source = Prism.parse("#{'work; ' * limit}Last.new").value
    resolver = ->(name) { name }
    result = described_class.new(constant_resolver: resolver).analyze(source)
    fixed = described_class.new(constant_resolver: resolver, max_steps: limit).analyze(source)

    expect(result.issues).to be_empty
    expect(result.return_fact).to have_attributes(kind: :instance_types, values: ['Last'])
    expect(fixed.issues).to eq(['step_budget'])
  end

  it 'bounds repeated evaluation of an already visited lambda body' do
    limit = described_class::DEFAULT_MAX_STEPS
    source = Prism.parse("x = First.new; f = -> { x = Last.new }; #{'f.call; ' * limit}x").value
    result = described_class.new(constant_resolver: ->(name) { name }, on_uncertain_join: ->(*) {}).analyze(source)

    expect(result.issues).to include('step_budget')
    expect(result.steps).to be <= limit + result.value_facts.size + 1
  end

  it 'charges work spent updating aliases even when each write synthesizes new reads' do
    source = "x = [0]; #{'a = [x, x]; ' * 64}#{'x[0] = 1; ' * 64}Last.new"
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(Prism.parse(source).value)

    expect(result.issues).to include('step_budget')
  end

  it 'bounds repeated copies of wide local scopes' do
    size = described_class::DEFAULT_MAX_STEPS
    declarations = Array.new(size) { |i| "x#{i} = First.new;" }.join
    source = Prism.parse(declarations + ('x0 = Last.new if test;' * (size + 1))).value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source)

    expect(result.issues).to include('step_budget')
  end

  it 'uses a single absent alternative for each local assigned in just one case arm' do
    count = described_class::DEFAULT_MAX_STEPS + 1
    arms = Array.new(count) { |i| "when #{i}; x#{i} = First.new" }
    source = Prism.parse("case n\n#{arms.join("\n")}\nend\nx0; Last.new").value
    missing = 0
    result = described_class.new(
      constant_resolver: ->(name) { name },
      on_uncertain_join: ->(_, inputs) { missing += inputs.count { |input| input.origin == 'branch_unbound' } }
    ).analyze(source)

    expect(result.issues).to be_empty
    expect(result.fact_for(source.statements.body[-2]).exact).to be(false)
    expect(result.return_fact.values).to eq(['Last'])
    expect(missing).to eq(count)
  end

  it 'keeps both method returns through deeply nested blocks' do
    depth = 30
    source = Prism.parse("#{'1.times {' * depth} return Early.new if flag #{'}' * depth}; Normal.new").value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)

    expect(result.issues).to be_empty
    expect(result.return_fact).to have_attributes(kind: :instance_types, values: %w[Early Normal], exact: true)
  end

  it 'keeps a possible method return observed before exhausting a block budget' do
    source = Prism.parse("1.times { return Early.new if flag; #{'work; ' * 40} }; Normal.new").value
    alternatives = {}.compare_by_identity
    result = described_class.new(
      constant_resolver: ->(name) { name }, max_steps: 64,
      on_uncertain_join: ->(fact, inputs) { alternatives[fact] = inputs }
    ).analyze(source.statements)

    expect(result.issues).to eq(['step_budget'])
    expect(result.return_fact).to have_attributes(kind: :unknown, origin: 'step_budget')
    expect(alternatives[result.return_fact]).to contain_exactly(
      have_attributes(kind: :instance_types, values: ['Early']), have_attributes(kind: :unknown)
    )
  end

  it 'joins finite constructor facts across branches' do
    source = Prism.parse(<<~RUBY).value
      if flag
        service = Service.new
      else
        service = OtherService.new
      end
      service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: %w[OtherService Service],
      exact: true
    )
  end

  it 'preserves the implicit else path when a branch may not run' do
    source = Prism.parse(<<~RUBY).value
      service = OriginalService.new
      service = ReplacementService.new if enabled
      service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: %w[OriginalService ReplacementService],
      exact: true
    )
  end

  it 'keeps both the assignment and alternative paths of an unless expression' do
    source = Prism.parse(<<~RUBY).value
      service = Original.new
      service = Updated.new unless enabled
      unless ready
        service
      else
        Fallback.new
      end
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    expect(result.return_fact).to have_attributes(kind: :instance_types, values: %w[Fallback Original Updated], exact: true)
  end

  it 'preserves the unmatched path of a case without an else clause' do
    source = Prism.parse(<<~RUBY).value
      service = OriginalService.new
      case mode
      when :replacement
        service = ReplacementService.new
      end
      service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: %w[OriginalService ReplacementService],
      exact: true
    )
  end

  it 'does not require later conditions in a matching when clause to run' do
    source = Prism.parse(<<~RUBY).value
      service = Original.new
      case mode
      when :first, (service = Updated.new)
        service
      else
        raise
      end
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    expect(result.return_fact).to have_attributes(kind: :instance_types, values: %w[Original Updated], exact: true)
  end

  it 'joins the short-circuited and right-hand execution paths' do
    source = Prism.parse(<<~RUBY).value
      service = OriginalService.new
      enabled && (service = ReplacementService.new)
      service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: %w[OriginalService ReplacementService],
      exact: true
    )
  end

  it 'does not apply lambda body assignments when creating the lambda' do
    source = Prism.parse(<<~RUBY).value
      service = OriginalService.new
      callback = -> { service = ReplacementService.new }
      service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: ['OriginalService'],
      exact: true
    )
  end

  it 'does not evaluate statements after an unconditional return' do
    source = Prism.parse(<<~RUBY).value
      service = OriginalService.new
      return service
      service = ReplacementService.new
      service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to be_nil
    expect(result.return_fact).to have_attributes(
      kind: :instance_types,
      values: ['OriginalService'],
      exact: true
    )
  end

  it 'widens locals assigned by an unsupported loop before later use' do
    source = Prism.parse(<<~RUBY).value
      service = OriginalService.new
      while enabled
        service = ReplacementService.new
      end
      service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :unknown, exact: false)
  end

  it 'widens locals changed by unsupported operator assignments' do
    source = Prism.parse(<<~RUBY).value
      service = OriginalService.new
      service ||= ReplacementService.new
      service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :unknown, exact: false)
  end

  it 'keeps transparent wrappers and safe-navigation receiver facts' do
    source = Prism.parse('service = T.let(Service.new, T.type); service&.call').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: ['Service'],
      exact: true
    )
  end

  it 'returns bounded literal container summaries instead of guessing contents' do
    source = Prism.parse('registry = { fast: Service.new }; registry').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)

    expect(result.return_fact).to have_attributes(kind: :container, exact: true, origin: 'literal_hash')
    expect(result.return_fact.summary).to include('type' => 'hash', 'size' => 1)
  end

  it 'keeps finite interpolated strings exact within the product budget' do
    source = Prism.parse('suffix = "dump"; "do_#{suffix}"').value # rubocop:disable Lint/InterpolationCheck
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)

    expect(result.return_fact).to have_attributes(
      kind: :string_set,
      values: ['do_dump'],
      exact: true
    )
  end

  it 'isolates standalone constant writes and preserves initial facts on each analysis' do
    source = Prism.parse('VALUE = :updated; VALUE').value
    initial_fact = Necropsy::ValueFact.new(kind: :symbol_set, values: ['initial'])
    facts = { VALUE: initial_fact }
    resolver = ->(name) { name }

    interpreter = described_class.new(constant_resolver: resolver, constant_facts: facts)
    written = interpreter.analyze(source.statements)
    reset = interpreter.analyze(source.statements.body.last)
    read_only = described_class.new(
      constant_resolver: resolver, constant_facts: facts, allow_constant_writes: false
    ).analyze(source.statements)

    expect(written.return_fact.values).to eq(['updated'])
    expect(written.constant_facts.fetch('VALUE').values).to eq(['updated'])
    expect(reset.return_fact).to eq(initial_fact)
    expect(read_only.return_fact).to eq(initial_fact)
    expect(read_only.constant_facts).to eq('VALUE' => initial_fact)
    expect(facts).to eq(VALUE: initial_fact)
  end

  it 'resolves finite literal registry lookups to the stored value fact' do
    source = Prism.parse('registry = { fast: Service.new }; registry[:fast].call').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: ['Service'],
      exact: true
    )
  end

  it 'resolves Hash#fetch as a finite registry lookup' do
    source = Prism.parse('registry = { fast: Service.new }; registry.fetch(:fast).call').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: ['Service'],
      exact: true
    )
  end

  it 'distinguishes symbol and string hash keys' do
    source = Prism.parse(<<~RUBY).value
      registry = { fast: SymbolService.new, "fast" => StringService.new }
      symbol_service = registry[:fast]
      string_service = registry["fast"]
      symbol_service.call
      string_service.call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    symbol_call, string_call = source.statements.body.last(2)

    expect(result.fact_for(symbol_call.receiver).values).to eq(['SymbolService'])
    expect(result.fact_for(string_call.receiver).values).to eq(['StringService'])
  end

  it 'joins every finite hash key candidate' do
    source = Prism.parse(<<~RUBY).value
      registry = { fast: FastService.new, safe: SafeService.new }
      key = if enabled then :fast else :safe end
      registry[key].call
    RUBY
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(
      kind: :instance_types,
      values: %w[FastService SafeService],
      exact: true
    )
  end

  it 'does not resolve through a hash with a splat that may overwrite the key' do
    source = Prism.parse('registry = { fast: Service.new, **extras }; registry[:fast].call').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :unknown, exact: false)
  end

  it 'does not mark a hash with a dynamic key as exact' do
    source = Prism.parse('registry = { key => Service.new }; registry[key].call').value
    result = described_class.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :unknown, exact: false)
  end
end

RSpec.describe 'FLOW01 receiver integration' do
  it 'passes only exact finite instance facts into semantic method lookup' do
    source = <<~RUBY
      class Service
        def call = :service
      end
      class Unrelated
        def call = :unrelated
      end
      class Client
        def run
          service = Service.new
          service.call
        end
      end
    RUBY

    with_project(files: { 'app/flow.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      caller = scan.nodes.find { |node| node.symbol_id == 'Client#run' }
      site = scan.call_sites.find { |candidate| candidate.caller_id == caller.graph_id && candidate.message == 'call' }
      lookup = graph.method_lookup(site)

      expect(site.receiver_kind).to eq(:unknown)
      expect(site.metadata.fetch('receiver_value_fact')).to include(
        'kind' => 'instance_types', 'values' => ['Service'], 'exact' => true
      )
      expect(lookup).to be_complete
      expect(lookup.targets.map(&:symbol_id)).to eq(['Service#call'])
    end
  end

  it 'resolves finite symbol dispatch through a local value fact' do
    source = <<~RUBY
      class Service
        def call = :service
      end
      class Client
        def run
          service = Service.new
          name = :call
          service.send(name)
        end
      end
    RUBY

    with_project(files: { 'app/flow_send.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      caller = scan.nodes.find { |node| node.symbol_id == 'Client#run' }
      site = scan.call_sites.find { |candidate| candidate.caller_id == caller.graph_id && candidate.message == 'call' }

      expect(site).not_to be_nil
      expect(site.dynamic).to be(false)
      expect(site.metadata.fetch('finite_dynamic_dispatch')).to be(true)
      expect(graph.method_lookup(site).targets.map(&:symbol_id)).to eq(['Service#call'])
    end
  end

  it 'does not use a later literal argument as a dynamic send message' do
    source = <<~RUBY
      class Service
        def fallback = :live
      end
      class Client
        def run(service, name)
          service.send(name, :fallback)
        end
      end
    RUBY

    with_project(files: { 'app/adversarial_send.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      caller = scan.nodes.find { |node| node.symbol_id == 'Client#run' }
      sites = scan.call_sites.select { |candidate| candidate.caller_id == caller.graph_id }

      expect(sites).to be_empty
      expect(scan.uncertainties.fetch(caller.graph_id)).to include(match(/Dynamic dispatch/))
    end
  end

  it 'does not invent dynamic send messages from splats, keywords, or forwarding' do
    source = <<~RUBY
      class Client
        def splatted(service, parts)
          service.send(*parts)
        end

        def keyword(service, name)
          service.send(name, fallback: :wrong)
        end

        def forwarded(service, ...)
          service.send(...)
        end
      end
    RUBY

    with_project(files: { 'app/adversarial_sends.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      callers = scan.nodes.select { |node| node.owner == 'Client' }

      callers.each do |caller|
        expect(scan.call_sites.select { |site| site.caller_id == caller.graph_id }).to be_empty
        expect(scan.uncertainties.fetch(caller.graph_id)).to include(match(/Dynamic dispatch/))
      end
      expect(scan.call_sites.map(&:message)).not_to include('wrong', 'fallback')
    end
  end

  it 'stops exact flow after break, next, and raise transfers' do
    %w[break next raise].each do |transfer|
      source = Prism.parse(<<~RUBY).value
        service = OriginalService.new
        #{transfer}
        service = ReplacementService.new
        service.call
      RUBY
      result = Necropsy::FlowInterpreter.new(constant_resolver: ->(name) { name }).analyze(source.statements)
      call = source.statements.body.last

      expect(result.fact_for(call.receiver)).to be_nil
    end
  end

  it 'widens assignments across rescue control flow' do
    source = Prism.parse(<<~RUBY).value
      service = OriginalService.new
      begin
        risky_call
      rescue StandardError
        service = ReplacementService.new
      end
      service.call
    RUBY
    result = Necropsy::FlowInterpreter.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    call = source.statements.body.last

    expect(result.fact_for(call.receiver)).to have_attributes(kind: :unknown, exact: false)
  end

  it 'does not use unrelated same-name methods for callable registry invocation' do
    source = <<~RUBY
      class Service
        def call = :service
      end
      class Unrelated
        def call = :unrelated
      end
      class Client
        def run
          handlers = { fast: -> { Service.new } }
          handlers[:fast].call.call
        end
      end
    RUBY

    with_project(files: { 'app/callable.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      callable_site = scan.call_sites.find do |site|
        site.message == 'call' && site.metadata.dig('receiver_value_fact', 'kind') == 'callable_set'
      end
      returned_site = scan.call_sites.find do |site|
        site.message == 'call' && site.metadata.dig('receiver_value_fact', 'kind') == 'instance_types'
      end

      expect(graph.method_lookup(callable_site)).to be_unknown
      expect(graph.method_lookup(returned_site).targets.map(&:symbol_id)).to eq(['Service#call'])
    end
  end

  it 'resolves finite constant registries and reflective method callables' do
    source = <<~RUBY
      class RegistryClient
        HANDLERS = { run: method(:run) }

        def run = :ok

        def dispatch
          HANDLERS.fetch(:run).call
        end
      end
    RUBY

    with_project(files: { 'app/constant_registry.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      caller = scan.nodes.find { |node| node.symbol_id == 'RegistryClient#dispatch' }
      callable_site = scan.call_sites.find do |site|
        site.caller_id == caller.graph_id && site.message == 'call' &&
          site.metadata.dig('receiver_value_fact', 'kind') == 'callable_set'
      end

      expect(callable_site.metadata.dig('receiver_value_fact', 'summary', 'reflection_kind')).to eq('method')
      expect(graph.method_lookup(callable_site).targets.map(&:symbol_id)).to eq(['RegistryClient#run'])
      expect(graph.method_lookup(callable_site)).to be_complete
    end
  end

  it 'does not collect a registry defined only in an unreachable branch' do
    source = <<~RUBY
      class Service
        def call; end
      end

      if false
        REGISTRY = { run: Service.new }
      end

      class Sample
        def dispatch
          REGISTRY.fetch(:run).call
        end
      end
    RUBY

    with_project(files: { 'app/conditional_registry.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      caller = scan.nodes.find { |node| node.symbol_id == 'Sample#dispatch' }
      callable_site = scan.call_sites.find { |site| site.caller_id == caller.graph_id && site.message == 'call' }

      expect(callable_site.metadata.dig('receiver_value_fact', 'kind')).not_to eq('instance_types')
      expect(graph.method_lookup(callable_site)).to be_unknown
    end
  end

  it 'does not leak a namespaced registry into a sibling namespace' do
    source = <<~RUBY
      class Service
        def call; end
      end

      class A
        REGISTRY = { run: Service.new }
      end

      class B
        def dispatch
          REGISTRY.fetch(:run).call
        end
      end
    RUBY

    with_project(files: { 'app/namespaced_registry.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      caller = scan.nodes.find { |node| node.symbol_id == 'B#dispatch' }
      callable_site = scan.call_sites.find { |site| site.caller_id == caller.graph_id && site.message == 'call' }

      expect(callable_site.metadata.dig('receiver_value_fact', 'kind')).not_to eq('instance_types')
      expect(graph.method_lookup(callable_site)).to be_unknown
    end
  end

  it 'selects the nearest lexical alias and respects an absolute alias' do
    source = <<~RUBY
      class RootHandler; end
      class OuterHandler; end
      class InnerHandler; end
      TARGET = RootHandler

      module Outer
        TARGET = OuterHandler

        class Inner
          TARGET = InnerHandler

          def dispatch
            TARGET.instance_method(:run)
            ::TARGET.instance_method(:run)
            Outer::TARGET.instance_method(:run)
          end
        end

        class Sibling
          def dispatch
            TARGET.instance_method(:run)
          end
        end
      end

      class Outer::Qualified
        def dispatch
          TARGET.instance_method(:run)
        end
      end
    RUBY

    with_project(files: { 'app/aliases.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      resolve = lambda do |owner|
        caller = scan.nodes.find { |node| node.symbol_id == "#{owner}#dispatch" }
        scan.call_sites.select { |site| site.caller_id == caller.graph_id && site.message == 'run' }.map(&:receiver_name)
      end

      expect(resolve.call('Outer::Inner')).to eq(%w[InnerHandler RootHandler OuterHandler])
      expect(resolve.call('Outer::Sibling')).to eq(['OuterHandler'])
      expect(resolve.call('Outer::Qualified')).to eq(['RootHandler'])
    end
  end

  it 'lets an inner class mask an outer constant alias' do
    source = <<~RUBY
      class Handler; end
      module Outer
        TARGET = Handler

        class Inner
          class TARGET; end

          def dispatch
            TARGET.instance_method(:run)
          end
        end
      end
    RUBY

    with_project(files: { 'app/class_mask.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      site = scan.call_sites.find { |call| call.message == 'run' }

      expect(site.receiver_name).to eq('Outer::Inner::TARGET')
    end
  end

  it 'keeps named Data and Struct classes available through constant aliases' do
    source = <<~RUBY
      module Records
        Event = Data.define(:id)
        User = Struct.new(:name)
        ENTRY = Event
        CLIENT = User
        class Reader
          def read
            ENTRY.instance_method(:id)
            CLIENT.instance_method(:name)
          end
        end
      end
    RUBY

    with_project(files: { 'lib/records.rb' => source }) do |root|
      scan = scan_project(root)
      sites = scan.call_sites.select(&:unbound_reference?)
      expect(sites.map(&:receiver_name)).to eq(%w[Records::Event Records::User])
    end
  end

  it 'does not fall through to an outer registry when an inner value is ambiguous or unknown' do
    source = <<~RUBY
      class Handler; end
      REGISTRY = { fast: Handler.new }
      class Ambiguous
        REGISTRY = { fast: Handler.new }
        REGISTRY = {}

        def dispatch
          REGISTRY.fetch(:fast).call
        end
      end

      class Runtime
        REGISTRY = build_registry

        def dispatch
          REGISTRY.fetch(:fast).call
        end
      end
    RUBY

    with_project(files: { 'app/runtime_registry.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      sites = scan.call_sites.select { |site| site.message == 'call' }

      expect(sites.size).to eq(2)
      expect(sites.map { |site| site.metadata['receiver_value_fact'] }).to eq([nil, nil])
    end
  end

  it 'resolves finite array registries and one-level dig lookups' do
    source = Prism.parse(<<~RUBY).value
      handlers = [FastHandler.new, SafeHandler.new]
      handlers[1].call
      registry = { fast: FastHandler.new }
      registry.dig(:fast).call
    RUBY
    result = Necropsy::FlowInterpreter.new(constant_resolver: ->(name) { name }).analyze(source.statements)
    array_call, hash_call = source.statements.body.values_at(1, 3)

    expect(result.fact_for(array_call.receiver)).to have_attributes(kind: :instance_types, values: ['SafeHandler'])
    expect(result.fact_for(hash_call.receiver)).to have_attributes(kind: :instance_types, values: ['FastHandler'])
  end

  it 'does not trust constructor flow when singleton new is overridden' do
    source = <<~RUBY
      class Constructed
        def self.new = Returned.allocate
        def initialize = :not_called
        def call = :wrong_target
      end
      class Returned
        def call = :actual_target
      end
      class Client
        def run
          service = Constructed.new
          service.call
        end
      end
    RUBY

    with_project(files: { 'app/overridden_new.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      caller = scan.nodes.find { |node| node.symbol_id == 'Client#run' }
      call = scan.call_sites.find { |site| site.caller_id == caller.graph_id && site.message == 'call' }
      initialize = scan.call_sites.find do |site|
        site.caller_id == caller.graph_id && site.metadata['implicit_from'] == 'new'
      end

      expect(call.metadata.dig('receiver_value_fact', 'values')).to eq(['Constructed'])
      expect(graph.method_lookup(call)).not_to be_complete
      expect(graph.method_lookup(call).targets.map(&:symbol_id)).to contain_exactly(
        'Constructed#call', 'Returned#call'
      )
      expect(graph.method_lookup(initialize)).to have_attributes(
        status: :unknown,
        targets: [],
        reason: 'constructor_dispatch_unproven'
      )
    end
  end

  it 'does not trust constructor flow when an ancestor overrides new' do
    source = <<~RUBY
      class ParentFactory
        def self.new = Returned.allocate
      end
      class Constructed < ParentFactory
        def call = :wrong_target
      end
      class Returned
        def call = :actual_target
      end
      class Client
        def run
          service = Constructed.new
          service.call
        end
      end
    RUBY

    with_project(files: { 'app/inherited_new.rb' => source }, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      graph = graph_for_scan(scan)
      caller = scan.nodes.find { |node| node.symbol_id == 'Client#run' }
      call = scan.call_sites.find { |site| site.caller_id == caller.graph_id && site.message == 'call' }

      expect(graph.method_lookup(call)).not_to be_complete
      expect(graph.method_lookup(call).targets.map(&:symbol_id)).to contain_exactly(
        'Constructed#call', 'Returned#call'
      )
    end
  end
end

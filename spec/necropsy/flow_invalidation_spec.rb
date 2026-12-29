# frozen_string_literal: true

RSpec.describe 'Invalidation of reflective flow facts' do
  def flow(source, **options)
    body = Prism.parse(source).value.statements
    Necropsy::FlowInterpreter.new(constant_resolver: ->(name) { name }, **options).analyze(body)
  end

  [
    ['name = :Worker; [1].each { name = :Runner }; name', 'a captured assignment'],
    ['name = :Worker; [1].each { [2].each { name = :Runner } }; name', 'a nested captured assignment'],
    ['name = :Worker; [1].each { name, other = :Runner, 0 }; name', 'a captured multi-assignment'],
    ['name = :Worker; name, other = :Runner, 0; name', 'a multi-assignment'],
    ["name = 'Worker'; name.replace('Runner'); name", 'a string replacement'],
    ["name = 'Worker'; copy = name; copy.replace('Runner'); name", 'an alias replacement'],
    ["name = 'Worker'; [1].each { copy = name; copy.replace('Runner') }; name", 'an alias in a block'],
    ["name = 'Worker'; copy = name; copy.send(:replace, 'Runner'); name", 'a literal mutating send'],
    ['names = [:Worker]; copy = names; copy[0] = :Runner; names[0]', 'an array mutation'],
    ['names = {job: :Worker}; copy = names; copy.store(:job, :Runner); names[:job]', 'a hash mutation'],
    ["name = 'Worker'; copy = flag ? name : 'Other'; copy.replace('Runner'); name", 'a mutation through a branch alias'],
    ["name = 'Worker'; copy = flag ? name : 'Other'; name.replace('Runner'); copy", 'a mutation feeding a branch alias'],
    ["names = ['Worker']; name = names[0]; name.replace('Runner'); names[0]", 'a mutation through an array element alias'],
    ["name = 'Worker'; names = {job: name}.freeze; name.replace('Runner'); names[:job]", 'a mutation inside a frozen hash'],
    ["name = 'Worker'; names = [name]; names.each { |copy| copy.replace('Runner') }; name", 'a mutation through a yielded alias']
  ].each do |source, description|
    it "widens a fact affected by #{description}" do
      expect(flow(source).return_fact).to have_attributes(kind: :unknown, exact: false)
    end
  end

  it 'keeps symbol facts through blocks without captured writes' do
    result = flow('name = :Worker; [1].each { |name| name = :Runner }; [1].each { name.to_s }; name')
    expect(result.return_fact).to have_attributes(kind: :symbol_set, values: ['Worker'], exact: true)
  end

  it 'keeps literal string facts through nonmutating calls' do
    result = flow("name = 'Worker'; copy = name; !copy; copy.upcase; copy.send(:size); name")
    expect(result.return_fact).to have_attributes(kind: :string_set, values: ['Worker'], exact: true)
  end

  it 'keeps unrelated string facts through a mutation' do
    result = flow("name = 'Worker'; other = 'Other'; other.replace('Runner'); name")
    expect(result.return_fact).to have_attributes(kind: :string_set, values: ['Worker'], exact: true)
  end

  it 'does not prove dispatch to an obsolete name after a captured write' do
    source = <<~RUBY
      module Namespace
        class Worker
          def run = :worker
        end
        class Runner
          def run = :runner
        end
      end
      class Caller
        def self.run
          name = :Worker
          [1].each { name = :Runner }
          Namespace.const_get(name).new.run
        end
      end
    RUBY
    scope = Module.new
    scope.module_eval(source)
    expect(scope::Caller.run).to eq(:runner)

    config = { entry_points: { extra: ['Caller.run'] }, cache: { enabled: false } }
    with_project(files: { 'lib/job.rb' => source }, config: config) do |root|
      report = Necropsy.analyze(root: root)
      site = report.graph.call_sites.find { |call| call.message == 'run' }
      lookup = report.graph.method_lookup(site)
      expect(lookup).not_to be_complete
      expect(lookup.targets.map(&:symbol_id)).to include('Namespace::Runner#run')
      expect(report.findings.map { |finding| [finding.node.symbol_id, finding.classification] })
        .not_to include(['Namespace::Runner#run', :unreachable])
    end
  end
end

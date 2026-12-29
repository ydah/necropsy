# frozen_string_literal: true

RSpec.describe 'method name guards on enumerated symbols' do
  def analyze(expression, collection: 'public_instance_methods', override: nil)
    body = Array(expression).map { |condition| "#{collection}.select { |name| #{condition} }" }.join('; ')
    source = <<~RUBY
      class Base
        #{override}
        def self.callbacks(other = :spare)
          #{body}
        end

        def on_send = :base
        def spare = :dead
      end

      class Job < Base
        def after_send = :derived
        def before_send = :other
        private def hidden = :dead
        private def on_hidden = :dead
      end

      class Other
        def on_send = :unrelated
      end
    RUBY
    with_project(files: { 'lib/job.rb' => source }, config: { entry_points: { extra: ['Base.callbacks'] } }) do |root|
      Necropsy.analyze(root: root)
    end
  end

  def guarded(report)
    report.graph.method_nodes.filter_map do |node|
      node.symbol_id if report.graph.matching_blockers(node).any? { |blocker| blocker.kind == :dynamic_unbound_method }
    end
  end

  it 'restricts a lookup on the right of && to the literal prefixes on the same symbol' do
    report = analyze("name.start_with?('on_', 'after_') && instance_method(name).owner != Base")

    expect(guarded(report)).to contain_exactly('Base#on_send', 'Job#after_send', 'Job#on_hidden')
    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
      .to include('Base#spare', 'Job#before_send', 'Job#hidden', 'Other#on_send')
    expect(report.reachability.runtime_paths).not_to have_key(report.graph.nodes.fetch('Job#after_send').graph_id)
    expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
  end

  it 'keeps public lookup visibility and inherited table constraints' do
    report = analyze("name.start_with?('on_') && public_instance_method(name)")
    expect(guarded(report)).to contain_exactly('Base#on_send')
  end

  it 'keeps unrelated names possible when Symbol redefines the prefix test' do
    report = analyze("name.start_with?('on_') && instance_method(name)",
                     override: 'class ::Symbol; def start_with?(*) = true; end')
    expect(guarded(report)).to include('Base#spare', 'Job#before_send')
  end

  it 'keeps unrelated names possible when Symbol prepends a different prefix test' do
    override = <<~RUBY
      module ::Prefix
        def start_with?(*) = true
      end
      class ::Symbol
        prepend ::Prefix
      end
    RUBY
    report = analyze("name.start_with?('on_') && instance_method(name)", override: override)
    expect(guarded(report)).to include('Base#spare', 'Job#before_send')
  end

  it 'preserves independent prefix constraints on the same line' do
    report = analyze(%w[on_ after_].map { |prefix| "name.start_with?('#{prefix}') && instance_method(name)" })
    expect(guarded(report)).to include('Base#on_send', 'Job#after_send')
    expect(guarded(report)).not_to include('Job#before_send')
  end

  [
    "name.start_with?('on_') || instance_method(name)",
    "name.start_with?('on_') && instance_method(other)",
    "name.start_with?('on_') && (name = :spare if enabled?; instance_method(name))",
    "name.start_with?('on_') && send(:instance_method, name) && instance_method(other)",
    'name.start_with?(prefix) && instance_method(name)',
    "name.start_with?('on_') && instance_method(name); instance_method(name)",
    "name.start_with?('on_') && [other].each { |name| instance_method(name) }"
  ].each do |expression|
    it "leaves unrelated lookups conservative in #{expression}" do
      expect(guarded(analyze(expression))).to include('Base#spare', 'Job#hidden')
    end
  end

  it 'keeps a broad lookup if a custom enumerator can yield a different type' do
    override = <<~RUBY
      def self.public_instance_methods
        name = +'spare'
        def name.start_with?(*)
          true
        end
        [name]
      end
    RUBY
    report = analyze("name.start_with?('on_') && instance_method(name)", override: override)
    expect(guarded(report)).to include('Base#spare')
  end

  it 'does not infer symbol semantics on an arbitrary collection' do
    report = analyze("name.start_with?('on_') && instance_method(name)", collection: 'arguments')
    expect(guarded(report)).to include('Base#spare', 'Job#hidden')
  end
end

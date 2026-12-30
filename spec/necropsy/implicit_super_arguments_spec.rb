# frozen_string_literal: true

RSpec.describe 'arguments that trigger implicit Ruby conversions through bare super' do
  def analyze(body)
    definitions = <<~RUBY
      class Callback
        private def to_proc = ->(_value) { :callback }
      end
      class Other
        private def to_proc = ->(_value) { :other }
      end
    RUBY
    with_project(files: { 'bin/run.rb' => definitions + body }) do |root|
      expect(scan_project(root).file_statuses).to eq('bin/run.rb' => :complete)
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
    end
  end

  [
    ['value = Other.new', 'value = Callback.new', 'super', 'run'],
    ['value', 'value = Callback.new', 'super', 'run'],
    ['value = Callback.new, last', 'value = Callback.new, last', 'super', 'run(Other.new)'],
    ['value:', 'value: Callback.new', 'super', 'run'],
    ['value: Other.new', 'value: Callback.new', 'super', 'run'],
    ['value: Other.new', 'value: Other.new', 'super', 'run(value: Callback.new)'],
    ['value', 'value', 'value = Callback.new; super', 'run(Other.new)'],
    ['value:', 'value:', 'value = Callback.new; super', 'run(value: Other.new)'],
    ['value, last', 'value = Callback.new, *inputs, last', 'super', 'run(Other.new)'],
    ['*inputs, value', 'first = Other.new, *inputs, value', 'super', 'run(Callback.new)'],
    ['first, value, last', 'first = Other.new, *inputs, last', 'super', 'run(nil, Callback.new, Other.new)'],
    ['value', '*inputs', 'inputs = [Callback.new]; super', 'run(Other.new)'],
    ['value:', '**options', 'options = {value: Callback.new}; super', 'run(value: Other.new)'],
    ['first, value', 'first, ...', 'super', 'run(Other.new, Callback.new)'],
    ['value:', '...', 'super', 'run(value: Callback.new)'],
    ['value: Callback.new, **options', 'other:, **options', 'super', 'run(other: Other.new)']
  ].each do |parent_parameters, child_parameters, forward, invocation|
    it "binds (#{parent_parameters}) from (#{child_parameters}) with #{forward} and #{invocation}" do
      findings = analyze(<<~RUBY)
        class Parent
          def run(#{parent_parameters}) = [1].map(&value)
        end
        class Child < Parent
          def run(#{child_parameters})
            #{forward}
          end
        end
        Child.new.#{invocation}
      RUBY
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  it 'keeps explicit nil through bare super instead of activating either default' do
    findings = analyze(<<~RUBY)
      class Parent
        def run(value = Other.new, other: Other.new)
          [1].map(&value) if value
          [1].map(&other) if other
        end
      end
      class Child < Parent
        def run(value = Callback.new, other: Callback.new) = super
      end
      Child.new.run(nil, other: nil)
    RUBY
    expect(findings).to include('Callback#to_proc' => :unreachable, 'Other#to_proc' => :unreachable)
  end

  it 'keeps empty super distinct from bare super and explicit operands' do
    findings = analyze(<<~RUBY)
      class Parent
        def run(value = Callback.new) = [1].map(&value)
      end
      class Child < Parent
        def run(value = Other.new) = super()
      end
      class Sibling < Parent
        def run(value = Other.new) = super(Callback.new)
      end
      Child.new.run
      Sibling.new.run
    RUBY
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  it 'uses child defaults across an alias and a recursive wrapper' do
    findings = analyze(<<~RUBY)
      class Parent
        def run(value = Other.new) = [1].map(&value)
      end
      class Child < Parent
        def run(value = Callback.new) = super
        alias start run
        def recurse(again)
          return recurse(false) if again

          start
        end
      end
      Child.new.recurse(true)
    RUBY
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  it 'does not convert an operand when bare super forwards too many positionals' do
    findings = analyze(<<~RUBY)
      class Parent
        def run(value) = [1].map(&value)
      end
      class Child < Parent
        def run(value, ignored = nil) = super
      end
      Child.new.run(Callback.new) rescue nil
    RUBY
    expect(findings).to include('Callback#to_proc' => :unreachable, 'Other#to_proc' => :unreachable)
  end

  [
    ['value', '*args', 'args = flag ? [Callback.new] : [Other.new]'],
    ['value:', '**args', 'args = flag ? {value: Callback.new} : {value: Other.new}'],
    ['*values, value', '*args', 'args = flag ? [nil, Callback.new] : [Other.new]']
  ].each do |parent, child, assign|
    it "follows both reassignments at bare super with #{assign}" do
      findings = analyze(<<~RUBY)
        class Parent
          def run(#{parent}) = [1].map(&value)
        end
        class Child < Parent
          def flag = true
          def run(#{child})
            #{assign}
            super
          end
        end
        Child.new.run
      RUBY
      %w[Callback Other].each { |name| expect(findings["#{name}#to_proc"]).not_to eq(:unreachable) }
    end
  end

  [
    ['define_method', 'Child.new.run'],
    ['define_singleton_method', 'Child.run']
  ].each do |macro, call|
    it "handles an implicit block rest in #{macro}" do
      findings = analyze(<<~RUBY)
        class Child
          #{macro}(:run) do |cb,|
            super unless cb
            [1].map(&cb)
          end
        end
        #{call}(Callback.new)
      RUBY
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  ['_, _', '_a, _a', '_, *args, _', '_, _ = Other.new'].each do |parameters|
    it "forwards duplicate placeholder arguments by position for #{parameters}" do
      findings = analyze(<<~RUBY)
        class Parent
          def run(head, value) = [1].map(&value)
        end
        class Child < Parent
          def run(#{parameters}) = super
        end
        Child.new.run(Other.new, Callback.new)
      RUBY
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  ['Child.new.run(Other.new)', 'Child.new.run(Callback.new, Other.new)'].each do |invocation|
    it "assigns a repeated optional name to its first local for #{invocation}" do
      findings = analyze(<<~RUBY)
        class Parent
          def run(value, ignored) = [1].map(&value)
        end
        class Child < Parent
          def run(_, _ = Callback.new) = super
        end
        #{invocation}
      RUBY
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  [
    ['cb', 'cb, *args', 'args = args.dup'],
    ['cb', '*args, cb', 'args = args.itself'],
    ['*args, cb', '*args, cb', 'args = args.dup'],
    ['cb', '*args', 'args = args.dup'],
    ['cb', '*args', 'args = [*args]'],
    ['cb', '*args', 'args = [args.first]'],
    ['cb', 'cb, *args', 'args = []; cb = cb.itself'],
    ['cb', 'cb', 'cb = cb.dup'],
    ['cb', 'cb', 'cb ||= Other.new'],
    ['cb', 'cb', 'cb = Other.new unless ARGV.empty?'],
    ['cb:', '**opts', 'opts = opts.dup', 'cb: Callback.new'],
    ['cb:', '**opts', 'opts = {**opts}', 'cb: Callback.new'],
    ['cb:', '**opts', 'opts = {cb: opts[:cb]}', 'cb: Callback.new'],
    ['cb:', 'cb:', 'cb = cb.itself', 'cb: Callback.new'],
    ['value, cb', 'value, *args', 'args = [value]', 'Callback.new, Other.new'],
    ['cb:, **extra', 'x:, **opts', 'opts = {cb: x}', 'x: Callback.new']
  ].each do |parent, child, assignment, arguments|
    it "keeps the input after #{assignment} before forwarding #{child} to #{parent}" do
      findings = analyze(<<~RUBY)
        class Parent
          def run(#{parent}) = [1].map(&cb)
        end
        class Child < Parent
          def run(#{child})
            #{assignment}
            super
          end
        end
        Child.new.run(#{arguments || 'Callback.new'})
      RUBY
      expect(findings['Callback#to_proc']).not_to eq(:unreachable)
    end
  end

  it 'uses a resolved reassignment without reviving the original input' do
    findings = analyze(<<~RUBY)
      class Parent
        def run(cb) = [1].map(&cb)
      end
      class Child < Parent
        def build = Callback.new
        def run(cb)
          cb = build
          super
        end
      end
      Child.new.run(Other.new)
    RUBY
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  [
    ['cb = Callback.new', '[1].each { |cb| return super }'],
    ['cb = Callback.new', '[Other.new].each { |cb| return super }'],
    ['cb = Callback.new', '[Other.new].each { [Other.new].each { |cb| return super } }'],
    ['cb = Other.new', '[1].each { cb = Callback.new; return super }']
  ].each do |before, body|
    it "uses method arguments at bare super in #{body}" do
      findings = analyze(<<~RUBY)
        class Parent
          def run(cb) = [1].map(&cb)
        end
        class Child < Parent
          def run(cb)
            #{before}
            #{body}
          end
        end
        Child.new.run(Other.new)
      RUBY
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  it 'does not let a string key hide an omitted symbol keyword' do
    findings = analyze(<<~RUBY)
      class Parent
        def run(cb: Callback.new, **more) = [1].map(&cb)
      end
      class Child < Parent
        def run(**opts)
          opts = {"cb" => Other.new}
          super
        end
      end
      Child.new.run
    RUBY
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end
end

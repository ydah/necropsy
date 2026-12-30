# frozen_string_literal: true

RSpec.describe 'conversions after mutating rest arguments' do
  def analyze(parameters, edit, forwarding, call, sink, methods: nil)
    source = <<~RUBY
      class Callback
        def to_proc = ->(v) { v }
      end
      class Other
        def to_proc = ->(v) { v }
      end
      class Parent
        def run(#{sink}) = [1].map(&cb)
      end
      class Consumer < Parent
        def build = Callback.new
        #{methods}
        def run(#{parameters})
          #{edit}
          #{forwarding}
        end
      end
      Consumer.new.run(#{call})
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
    end
  end

  [
    ['*args', 'args[0] = Callback.new', 'Other.new', 'cb'],
    ['*args', 'args[0] = Callback.new', '', 'cb'],
    ['*args', 'args[-1] = Callback.new', 'Other.new, Other.new', 'first, cb'],
    ['*args', 'args << Callback.new', '', 'cb'],
    ['*args', 'args.push(Callback.new)', 'Other.new', 'first, cb'],
    ['*args', 'args.unshift(Callback.new)', 'Other.new', 'cb, last'],
    ['*args', 'args.replace([Callback.new])', 'Other.new, Other.new', 'cb'],
    ['*args', 'args.concat([Other.new, Callback.new])', '', 'first, cb'],
    ['*args', 'copy = args; copy[0] = Callback.new', 'Other.new', 'cb'],
    ['first, *args', 'args << first', 'Callback.new', 'first, cb'],
    ['*args', 'args.unshift(Other.new)', 'Callback.new', 'first, cb'],
    ['*args', 'args[1] = Other.new', 'Callback.new', 'cb, second'],
    ['*args', 'args[0] = Other.new; args[0] = Callback.new', 'Other.new', 'cb'],
    ['*args', 'args << Other.new; args.unshift(Callback.new)', '', 'cb, last']
  ].each do |parameters, edit, call, sink|
    ['super', parameters.start_with?('first') ? 'super(first, *args)' : 'super(*args)'].each do |forwarding|
      it "tracks #{edit} in (#{parameters}) before #{forwarding} to (#{sink}) from (#{call})" do
        findings = analyze(parameters, edit, forwarding, call, sink)
        expect(findings).not_to have_key('Callback#to_proc')
        expect(findings).to include('Other#to_proc' => :unreachable)
      end
    end
  end

  ['opts[:cb] = Callback.new', 'opts.store(:cb, Callback.new)', 'opts.update(cb: Callback.new)',
   'opts.merge!(cb: Callback.new)', 'opts.replace({cb: Callback.new})', 'copy = opts; copy[:cb] = Callback.new'].each do |edit|
    ['super', 'super(**opts)'].each do |forwarding|
      it "tracks #{edit} before #{forwarding}" do
        findings = analyze('**opts', edit, forwarding, 'cb: Other.new', 'cb:')
        expect(findings).not_to have_key('Callback#to_proc')
        expect(findings).to include('Other#to_proc' => :unreachable)
      end
    end
  end

  it 'retains the default after clearing keyword rest' do
    findings = analyze('**opts', 'opts.clear', 'super', 'cb: Other.new', 'cb: Callback.new')
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  it 'keeps an explicit nil distinct from an omitted element' do
    findings = analyze('*args', 'args[0] = nil', 'super(*args)', 'Other.new', 'cb = Callback.new')
    expect(findings).to include('Callback#to_proc' => :unreachable, 'Other#to_proc' => :unreachable)
  end

  [
    ['*args', 'args[0] = Callback.new if flag', 'Other.new', 'cb'],
    ['*args', 'args[0] = Other.new unless flag', 'Callback.new', 'cb'],
    ['*args', 'args << Callback.new if flag', '', 'cb'],
    ['*args', 'args = [Callback.new] if flag', 'Other.new', 'cb'],
    ['*args', 'args = flag ? [Callback.new] : [Other.new]', 'Other.new', 'cb'],
    ['**opts', 'opts[:cb] = Callback.new if flag', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts[:cb] = Other.new unless flag', 'cb: Callback.new', 'cb:'],
    ['**opts', 'opts = flag ? {cb: Callback.new} : {cb: Other.new}', 'cb: Other.new', 'cb:']
  ].each do |parameters, edit, call, sink|
    ['super', "super(#{parameters})"].each do |forwarding|
      it "preserves the input at #{forwarding} when #{edit}" do
        findings = analyze(parameters, "flag = ARGV.empty?; #{edit}", forwarding, call, sink)
        expect(findings['Callback#to_proc']).not_to eq(:unreachable)
      end
    end
  end

  it 'does not change earlier calls when updating a rest argument' do
    findings = analyze('*args', 'super; args[0] = Other.new', 'super', 'Callback.new', 'cb')
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).not_to have_key('Other#to_proc')
  end

  [
    ['*args', 'args[0] = build', 'Other.new', 'cb'],
    ['*args', 'cb = build; args[0] = cb', 'Other.new', 'cb'],
    ['*args', 'args << build', '', 'cb'],
    ['*args', 'args.unshift(build)', 'Other.new', 'cb, last'],
    ['**opts', 'opts.delete(:cb)', 'cb: Other.new', 'cb: Callback.new'],
    ['*args', 'args = args.dup; args[0] = Callback.new', 'Other.new', 'cb'],
    ['*args', 'args = [*args]; args[0] = Callback.new', 'Other.new', 'cb'],
    ['*args', 'args = [Callback.new, *args]', 'Other.new', 'cb, last'],
    ['*args', 'args = [args[0]]', 'Callback.new', 'cb'],
    ['**opts', 'opts = opts.dup; opts[:cb] = Callback.new', 'cb: Other.new', 'cb:']
  ].each do |parameters, edit, call, sink|
    ['super', "super(#{parameters})"].each do |forwarding|
      it "follows #{edit} before #{forwarding}" do
        findings = analyze(parameters, edit, forwarding, call, sink)
        expect(findings).not_to have_key('Callback#to_proc')
        expect(findings).to include('Other#to_proc' => :unreachable)
      end
    end
  end

  it 'keeps keyword forwarding when a branch assigns a positional copy to the keyword rest' do
    findings = analyze('*args, **opts', 'opts = [*args] if false', 'super', 'cb: Callback.new', '*args, cb:, **opts')
    expect(findings).not_to include('Callback#to_proc' => :unreachable)
  end

  it 'keeps the original and both replacements across independent splat choices' do
    edit = 'args = [Callback.new] if ARGV.empty?; opts = {enabled: true} if ARGV.one?'
    findings = analyze('*args, **opts', edit, 'super(*args, **opts)', 'Other.new', 'cb, **opts')
    expect(findings['Callback#to_proc']).not_to eq(:unreachable)
    expect(findings['Other#to_proc']).not_to eq(:unreachable)
  end

  [
    ['copy[0] = Other.new', 'head, cb'],
    ['args[0] = Other.new', 'cb, tail'],
    ['copy.clear', 'cb'],
    ['copy << Other.new', 'head, middle, cb'],
    ['copy[0] = Other.new; args << 1', 'head, cb, last'],
    ['args.clear', 'cb'],
    ['copy.clear; args.push(Other.new)', 'cb, tail']
  ].each do |edit, sink|
    it "keeps each splat separate after #{edit}" do
      findings = analyze('*args', "copy = args.dup; #{edit}", 'super(*copy, *args)', 'Callback.new', sink)
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  [
    ['args.clear.push(Callback.new)', 'Other.new', 'cb'],
    ['args.replace([Other.new]).unshift(Callback.new)', 'Other.new', 'cb, tail'],
    ['args[0] = Other.new; args.push(Callback.new).shift', 'Other.new', 'cb'],
    ['args.shift(2)', 'Other.new, Other.new, Callback.new', 'cb'],
    ['args.pop(2)', 'Callback.new, Other.new, Other.new', 'cb'],
    ['args.delete_at(-2)', 'Other.new, Callback.new', 'cb'],
    ['args.delete_at(8)', 'Callback.new', 'cb'],
    ['args.rotate!(-1)', 'Other.new, Callback.new', 'cb, tail'],
    ['args.insert(-1, Callback.new)', 'Other.new', 'first, cb'],
    ['args.insert(3, Callback.new)', 'Other.new', 'a, b, c, cb'],
    ['args.reverse!', 'Other.new, Callback.new', 'cb, tail'],
    ['args << Other.new; args.pop', 'Callback.new', 'cb'],
    ['args.unshift(Other.new); args.shift', 'Callback.new', 'cb'],
    ['args[0] = Other.new; args.shift', 'Other.new, Callback.new', 'cb'],
    ['args[0] = Other.new; args.delete_at(0)', 'Other.new, Callback.new', 'cb'],
    ['args[0] = Other.new; args.rotate!', 'Other.new, Callback.new', 'cb, tail'],
    ['args[0] = Other.new; args.insert(0, Callback.new)', 'Other.new', 'cb, tail'],
    ['backup = args.dup; args[0] = Other.new; args.replace(backup)', 'Callback.new', 'cb'],
    ['args = [*args, *args]; args[0] = Callback.new', 'Other.new', 'cb, tail'],
    ['args = [*args, *args]', 'Callback.new', 'head, cb']
  ].each do |edit, call, sink|
    ['super', 'super(*args)'].each do |forwarding|
      it "keeps the projection after #{edit} and #{forwarding}" do
        findings = analyze('*args', edit, forwarding, call, sink)
        expect(findings).not_to have_key('Callback#to_proc')
        expect(findings).to include('Other#to_proc' => :unreachable)
      end
    end
  end

  [
    ['*args', 'args << Other.new; args[0] = args.first', 'Callback.new', 'cb, tail'],
    ['*args', 'args[0] = Other.new; args[0] = args.last', 'Other.new, Callback.new', 'cb, tail'],
    ['*args', 'args[1] = args.first; args[0] = args[1]', 'Callback.new', 'cb, tail'],
    ['*args', 'args[0] = Callback.new; args[0] = args[0]', 'Other.new', 'cb'],
    ['*args', 'x = args.pop; args.unshift(x)', 'Callback.new', 'cb'],
    ['*args', 'args.push(args.shift)', 'Callback.new, Other.new', 'other, cb'],
    ['*args', 'copy = args.dup; args.clear; args.concat(copy)', 'Callback.new', 'cb'],
    ['*args', 'args[0] = args.fetch(0, Other.new)', 'Callback.new', 'cb'],
    ['*args', 'args[0] = args.fetch(0, Callback.new)', '', 'cb'],
    ['*args', 'args[0] = args[0].itself', 'Callback.new', 'cb'],
    ['*args', 'args[0] = nil; args[0] ||= Callback.new', 'Other.new', 'cb'],
    ['*args', 'args[0] = Callback.new; args[0] ||= Other.new', 'Other.new', 'cb'],
    ['*args', 'args[0] = Other.new; args[0] &&= Callback.new', 'Other.new', 'cb'],
    ['**opts', 'opts[:cb] = Other.new; opts[:cb] = opts[:source]', 'cb: Other.new, source: Callback.new', 'cb:, **kwargs'],
    ['**opts', 'opts[:x] = Other.new; opts[:cb] = opts.fetch(:cb)', 'cb: Callback.new', 'cb:, **kwargs'],
    ['**opts', 'opts[:cb] = opts.fetch(:cb, Other.new)', 'cb: Callback.new', 'cb:'],
    ['**opts', 'opts[:cb] = opts.fetch(:cb, Callback.new)', '', 'cb:'],
    ['**opts', 'opts[:cb] = (opts[:cb] = Other.new; Callback.new)', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts[:cb] = Other.new; opts.send(:store, :cb, Callback.new)', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts[:cb] = nil; opts[:cb] ||= Callback.new', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts[:cb] = false; opts[:cb] ||= Callback.new', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts[:cb] = Callback.new; opts[:cb] ||= Other.new', 'cb: Other.new', 'cb:']
  ].each do |parameters, edit, call, sink|
    ['super', "super(#{parameters})"].each do |forwarding|
      it "follows reads in #{edit} before #{forwarding}" do
        findings = analyze(parameters, edit, forwarding, call, sink)
        expect(findings).not_to have_key('Callback#to_proc')
        expect(findings).to include('Other#to_proc' => :unreachable)
      end
    end
  end

  [
    ['mirror.clear', '**opts, **mirror', 'cb: Callback.new'],
    ['opts.clear', '**mirror, **opts', 'cb: Callback.new'],
    ['mirror.delete(:cb)', '**opts, **mirror', 'cb: Callback.new'],
    ['opts[:cb] = Callback.new; mirror.delete(:cb)', '**opts, **mirror', 'cb: Other.new'],
    ['mirror[:cb] = Other.new', '**mirror, **opts', 'cb: Callback.new'],
    ['opts[:cb] = Other.new', '**opts, **mirror', 'cb: Callback.new'],
    ['mirror[:cb] = Callback.new', '**mirror, **opts', ''],
    ['opts[:cb] = Callback.new; mirror[:cb] = Other.new', '**mirror, **opts', 'cb: Other.new'],
    ['opts[:cb] = Callback.new; mirror.replace({flag: true})', '**opts, **mirror', 'cb: Other.new']
  ].each do |edit, forwarding, call|
    it "respects keyword precedence after #{edit} in #{forwarding}" do
      findings = analyze('**opts', "mirror = opts.dup; #{edit}", "super(#{forwarding})", call, 'cb:, **unused')
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end

  [
    ['*args', 'args[0] = args[0] || Other.new', 'Callback.new', 'cb'],
    ['*args', 'args[0] = args[0] || Callback.new', 'nil', 'cb'],
    ['**opts', 'opts[:cb] = opts[:cb] || Other.new', 'cb: Callback.new', 'cb:'],
    ['**opts', 'opts[:cb] = opts[:cb] || Callback.new', '', 'cb:'],
    ['**opts', 'key = :cb; opts[:cb] = Other.new; opts[key] = Callback.new', 'cb: Other.new', 'cb:'],
    ['**opts', 'key = :cb; opts.delete(key)', 'cb: Other.new', 'cb: Callback.new'],
    ['**opts', 'opts[:cb] = Other.new; opts.delete_if { true }', 'cb: Other.new', 'cb: Callback.new'],
    ['**opts', 'opts[:cb] = Other.new; opts.merge!(cb: Callback.new) { |_, _, value| value }', 'cb: Other.new', 'cb:'],
    ['**opts', 'opts[:cb] = Callback.new; opts.merge!(cb: Other.new) { |_, value, _| value }', 'cb: Other.new', 'cb:']
  ].each do |parameters, edit, call, sink|
    ['super', "super(#{parameters})"].each do |forwarding|
      it "retains a possible callback after #{edit} before #{forwarding}" do
        findings = analyze(parameters, edit, forwarding, call, sink)
        expect(findings['Callback#to_proc']).not_to eq(:unreachable)
      end
    end
  end

  [
    ['*args', 'args.insert(0, nil); args.compact!', 'Callback.new', 'cb'],
    ['*args', 'args.push(*[Callback.new]); args.shift', 'Callback.new', 'cb'],
    ['*args', 'args.concat(args); args.shift', 'Callback.new', 'cb'],
    ['*args', 'args.insert(0, Other.new); args.slice!(0)', 'Callback.new', 'cb'],
    ['*args', 'first = args.shift(1); args.concat(first)', 'Callback.new', 'cb'],
    ['*args', 'args.replace(setup(args.first))', 'Callback.new', 'cb', 'def setup(cb) = [cb]'],
    ['*args', 'args.replace(setup)', 'Callback.new', 'cb', 'def setup = [build]'],
    ['*args', 'list = setup; list[0] = Callback.new; args.replace(list)', 'Callback.new', 'cb', 'def setup = [Other.new]'],
    ['*args', 'list = setup; alter(list); args.replace(list)', 'Callback.new', 'cb',
     'def setup = [Other.new]; def alter(list) = list[0] = Callback.new'],
    ['**opts', 'opts.replace(opts.compact)', 'cb: Callback.new', 'cb:'],
    ['**opts', 'attrs = {cb: Callback.new}; opts.replace(attrs)', 'cb: Callback.new', 'cb:'],
    ['**opts', 'opts.update(setup)', 'cb: Callback.new', 'cb:', 'def setup = {cb: build}'],
    ['**opts', 'opts.merge!(setup(opts[:cb]))', 'cb: Callback.new', 'cb:', 'def setup(cb) = {cb: cb}'],
    ['**opts', 'opts.update(setup); opts.merge!({**later})', 'cb: Callback.new', 'cb:',
     'def setup = {cb: Other.new}; def later = {cb: build}'],
    ['**opts', 'attrs = setup; attrs[:cb] = Callback.new; opts.merge!(attrs)', 'cb: Callback.new', 'cb:', 'def setup = {cb: Other.new}']
  ].each do |parameters, edit, call, sink, methods|
    ['super', "super(#{parameters})"].each do |forwarding|
      it "keeps possible inputs for #{edit} before #{forwarding}" do
        findings = analyze(parameters, edit, forwarding, call, sink, methods: methods)
        expect(findings['Callback#to_proc']).not_to eq(:unreachable)
      end
    end
  end

  it 'lets a named keyword at bare super supersede a merge into the keyword rest' do
    findings = analyze('cb:, **opts', 'opts.update(setup)', 'super', 'cb: Callback.new', 'cb:', methods: 'def setup = {cb: Other.new}')
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  it 'honors a later incoming keyword when an earlier splat merged a returned hash' do
    findings = analyze('**opts', 'copy = opts.dup; opts.update(setup)', 'super(**opts, **copy)',
                       'cb: Callback.new', 'cb:', methods: 'def setup = {cb: Other.new}')
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  it 'does not spend the method analysis budget rescanning previous writes' do
    writes = (1..45).map { |index| "args[#{index}] = args.first" }.join("\n")
    findings = analyze('*args', writes, 'cb = Callback.new; [1].map(&cb)', 'Other.new', 'cb')
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  [
    ['args.insert(0, Other.new); args.first(1).each { |v| args.delete(v) }', 'Callback.new', 'cb'],
    ['args.insert(0, Other.new); args.delete_if { |x| x.is_a?(Other) }', 'Callback.new', 'cb'],
    ['args.insert(0, nil); args.reject!(&:nil?)', 'Callback.new', 'cb'],
    ['args.reverse!; args[0], args[1] = args[1], args[0]', 'Callback.new, Other.new', 'cb, *rest']
  ].each do |edit, call, sink|
    ['super', 'super(*args)'].each do |forwarding|
      it "retains inputs affected by #{edit} before #{forwarding}" do
        findings = analyze('*args', edit, forwarding, call, sink)
        expect(findings['Callback#to_proc']).not_to eq(:unreachable)
      end
    end
  end

  [
    ['args.pop; args = [*args, *[Callback.new]]', 'Other.new', 'cb'],
    ['args.rotate!; args.insert(0, args.pop)', 'Callback.new, Other.new', 'cb, *rest'],
    ['args.delete_at(0); args[0] = args.first', 'Other.new, Callback.new', 'cb'],
    ['args.insert(0, Callback.new); args[1] = args.first', 'Other.new', 'first, cb'],
    ['args.replace(setup); saved = args.first; args.clear; args << saved', 'Other.new', 'cb'],
    ['args.rotate!; a = args.first; args.push(a); args[0] = Other.new', 'Other.new, Callback.new', 'a, b, cb']
  ].each do |edit, call, sink|
    ['super', 'super(*args)'].each do |forwarding|
      it "reads the intermediate array in #{edit} before #{forwarding}" do
        findings = analyze('*args', edit, forwarding, call, sink, methods: 'def setup = [Callback.new]')
        expect(findings).not_to have_key('Callback#to_proc')
        expect(findings).to include('Other#to_proc' => :unreachable)
      end
    end
  end

  [
    ['args.push(*[Callback.new]); args.shift', 'Other.new', 'cb'],
    ['args.insert(0, *[Callback.new]); args.pop', 'Other.new', 'cb'],
    ['args.unshift(*[Callback.new])', 'Other.new', 'cb, tail'],
    ['args.concat(args); args.shift', 'Callback.new', 'cb'],
    ['args.concat(args.dup); args.pop', 'Callback.new', 'cb'],
    ['args.push(*args); args.shift', 'Callback.new', 'cb'],
    ['args << Other.new; args[0] = args.fetch(2, Callback.new)', 'Other.new', 'cb, tail']
  ].each do |edit, call, sink|
    it "binds the expanded values in #{edit}" do
      findings = analyze('*args', edit, 'super(*args)', call, sink)
      expect(findings).not_to have_key('Callback#to_proc')
      expect(findings).to include('Other#to_proc' => :unreachable)
    end
  end
end

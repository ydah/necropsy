# frozen_string_literal: true

RSpec.describe 'callback conversions in generated method closures' do
  def statuses(source, config: nil)
    definitions = <<~RUBY
      class Callback
        private def to_proc = ->(_value) { :callback }
      end
      class Other
        private def to_proc = ->(_value) { :other }
      end
      class Forwarder
        def self.call(value) = [1].map(&value)
      end
    RUBY
    with_project(files: { 'bin/run.rb' => definitions + source }, config: config) do |root|
      report = Necropsy.analyze(root: root)
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
      report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
    end
  end

  [
    %w[define_method Consumer.new],
    %w[define_singleton_method Consumer]
  ].each do |macro, receiver|
    it "uses a captured array and index in #{macro}" do
      expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
        class Consumer
          callbacks = [Other.new, Callback.new]
          index = 1
          #{macro}(:run) { Forwarder.call(callbacks[index]) }
        end
        #{receiver}.run
      RUBY
    end

    it "uses a captured class to construct a callback in #{macro}" do
      expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
        class Consumer
          callback_class = Callback
          #{macro}(:run) { Forwarder.call(callback_class.new) }
        end
        #{receiver}.run
      RUBY
    end

    it "includes the receiver assigned after #{macro}" do
      expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
        class Consumer
          callback = nil
          #{macro}(:run) { [1].map(&callback) }
          callback = Callback.new
          #{receiver}.run
          callback = nil
        end
      RUBY
    end

    ['callback = captured', 'callback: captured'].each do |parameter|
      it "uses a captured default in #{macro} with |#{parameter}|" do
        expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
          class Consumer
            captured = Callback.new
            #{macro}(:run) { |#{parameter}| [1].map(&callback) }
          end
          #{receiver}.run
        RUBY
      end
    end
  end

  it 'finds the value written through a captured container alias' do
    expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
      class Consumer
        callbacks = { run: nil, unused: Other.new }
        copy = callbacks
        define_method(:run) { [1].map(&callbacks[:run]) }
        copy[:run] = Callback.new
      end
      Consumer.new.run
    RUBY
  end

  it 'keeps the selected endpoint as a possible converter' do
    expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
      class Consumer
        callbacks = [Other.new, Callback.new]
        define_method(:run) { [1].map(&callbacks.last) }
      end
      Consumer.new.run
    RUBY
  end

  it 'includes the values of the container selected by a branch' do
    expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
      class Consumer
        callbacks = ARGV.empty? ? [Callback.new, Other.new] : [nil, Other.new]
        define_method(:run) { [1].map(&callbacks[0]) }
      end
      Consumer.new.run
    RUBY
  end

  it 'constructs a converter using a captured class in the default' do
    expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
      class Consumer
        converter = Callback
        define_method(:run) { |callback = converter.new| [1].map(&callback) }
      end
      Consumer.new.run
    RUBY
  end

  it 'retains a direct conversion when RTA is disabled' do
    findings = statuses(<<~RUBY, config: { analyzers: { static: %w[name_resolution cha] } })
      class Consumer
        callback = Callback.new
        define_method(:run) { [1].map(&callback) }
      end
      Consumer.new.run
    RUBY
    expect(findings).not_to have_key('Callback#to_proc')
    expect(findings).to include('Other#to_proc' => :unreachable)
  end

  it 'keeps a similarly named block parameter separate from a deferred capture' do
    expect(statuses(<<~RUBY)).to include('Callback#to_proc' => :blocked, 'Other#to_proc' => :unreachable)
      class Consumer
        callback = Callback.new
        define_method(:run) { Forwarder.call(callback) }
        [Other.new].each { |callback| callback = Other.new }
      end
      Consumer.new.run
    RUBY
  end

  it 'uses an explicitly passed value instead of a shadowed capture' do
    expect(statuses(<<~RUBY)).to include('Other#to_proc' => :unreachable)
      class Consumer
        callback = Other.new
        define_method(:run) { |callback| [1].map(&callback) }
      end
      Consumer.new.run(Callback.new)
    RUBY
  end
end

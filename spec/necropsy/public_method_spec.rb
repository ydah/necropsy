# frozen_string_literal: true

RSpec.describe 'public_method references' do
  def analyze(source, limit: 4)
    config = {
      cache: { enabled: false },
      entry_points: { extra: ['Caller#run'] },
      resolution: { ambiguity_limit: limit }
    }
    with_project(files: { 'app/reflection.rb' => source }, config: config) do |root|
      report = Necropsy::Runner.new(root: root).analyze
      return report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }
    end
  end

  it 'tracks public callbacks passed on by name and rejects non-public lookups on self' do
    findings = analyze(<<~RUBY)
      class Caller
        def run
          [public_method(:perform), self.public_method("deliver"),
           public_method(:hidden), public_method(:internal).call]
        end

        def perform(arg); end
        def deliver; end
        protected def hidden; end
        private def internal; end
      end
    RUBY

    expect(findings).not_to have_key('Caller#perform')
    expect(findings).not_to have_key('Caller#deliver')
    expect(findings).to include('Caller#hidden' => :unreachable, 'Caller#internal' => :unreachable)
  end

  it 'follows respond_to_missing? when a public callback is synthesized' do
    findings = analyze(<<~RUBY)
      class Caller
        def run = Proxy.new.public_method(:perform)
      end
      class Proxy
        private def respond_to_missing?(name, include_private = false) = true
      end
    RUBY

    expect(findings).not_to have_key('Proxy#respond_to_missing?')
  end

  it 'tracks each possible name when a callback is passed through a local variable' do
    findings = analyze(<<~RUBY)
      class Caller
        def run(flag)
          name = flag ? :perform : :deliver
          public_method(name)
        end

        def perform; end
        def deliver; end
        def unused; end
      end
    RUBY

    expect(findings).to eq('Caller#unused' => :unreachable)
  end

  it 'uses decoded names and keys when a registry selects the callback' do
    findings = analyze(<<~'RUBY')
      class Caller
        def run
          callbacks = { "s\x61ve" => :"per\x66orm" }
          public_method(callbacks.fetch("save"))
        end

        def perform; end
        def unused; end
      end
    RUBY

    expect(findings).to eq('Caller#unused' => :unreachable)
  end

  it 'does not restrict the visibility of the lookup operation itself' do
    findings = analyze(<<~RUBY, limit: 1)
      class Caller
        def run(receiver) = receiver.public_method(:perform)
      end
      class Custom
        protected def public_method(name); end
      end
      class Other
        def public_method(name); end
      end
    RUBY

    expect(findings).to include('Custom#public_method' => :blocked)
  end

  it 'keeps only public targets alive or blocked at the ambiguity limit' do
    source = <<~RUBY
      class Caller
        def run(receiver) = receiver.public_method(:perform)
      end
      class Worker
        def perform; end
      end
      class Other
        protected def perform; end
      end
      class Secret
        private def perform; end
      end
    RUBY

    limited = analyze(source, limit: 1)
    unlimited = analyze(source, limit: 'unlimited')
    expect(limited).to include('Worker#perform' => :blocked)
    expect(unlimited).not_to have_key('Worker#perform')
    [limited, unlimited].each do |findings|
      expect(findings).to include('Other#perform' => :unreachable, 'Secret#perform' => :unreachable)
    end
  end
end

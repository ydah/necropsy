# frozen_string_literal: true

RSpec.describe 'case equality dispatch' do
  def analyze(files)
    with_project(files: files) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def runtime_methods(report)
    report.graph.method_nodes.select { |node| report.reachability.runtime_paths.key?(node.graph_id) }.map(&:symbol_id)
  end

  it 'calls the private singleton and instance comparators of each when condition, once each' do
    report = analyze('bin/main.rb' => <<~RUBY)
      class First
        def self.===(value) = false
        private_class_method :===
      end
      class Second
        private def ===(value) = true
      end
      class Value
        def ===(other) = false
      end
      case Value.new
      when First, Second.new then :matched
      end
    RUBY

    expect(runtime_methods(report)).to include('First.===', 'Second#===')
    expect(runtime_methods(report)).not_to include('Value#===')
    sites = report.graph.call_sites
    expect(sites.count { |site| site.message == 'new' }).to eq(2)
    expect(sites.select { |site| site.message == '===' }.map(&:receiver_name)).to eq(%w[First Second])
  end

  it 'uses local class and instance types across branches and keeps test calls in tests' do
    report = analyze(
      'lib/matchers.rb' => <<~RUBY,
        class First
          def self.===(value) = false
        end
        class Second
          def ===(value) = true
        end
        class Third
          def ===(value) = false
        end
      RUBY
      'spec/matchers_spec.rb' => <<~RUBY
        first = rand < 0.5 ? First : String
        matcher = rand < 0.5 ? Second.new : Third.new
        matcher = Object.new if rand < 0.5
        case 1
        when first, matcher then :matched
        end
      RUBY
    )

    expect(report.findings.to_h { |finding| [finding.node.symbol_id, finding.classification] }).to include(
      'First.===' => :test_only_reachable, 'Second#===' => :test_only_reachable, 'Third#===' => :test_only_reachable
    )
  end

  it 'does not dispatch for a predicate-free case, primitives, unknown receivers or splats' do
    report = analyze('bin/main.rb' => <<~RUBY)
      class Matcher
        def self.===(value) = true
      end
      case
      when Matcher then :truthy
      end
      case 1
      when String, 1, :yes, "yes", unknown, *[Matcher] then :matched
      end
    RUBY

    expect(report.graph.call_sites.map(&:message)).not_to include('===')
    expect(runtime_methods(report)).not_to include('Matcher.===')
  end

  it 'does not call descendants or unrelated comparators for a known plain receiver' do
    report = analyze('bin/main.rb' => <<~RUBY)
      class Plain; end
      class Child < Plain
        def ===(value) = false
      end
      class Other
        def ===(value) = false
      end
      Child.new
      Other.new
      case 1
      when Plain.new then :matched
      end
    RUBY

    expect(report.graph.call_sites.map(&:message)).to include('===')
    expect(runtime_methods(report)).not_to include('Child#===', 'Other#===')
  end

  it 'keeps when self on the current receiver even without a declared comparator' do
    report = analyze('bin/main.rb' => <<~RUBY)
      class Plain
        def check(value)
          case value
          when self then :matched
          end
        end
      end
      class Other
        def ===(value) = true
      end
      Other.new
      Plain.new.check(1)
    RUBY

    expect(report.graph.call_sites.map(&:message)).to include('===')
    expect(runtime_methods(report)).not_to include('Other#===')
  end

  it 'protects a subclass hook reached by when self in an inherited method' do
    report = analyze('bin/main.rb' => <<~RUBY)
      class Base
        def check(value)
          case value
          when self then :matched
          end
        end
      end
      class Child < Base
        def ===(value) = active
        def active = true
      end
      Child.new.check(1)
    RUBY

    expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).to be_empty
  end
end

# frozen_string_literal: true

RSpec.describe 'bound method results' do
  def conversions(definitions, expression)
    files = {
      'lib/document.rb' => <<~RUBY,
        class Live
          private def to_s = 'live'
        end
        class Other
          private def to_s = 'other'
        end
        #{definitions}
      RUBY
      'bin/run.rb' => "require_relative '../lib/document'\nString(#{expression})"
    }
    with_project(files: files) do |root|
      report = Necropsy.analyze(root: root)
      expect_valid_analysis(report)
      yield report.graph if block_given?
      report.actionable_candidates.map { |finding| finding.node.symbol_id }.grep(/#to_s\z/)
    end
  end

  [
    ['class Base; private def render = Live.new; end; class Page < Base; end', 'Page.new.method(:render).call', 'Base#render'],
    ['class Base; def self.render = Live.new; end; class Page < Base; end', 'Page.public_method(:render)[]', 'Base.render'],
    ['module View; def render(item) = item; end; class Page; extend View; end', 'Page.method(:render) === Live.new', 'View#render'],
    ['module View; def render = Live.new; end; class Page; prepend View; def render = Other.new; end',
     'Page.new.public_method(:render).call', 'View#render']
  ].each do |definitions, expression, symbol|
    it "follows the Ruby lookup chain for #{expression}" do
      ids = conversions(definitions, expression) do |graph|
        call = graph.call_sites.find(&:bound_method_invocation?)
        expect(graph.method_lookup(call).targets.map(&:symbol_id)).to eq([symbol])
      end
      expect(ids).to eq(['Other#to_s'])
    end
  end

  ['Page.new.method(:render).call', 'Page.public_method(:render)[]'].each do |expression|
    it "uses the receiver of #{expression} to evaluate an inherited default" do
      prefix = expression.include?('.new') ? '' : 'self.'
      ids = conversions(<<~RUBY, expression)
        class Base
          def #{prefix}label = Other.new
          def #{prefix}render(value = label) = value
        end
        class Page < Base
          def #{prefix}label = Live.new
        end
      RUBY
      expect(ids).to eq(['Other#to_s'])
    end
  end
end

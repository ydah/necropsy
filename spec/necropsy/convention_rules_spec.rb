# frozen_string_literal: true

RSpec.describe Necropsy::ConventionRules do
  subject(:rules) { described_class.new }

  it 'scopes RuboCop event hooks to a RuboCop ancestor' do
    hit = rules.method_hit(
      owner: 'CustomCop', method_name: 'on_send', ancestors: ['RuboCop::Cop::Base'], frameworks: ['rubocop']
    )

    expect(hit).to include('rule_id' => 'rubocop.event_callback', 'family' => 'ancestor_scoped_hook')
    expect(rules.method_hit(owner: 'Unrelated', method_name: 'on_send', ancestors: [], frameworks: ['rubocop'])).to be_nil
  end

  it 'normalizes RuboCop ancestor inputs' do
    options = { owner: 'CustomCop', method_name: :on_send, frameworks: ['rubocop'] }

    expect(rules.method_hit(**options, ancestors: nil)).to be_nil
    expect(rules.method_hit(**options, ancestors: 'RuboCop::Cop::Base')).to include('rule_id' => 'rubocop.event_callback')
    expect(rules.method_hit(**options, ancestors: [:'RuboCop::Cop::Base'])).to include('rule_id' => 'rubocop.event_callback')
  end

  it 'matches Rails callback symbols only in a scoped owner family' do
    hit = rules.method_hit(
      owner: 'AccountsController', method_name: 'before_action', ancestors: [], frameworks: ['rails']
    )

    expect(hit).to include('rule_id' => 'rails.callback_symbol')
    expect(rules.method_hit(owner: 'Utility', method_name: 'before_action', ancestors: [], frameworks: ['rails'])).to be_nil
  end

  it 'keeps event roots separate from ordinary helpers, class methods and other RuboCop classes' do
    source = <<~RUBY
      class Visitor < RuboCop::Cop::Base
        def on_send(node) = visit(node)
        def after_send(node) = :done
        def self.on_send(node) = :class_method
        def ordinary = :unused
        private def visit(node) = node
        private def spare = :unused
      end
      class Utility < RuboCop::Cop::Helper
        def on_call = :unrelated
      end
    RUBY
    with_project(files: { 'lib/visitor.rb' => source }, config: { frameworks: ['rubocop'], cache: { enabled: false } }) do |root|
      report = Necropsy.analyze(root: root)
      graph = report.graph
      events = graph.entry_points.select { |entry| entry.evidence['rule_id'] == 'rubocop.event_callback' }
      expect(events.map { |entry| graph.nodes.exact(entry.node_id).symbol_id }).to contain_exactly('Visitor#on_send', 'Visitor#after_send')
      expect(report.reachability.runtime_paths).to have_key(graph.nodes.fetch('Visitor#visit').graph_id)
      expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
        .to include('Visitor#spare', 'Visitor#ordinary', 'Visitor.on_send', 'Utility#on_call')
    end
  end

  it 'roots RuboCop lifecycle hooks in their dispatch scope and follows their helpers' do
    source = <<~RUBY
      module VersionChecks
        def support_target_rails_version?(version) = check_rails(version)
        def check_rails(version) = version
        def message = :unused
      end
      class Visitor < RuboCop::Cop::Base
        extend VersionChecks

        def initialize = setup
        def validate_config = check_config
        def message(range) = format_message(range)
        def self.joining_forces = forces
        def self.support_target_ruby_version?(version) = version
        def self.autocorrect_incompatible_with = []

        def setup = true
        def check_config = true
        def format_message(range) = range
        def self.forces = []

        def self.message = :unused
        def joining_forces = :unused
        def support_target_ruby_version?(version) = version
      end
    RUBY
    with_project(files: { 'lib/visitor.rb' => source }, config: { frameworks: ['rubocop'], cache: { enabled: false } }) do |root|
      report = Necropsy.analyze(root: root)
      graph = report.graph
      events = graph.entry_points.select { |entry| entry.evidence['rule_id'] == 'rubocop.event_callback' }
      expect(events.map { |entry| graph.nodes.exact(entry.node_id).symbol_id }).to contain_exactly(
        'VersionChecks#support_target_rails_version?', 'Visitor#initialize', 'Visitor#validate_config', 'Visitor#message',
        'Visitor.joining_forces', 'Visitor.support_target_ruby_version?', 'Visitor.autocorrect_incompatible_with'
      )
      helpers = %w[VersionChecks#check_rails Visitor#setup Visitor#check_config Visitor#format_message Visitor.forces]
      expect(report.reachability.runtime_paths).to include(*helpers.map { |name| graph.nodes.fetch(name).graph_id })
      expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).to contain_exactly(
        'VersionChecks#message', 'Visitor.message', 'Visitor#joining_forces', 'Visitor#support_target_ruby_version?'
      )
    end
  end

  it 'protects literal alias and define_method callbacks and their callees' do
    source = <<~RUBY
      class Visitor < RuboCop::Cop::Base
        def handle_send(node) = node
        def handle_int(node) = node
        def handle_str(node) = node
        alias on_send handle_send
        alias_method :on_int, :handle_int
        define_method(:on_str) { |node| handle_str(node) }
        define_singleton_method(:joining_forces) { forces }
        def self.forces = []
        define_method(:unused) { false }
      end
    RUBY
    with_project(files: { 'lib/visitor.rb' => source }, config: { frameworks: ['rubocop'], cache: { enabled: false } }) do |root|
      report = Necropsy.analyze(root: root)
      graph = report.graph
      events = graph.entry_points.select { |entry| entry.evidence['rule_id'] == 'rubocop.event_callback' }
      expect(events.map { |entry| graph.nodes.exact(entry.node_id).symbol_id })
        .to contain_exactly('Visitor#on_send', 'Visitor#on_int', 'Visitor#on_str', 'Visitor.joining_forces')
      helpers = %w[Visitor#handle_send Visitor#handle_int Visitor#handle_str Visitor.forces]
      expect(report.reachability.runtime_paths).to include(*helpers.map { |name| graph.nodes.fetch(name).graph_id })
      expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id }).to contain_exactly('Visitor#unused')
    end
  end

  it 'recognizes event entry points when the analyzed project contains the framework itself' do
    files = {
      'lib/rubocop/cop/base.rb' => 'module RuboCop; module Cop; class Base; end; end; end',
      'lib/rubocop/cop/commissioner.rb' => 'module RuboCop; module Cop; class Commissioner; end; end; end',
      'lib/visitor.rb' => 'class Visitor < RuboCop::Cop::Base; def on_def(node) = node; end'
    }
    with_project(files: files, config: { cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      hook = scan.nodes.find { |node| node.symbol_id == 'Visitor#on_def' }
      expect(scan.entrypoint_hints).to include(have_attributes(node_id: hook.graph_id, reason: :convention_callback))
    end
  end

  it 'uses the first defined superclass when resolving framework ancestry' do
    source = <<~RUBY
      module RuboCop
        module Cop
          class Base; end
          module Local
            class Base; end
            class Visitor < Base
              def on_int(node) = node
              def_node_matcher :unrelated, '(int _)'
            end
            class RealCop < ::RuboCop::Cop::Base
              def on_int(node) = node
              def_node_matcher :real, '(int _)'
            end
          end
        end
      end
    RUBY
    with_project(files: { 'lib/local.rb' => source }, config: { frameworks: ['rubocop'], cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      events = scan.entrypoint_hints.map(&:node_id)
      expect(scan.nodes.filter_map { |node| node.symbol_id if events.include?(node.graph_id) })
        .to contain_exactly('RuboCop::Cop::Local::RealCop#on_int')
      expect(scan.nodes.select { |node| node.defined_via == :def_node_matcher }.map(&:symbol_id))
        .to contain_exactly('RuboCop::Cop::Local::RealCop#real')
    end
  end

  it 'activates an included event through its host even when the inclusion is in a different file' do
    source = <<~RUBY
      module Punctuation
        def on_new_investigation
          check_space
        end
        def check_space = true
      end
      module VisitorHooks
        include Punctuation
      end
      module Utility
        def on_unrelated = :unused
      end
      class Spacing < RuboCop::Cop::Base
        def check_space = super && sequence?
        private def sequence? = true
        private def other = false
      end
    RUBY
    files = {
      'lib/callbacks.rb' => source,
      'lib/register.rb' => 'class Spacing; include VisitorHooks; extend Utility; end',
      'spec/spacing_spec.rb' => 'class Spacing; include VisitorHooks; end'
    }
    with_project(files: files, config: { frameworks: ['rubocop'], cache: { enabled: false } }) do |root|
      report = Necropsy.analyze(root: root)
      graph = report.graph
      callback = graph.nodes.fetch('Punctuation#on_new_investigation')
      expect(graph.entry_points).to include(have_attributes(
                                              node_id: callback.graph_id, reason: :convention_callback,
                                              evidence: include('host' => 'Spacing', 'rule_id' => 'rubocop.event_callback')
                                            ))
      expect(report.findings.select(&:actionable?).map { |finding| finding.node.symbol_id })
        .to contain_exactly('Spacing#other', 'Utility#on_unrelated')
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'does not turn a production mixin into a runtime root through a test-only cop' do
    files = {
      'lib/visitor.rb' => 'module Visitor; def on_send(node) = node; end',
      'spec/visitor_spec.rb' => 'class TestCop < RuboCop::Cop::Base; include Visitor; end'
    }
    with_project(files: files, config: { frameworks: ['rubocop'], cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      visitor = scan.nodes.find { |node| node.symbol_id == 'Visitor#on_send' }
      expect(scan.entrypoint_hints.map(&:node_id)).not_to include(visitor.graph_id)
    end
  end

  it 'does not promote test-only mixin registrations in production cop reopenings' do
    files = {
      'lib/visitor.rb' => <<~RUBY,
        module Visitor
          def on_unrelated = :unused
          def joining_forces = []
        end
        module ProductionMixin; end
        class TestHost < RuboCop::Cop::Base
          include ProductionMixin
        end
      RUBY
      'spec/visitor_spec.rb' => <<~RUBY
        class TestHost; include Visitor; extend Visitor; end
        module ProductionMixin; include Visitor; end
      RUBY
    }
    with_project(files: files, config: { frameworks: ['rubocop'], cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      expect(scan.entrypoint_hints).to be_empty
    end
  end

  it 'rejects broad unscoped rules' do
    expect do
      described_class::Rule.new(id: 'broad', family: :hook, methods: ['on_send'])
    end.to raise_error(ArgumentError, /unscoped/)
  end

  it 'rejects excess rules instead of silently truncating them' do
    repeated = Array.new(described_class::MAX_RULES + 1) do |index|
      described_class::Rule.new(id: "rule.#{index}", family: :hook, methods: ['call'], owner_patterns: ['Owner'])
    end

    expect { described_class.new(rules: repeated) }.to raise_error(ArgumentError, /too many convention rules/)
  end

  it 'emits a scoped root for a RuboCop on_* method' do
    source = <<~RUBY
      class ScopedCop < RuboCop::Cop::Base
        def on_send(node)
        end
      end
      class Unrelated
        def on_send(node)
        end
      end
    RUBY

    with_project(files: { 'lib/cop.rb' => source }, config: { frameworks: ['rubocop'], cache: { enabled: false } }) do |root|
      scan = scan_project(root)

      hinted_symbols = scan.entrypoint_hints.filter_map do |hint|
        scan.nodes.find { |node| node.graph_id == hint.node_id }&.symbol_id
      end
      expect(hinted_symbols).to include('ScopedCop#on_send')
      expect(hinted_symbols).not_to include('Unrelated#on_send')
    end
  end

  it 'enables framework rules from a safely inventoried dependency artifact' do
    source = <<~RUBY
      class ScopedCop < RuboCop::Cop::Base
        def on_send(node)
        end
      end
    RUBY

    with_project(
      files: { 'Gemfile.lock' => "    rubocop (1.80.0)\n", 'lib/cop.rb' => source },
      config: { cache: { enabled: false } }
    ) do |root|
      scan = scan_project(root)
      hinted_symbols = scan.entrypoint_hints.map do |hint|
        scan.nodes.find { |node| node.graph_id == hint.node_id }&.symbol_id || hint.node_id
      end

      expect(hinted_symbols).to include('ScopedCop#on_send')
    end
  end

  it 'evaluates non-on method names for matching framework families' do
    source = <<~RUBY
      class AccountsController < ApplicationController
        def before_action
        end
      end
    RUBY

    with_project(files: { 'app/controllers/accounts_controller.rb' => source },
                 config: { frameworks: ['rails'], cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      hinted_symbols = scan.entrypoint_hints.filter_map do |hint|
        scan.nodes.find { |node| node.graph_id == hint.node_id }&.symbol_id
      end

      expect(hinted_symbols).to include('AccountsController#before_action')
    end
  end

  it 'roots only owner- or ancestor-scoped framework runtime hooks' do
    source = <<~RUBY
      class EventsChannel
        def subscribed; end
      end
      class ImportWorker
        include Sidekiq::Job
        def perform; end
      end
      class QueryResolver < GraphQL::Schema::Resolver
        def resolve; end
      end
      class AccountSerializer
        def display_name; end
      end
      class Unrelated
        def subscribed; end
        def perform; end
        def resolve; end
        def display_name; end
      end
    RUBY
    frameworks = %w[rails sidekiq graphql active_model_serializers]

    with_project(files: { 'app/framework_hooks.rb' => source },
                 config: { frameworks: frameworks, cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      hinted_symbols = scan.entrypoint_hints.filter_map do |hint|
        scan.nodes.find { |node| node.graph_id == hint.node_id }&.symbol_id
      end

      expect(hinted_symbols).to include(
        'EventsChannel#subscribed', 'ImportWorker#perform', 'QueryResolver#resolve',
        'AccountSerializer#display_name'
      )
      expect(hinted_symbols.grep(/Unrelated/)).to be_empty
    end
  end

  it 'roots static GraphQL field methods and blocks dynamic resolver names within GraphQL owners' do
    source = <<~RUBY
      class QueryType < GraphQL::Schema::Object
        field :account, String
        field :profile, String, method: :display_profile
        field dynamic_name, String, method: dynamic_method
        def account; end
        def display_profile; end
        def unrelated; end
      end
      class Unrelated
        field :decoy, String
        def decoy; end
      end
      class StaticQueryType < GraphQL::Schema::Object
        field :viewer, String
        def viewer; end
        def ordinary_dead; end
      end
    RUBY

    with_project(files: { 'app/graphql/query_type.rb' => source },
                 config: { frameworks: ['graphql'], cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      hinted_symbols = scan.entrypoint_hints.map do |hint|
        scan.nodes.find { |node| node.graph_id == hint.node_id }&.symbol_id || hint.node_id
      end

      expect(hinted_symbols).to include('QueryType#account', 'QueryType#display_profile', 'StaticQueryType#viewer')
      expect(hinted_symbols).not_to include('QueryType#unrelated', 'Unrelated#decoy')
      expect(scan.semantic_blockers).to include(
        have_attributes(kind: :graphql_field, scope_kind: :owner, scope_value: 'QueryType')
      )
      report = Necropsy::Runner.new(root: root).analyze
      expect(report.graph.entry_points.map(&:node_id)).to include(
        scan.nodes.find { |node| node.symbol_id == 'StaticQueryType#viewer' }.graph_id
      )
      candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }
      expect(candidates).to include('StaticQueryType#ordinary_dead')
      expect(candidates).not_to include('StaticQueryType#viewer')
    end
  end

  it 'roots job, worker, and cable runtime callback blocks without treating data arguments as methods' do
    source = <<~RUBY
      class ImportJob < ApplicationJob
        retry_on StandardError do
          retry_cleanup
        end
      end
      class ImportWorker
        include Sidekiq::Job
        sidekiq_retries_exhausted do
          exhausted_cleanup
        end
      end
      class EventsChannel
        stream_from 'events' do
          consume_event
        end
      end
    RUBY

    with_project(files: { 'app/runtime_callbacks.rb' => source },
                 config: { frameworks: %w[rails sidekiq], cache: { enabled: false } }) do |root|
      scan = scan_project(root)
      rooted = scan.entrypoint_hints.select { |hint| hint.reason == :callback_registered }
      synthetic = scan.nodes.select { |node| node.defined_via == :runtime_callback_block }
      messages = synthetic.map do |callback|
        scan.call_sites.select { |site| site.caller_id == callback.graph_id }.map(&:message)
      end

      expect(rooted.map(&:node_id)).to include(*synthetic.map(&:graph_id))
      expect(messages).to contain_exactly(['retry_cleanup'], ['exhausted_cleanup'], ['consume_event'])
      expect(rooted.map(&:node_id)).not_to include('EventsChannel#events')
    end
  end
end

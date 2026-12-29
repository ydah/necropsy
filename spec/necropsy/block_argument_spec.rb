# frozen_string_literal: true

RSpec.describe 'Block arguments' do
  {
    'define_method(:run, &body_factory)' => 'Example#run',
    'define_singleton_method(:run, &body_factory)' => 'Example.run',
    'define_method(dynamic_name, &body_factory)' => :dynamic_definition,
    'define_singleton_method(dynamic_name, &body_factory)' => :dynamic_singleton_definition,
    'class_eval(&body_factory)' => :variable_eval
  }.each do |invocation, evidence|
    it "scans #{invocation} and visits the callable expression" do
      source = "class Example; #{invocation}; end"
      root = create_project(files: { 'lib/example.rb' => source })
      scan = scan_project(root)

      file = scan.nodes.find { |definition| definition.defined_via == :file }
      expect(scan.call_sites).to include(have_attributes(caller_id: file.graph_id, message: 'body_factory'))
      if evidence.is_a?(Symbol)
        expect(scan.semantic_blockers.map(&:kind)).to include(evidence)
      else
        expect(scan.nodes.map(&:symbol_id)).to include(evidence)
      end
    end
  end

  it 'scans forwarded constructor blocks in the surrounding scope' do
    root = create_project(
      files: {
        'lib/example.rb' => <<~RUBY_SOURCE
          class Example
            Record = Struct.new(:name, &struct_factory)
            Value = Data.define(:title, &data_factory)
          end
        RUBY_SOURCE
      }
    )
    scan = scan_project(root)

    expect(scan.nodes.map(&:symbol_id)).to include('Example::Record#name', 'Example::Value#title')
    expect(scan.call_sites.map { |site| [site.message, site.receiver_name] }).to include(
      %w[struct_factory Example], %w[data_factory Example]
    )
    expect(scan.semantic_blockers).to include(
      have_attributes(kind: :dynamic_generated_methods, scope_value: 'Example::Record'),
      have_attributes(kind: :dynamic_generated_methods, scope_value: 'Example::Value')
    )
  end

  ['before_save(&callback_factory)', 'retry_on(StandardError, &callback_factory)'].each do |registration|
    it "records uncertainty for #{registration} and visits the callable expression" do
      source = "class Example; #{registration}; end"
      root = create_project(files: { 'app/jobs/example.rb' => source }, config: { frameworks: ['rails'] })
      scan = scan_project(root)

      expect(scan.call_sites.map(&:message)).to include('callback_factory')
      expect(scan.semantic_blockers).to include(
        have_attributes(kind: :framework_runtime_callback, scope_kind: :owner, scope_value: 'Example')
      )
    end
  end

  it 'accepts empty literal callback blocks' do
    root = create_project(
      files: { 'app/jobs/example.rb' => 'class Example; before_save {}; retry_on(StandardError) {}; end' },
      config: { frameworks: ['rails'] }
    )

    expect(scan_project(root).file_statuses).to include('app/jobs/example.rb' => :complete)
  end

  it 'preserves a GraphQL resolver hint and visits the callable expression' do
    root = create_project(
      files: { 'app/graphql/query_type.rb' => 'class QueryType; field(:name, String, &field_factory); def name; end; end' },
      config: { frameworks: ['graphql'] }
    )
    scan = scan_project(root)

    expect(scan.call_sites.map(&:message)).to include('field_factory')
    expect(scan.entrypoint_hints).to include(have_attributes(node_id: 'QueryType#name', reason: :graphql_field))
  end

  it 'tracks the extension expression on a Rails scope' do
    root = create_project(
      files: { 'app/models/example.rb' => 'class Example; scope(:active, relation_factory, &extension_factory); end' },
      config: { frameworks: ['rails'] }
    )
    scan = scan_project(root)

    expect(scan.nodes.map(&:symbol_id)).to include('Example.active')
    expect(scan.call_sites.map(&:message)).to include('relation_factory', 'extension_factory')
    expect(scan.semantic_blockers.map(&:kind)).to include(:rails_generated_methods)
  end

  it 'keeps literal routes and records uncertainty for a forwarded routes block' do
    root = create_project(
      files: {
        'config/routes.rb' => <<~RUBY_SOURCE,
          Rails.application.routes.draw do
            get 'widgets', to: 'widgets#index'
            concern :auditable, &audit_routes
          end
          Rails.application.routes.draw(&route_factory('get "decoys", to: "decoys#show"'))
        RUBY_SOURCE
        'app/controllers/controllers.rb' => <<~RUBY_SOURCE
          class WidgetsController; def index; end; end
          class DecoysController; def show; end; end
        RUBY_SOURCE
      },
      config: { frameworks: ['rails'] }
    )
    graph = Necropsy.analyze(root: root).graph
    route_entries = graph.entry_points.select { |entry| entry.reason == :rails_route }.map(&:node_id)
    action = graph.method_nodes.find { |node| node.symbol_id == 'WidgetsController#index' }

    expect(route_entries).to contain_exactly(action.graph_id)
    expect(graph.blockers.select { |blocker| blocker.kind == :rails_route_dynamic }.map { |blocker| blocker.metadata['line'] })
      .to contain_exactly(3, 5)
  end

  it 'reports a forwarded inflections block as unavailable' do
    root = create_project(
      files: { 'config/initializers/inflections.rb' => 'ActiveSupport::Inflector.inflections(:en, &custom_inflections)' },
      config: { frameworks: ['rails'] }
    )
    graph = Necropsy.analyze(root: root).graph

    expect(graph.blockers).to include(have_attributes(kind: :rails_route_health, scope_kind: :global))
  end

  it 'ignores unavailable gemspec metadata when the specification block is forwarded' do
    root = create_project(
      files: {
        'example.gemspec' => "setup = ->(spec) { spec.name = 'example' }; Gem::Specification.new(&setup)",
        'lib/example.rb' => 'class Example; def self.run; end; end'
      }
    )
    graph = Necropsy.analyze(root: root).graph

    expect(graph.entry_points.map(&:reason)).to include(:main_script)
    expect(graph.entry_points.map(&:reason)).not_to include(:public_api_declared)
  end
end

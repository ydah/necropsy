# frozen_string_literal: true

RSpec.describe 'Ruby accessor declarations' do
  def scan(source)
    with_project(files: { 'bin/run.rb' => source }) { |root| scan_project(root) }
  end

  def definitions(result)
    result.nodes.select(&:method?).map { |node| [node.symbol_id, node.visibility] }
  end

  it 'emits only the declared reader or writer and handles string visibility modifiers' do
    result = scan(<<~RUBY)
      class User
        def email = :redacted
        private attr_writer :email, "token"
        protected attr_accessor "name"
        class << self
          attr_writer :registry
        end
      end
    RUBY
    expect(definitions(result)).to contain_exactly(
      ['User#email', :public], ['User#email=', :private], ['User#token=', :private],
      ['User#name', :protected], ['User#name=', :protected], ['User.registry=', :public]
    )
    expect(result.semantic_blockers).to be_empty
  end

  it 'models attr readers and the two-argument boolean form' do
    result = scan(<<~RUBY)
      class Settings
        attr :first, "second"
        private attr :active, true
        attr :secret, false
      end
    RUBY
    expect(definitions(result)).to contain_exactly(
      ['Settings#first', :public], ['Settings#second', :public], ['Settings#secret', :public],
      ['Settings#active', :private], ['Settings#active=', :private]
    )
    expect(result.semantic_blockers).to be_empty
  end

  it 'distinguishes calls on a class object from ordinary attr calls' do
    result = scan(<<~RUBY)
      class Document; end
      class Installer
        private
        Document.attr_writer "status"
        def read(element) = element.attr(:title)
      end
      Document.attr_reader :title
    RUBY
    expect(definitions(result)).to contain_exactly(
      ['Document#status=', :public], ['Document#title', :public], ['Installer#read', :private]
    )
    expect(result.call_sites.map(&:message)).to include('attr')
  end

  it 'declares accessors on a singleton class through an explicit receiver or local alias' do
    result = scan(<<~RUBY)
      class Host; end
      Host.singleton_class.attr_reader :label
      table = Host.singleton_class
      table.attr_writer :token
      Host.private_class_method :token=
    RUBY
    expect(definitions(result)).to contain_exactly(['Host.label', :public], ['Host.token=', :private])
  end

  it 'preserves the known writers and the call computing a dynamic name' do
    result = scan('class Box; attr_writer :first, next_name; end')
    expect(definitions(result)).to eq([['Box#first=', :public]])
    expect(result.call_sites.map(&:message)).to eq(['next_name'])
    expect(result.semantic_blockers).to contain_exactly(have_attributes(kind: :dynamic_generated_methods, scope_value: 'Box'))
  end

  it 'distinguishes custom declarations from macros that forward to Ruby' do
    result = scan(<<~RUBY)
      class User
        def self.attr(name) = name
        def self.attr_reader(*names) = super
        attr :skipped
        attr_reader :real
      end
    RUBY
    expect(definitions(result)).to contain_exactly(
      ['User.attr', :public], ['User.attr_reader', :public], ['User#real', :public]
    )
    expect(result.call_sites.map(&:message)).to include('attr')
  end

  it 'dispatches inherited and extended accessor macros without inventing methods' do
    source = <<~RUBY
      class Parent
        def self.attr(name) = record(name)
        def self.record(name) = name
      end
      module Helpers
        def attr_reader(name) = save(name)
        def save(name) = name
      end
      class Client < Parent
        extend Helpers
        attr :token
        attr_reader :label
      end
      class Normal
        attr :token
        attr_reader :label
      end
      [Client.instance_methods(false), Normal.instance_methods(false).sort]
    RUBY
    expect(Module.new.module_eval(source)).to eq([[], %i[label token]])
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.findings.map { |finding| finding.node.symbol_id }).to match_array(%w[Normal#label Normal#token])
      expect(report.graph.nodes.values.map(&:symbol_id)).not_to include('Client#token', 'Client#label')
    end
  end

  it 'treats calls on ordinary instances as method calls' do
    source = <<~RUBY
      class Builder
        def attr_reader(name) = name
        def run = attr_reader(:token)
      end
      Builder.new.run
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      expect(definitions(scan_project(root)).map(&:first)).to eq(%w[Builder#attr_reader Builder#run])
      expect(Necropsy.analyze(root: root).findings).to be_empty
    end
  end

  it 'keeps a test override out of production accessor declarations' do
    files = {
      'lib/widget.rb' => 'class Widget; attr :label; end',
      'spec/widget_spec.rb' => 'class Widget; def self.attr(name) = name; attr :fake; end'
    }
    with_project(files: files) do |root|
      expect(definitions(scan_project(root)).map(&:first)).to contain_exactly('Widget#label', 'Widget.attr')
    end
  end

  it 'finds a custom macro across files even when its call sorts first' do
    files = {
      'bin/run.rb' => "require_relative '../lib/host'\nHost.attr :token",
      'lib/host.rb' => 'class Host; class << self; def attr(name) = name; end; end'
    }
    with_project(files: files) do |root|
      expect(definitions(scan_project(root))).to eq([['Host.attr', :public]])
      expect(Necropsy.analyze(root: root).findings).to be_empty
    end
  end

  ['def Host.attr_reader(name) = name', 'class << Host; def attr_reader(name) = name; end'].each do |definition|
    it "resolves the owner of #{definition} after indexing later files" do
      files = {
        'bin/run.rb' => <<~RUBY,
          require_relative '../lib/host'
          module App
            #{definition}
            Host.attr_reader :token
          end
        RUBY
        'lib/host.rb' => 'class Host; end'
      }
      with_project(files: files) do |root|
        expect(definitions(scan_project(root))).to eq([['Host.attr_reader', :public]])
        expect(Necropsy.analyze(root: root).findings).to be_empty
      end
    end
  end

  it 'uses the real class for singleton definitions through constant aliases' do
    source = <<~RUBY
      class Host; end
      Target = Host
      def Target.attr(name) = name
      class << Target
        def attr_reader(name) = name
      end
      Host.attr :token
      Target.attr_reader :label
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      expect(definitions(scan_project(root)).map(&:first)).to eq(%w[Host.attr Host.attr_reader])
      expect(Necropsy.analyze(root: root).findings).to be_empty
    end
  end

  it 'tracks private accessor overrides inside singleton-class statements' do
    source = <<~RUBY
      class Host
        class << self
          begin
            private def attr_reader(name) = register(name)
          end
          def register(name) = name
        end
        attr_reader :token
      end
      Host.instance_methods(false)
    RUBY
    expect(Module.new.module_eval(source)).to be_empty
    with_project(files: { 'bin/run.rb' => source }) do |root|
      expect(definitions(scan_project(root))).to eq([['Host.attr_reader', :private], ['Host.register', :public]])
      expect(Necropsy.analyze(root: root).findings).to be_empty
    end
  end

  it 'follows a forwarding wrapper and respects declarations before the override' do
    source = <<~RUBY
      class Host
        attr :before
        def self.attr(...)
          register
          super
        end
        def self.register = :called
        attr :after
      end
      [Host.new.before, Host.new.after]
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      result = scan_project(root)
      expect(result.call_sites.select { |site| site.message == 'attr' && site.receiver_kind != :super }.map(&:line)).to eq([8])
      expect(definitions(result).map(&:first)).to include('Host#before', 'Host#after')
      expect(Necropsy.analyze(root: root).findings).to be_empty
    end
  end

  it 'distinguishes Struct names and options from Struct and Data members' do
    result = scan(<<~RUBY)
      Point = Struct.new("NamedPoint", :x, "y", keyword_init: true)
      Box = ::Struct.new(nil, :item, keyword_init: false)
      Pair = ::Data.define("first", :last)
    RUBY
    expect(definitions(result).map(&:first)).to contain_exactly(
      'Point#x', 'Point#x=', 'Point#y', 'Point#y=', 'Box#item', 'Box#item=', 'Pair#first', 'Pair#last'
    )
    expect(result.semantic_blockers).to be_empty
  end

  it 'retains calls that compute options and member names on qualified assignments' do
    source = <<~RUBY
      module Types
        def self.keywords? = true
        def self.field = :value
      end
      Types::Box = Struct.new(:id, Types.field, keyword_init: Types.keywords?)
      Types::Label = Data.define(:name)
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      result = scan_project(root)
      expect(definitions(result).map(&:first)).to contain_exactly(
        'Types.keywords?', 'Types.field', 'Types::Box#id', 'Types::Box#id=', 'Types::Label#name'
      )
      expect(result.semantic_blockers).to contain_exactly(have_attributes(kind: :dynamic_generated_methods, scope_value: 'Types::Box'))
      report = Necropsy.analyze(root: root)
      expect(report.findings.map { |finding| finding.node.symbol_id }).not_to include('Types.field', 'Types.keywords?')
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'visits expressions inside ordinary Struct declarations and ignores a shadowed Struct' do
    result = scan(<<~RUBY)
      Example = Struct.new(:id, keyword_init: configured?)
      module App
        class Struct; def self.new(name) = name; end
        Local = Struct.new(:token)
      end
    RUBY
    expect(definitions(result).map(&:first)).to contain_exactly('Example#id', 'Example#id=', 'App::Struct.new')
    expect(result.call_sites.map(&:message)).to include('configured?', 'new')
    expect(result.semantic_blockers).to be_empty
  end

  it 'keeps built-in factory calls separate from unrelated methods of the same name' do
    source = <<~RUBY
      class Other
        def self.new = :unused
        def self.define(x) = x
      end
      Point = ::Struct.new(:x)
      Coord = ::Data.define(:x)
      [Point[1].x, Coord[1].x]
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      findings = Necropsy.analyze(root: root).findings
      expect(findings.map { |finding| finding.node.symbol_id }).to include('Other.new', 'Other.define')
    end
  end

  it 'dispatches a factory through a prepended singleton class module' do
    source = <<~RUBY
      module Register
        def new(*args)
          mark
          super
        end
        def mark = :registered
      end
      class Other
        def self.new = :unused
      end
      Struct.singleton_class.prepend Register
      Point = ::Struct.new(:x)
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.graph.class_info('Struct')&.singleton_prepends).to eq(['Register'])
      ids = report.findings.map { |finding| finding.node.symbol_id }
      expect(ids).to include('Other.new')
      expect(ids).not_to include('Register#new', 'Register#mark')
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end

  it 'resolves extensions of core factories from nested namespaces without capturing shadows' do
    source = <<~RUBY
      module Wrapper
        class << Data
          alias original define
          def define(*args) = original(*args)
        end
        module Decorator
          def new(*args) = super
        end
        Struct.singleton_class.prepend Decorator
      end
      module App
        class Data; def self.define(*) = :unused; end
      end
      Point = ::Data.define(:x)
      Pair = ::Struct.new(:x, :y)
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      report = Necropsy.analyze(root: root)
      expect(report.graph.class_info('Struct')&.singleton_prepends).to eq(['Wrapper::Decorator'])
      expect(report.graph.nodes.values.map(&:symbol_id)).to include('Data.define', 'Data.original', 'App::Data.define')
      ids = report.findings.map { |finding| finding.node.symbol_id }
      expect(ids).to include('App::Data.define')
      expect(ids).not_to include('Data.define', 'Data.original', 'Wrapper::Decorator#new')
    end
  end

  it 'dispatches the factory once even when also generating the members' do
    source = <<~RUBY
      class Data
        class << self
          alias original define
          def define(*args)
            register
            original(*args)
          end
          def register = :registered
        end
      end
      module Types; end
      Types::Point = ::Data.define(:x)
      Pair = ::Struct.new(:left, :right)
      Types::Point.new(1).x
    RUBY
    with_project(files: { 'bin/run.rb' => source }) do |root|
      result = scan_project(root)
      factories = result.call_sites.select { |site| %w[Data Struct].include?(site.receiver_name) && site.receiver_kind == :constant }
      expect(factories.map(&:message)).to contain_exactly('define', 'new')
      report = Necropsy.analyze(root: root)
      expect(report.findings.map { |finding| finding.node.symbol_id }).not_to include('Data.define', 'Data.original', 'Data.register', 'Types::Point#x')
      expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true)
    end
  end
end

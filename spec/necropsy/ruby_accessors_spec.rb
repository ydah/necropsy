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

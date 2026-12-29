# frozen_string_literal: true

RSpec.describe 'references required when Ruby evaluates method declarations' do
  def analyze(body, call: '', extra: {})
    source = "module Tool\n  #{body}\nend\n"
    with_project(files: { 'lib/tool.rb' => source, 'bin/run.rb' => "require_relative '../lib/tool'\n#{call}" }.merge(extra)) do |root|
      Necropsy.analyze(root: root).tap { |report| expect(Necropsy::GraphSelfCheck.new(report).validate!).to be(true) }
    end
  end

  def finding(report, name = 'Tool#work')
    report.findings.find { |entry| entry.node.symbol_id == name }
  end

  [
    'module_function :work', 'private :work', 'protected "work"', 'public [:work]',
    'alias run work', 'alias_method :run, :work'
  ].each do |directive|
    it "keeps the target of #{directive} without treating its body as executed" do
      report = analyze("def work = helper\n  #{directive}\n  private def helper = :ok")

      expect(finding(report)).to have_attributes(classification: :blocked, actionability: :diagnostic)
      expect(finding(report).blockers).to include(have_attributes(kind: :declaration_dependency,
                                                                  metadata: include('file' => 'lib/tool.rb', 'line' => 3)))
      expect(finding(report).reasons).to include(%r{lib/tool.rb:3 needs work})
      expect(finding(report).reasons).not_to include(/unresolved runtime dispatch/)
      expect(finding(report, 'Tool#helper')).to be_actionable
    end
  end

  it 'keeps the right side of a named singleton visibility change' do
    report = analyze("def work = :instance\n  def self.work = :class\n  private_class_method :work")

    expect(finding(report, 'Tool.work')).not_to be_actionable
    expect(finding(report)).to be_actionable
  end

  ['undef work', 'undef_method :work', 'remove_method :work'].each do |directive|
    it "protects private method targets of #{directive} only on the affected table" do
      report = analyze("private def work = :unused\n  def self.work = :other\n  #{directive}",
                       extra: { 'lib/other.rb' => "class Other\n  def work = :unused\nend\n" },
                       call: "require_relative '../lib/other'")

      expect(finding(report)).not_to be_actionable
      expect(finding(report, 'Tool.work')).to be_actionable
      expect(finding(report, 'Other#work')).to be_actionable
    end
  end

  it 'links an explicit module function to its definition in a reopened module' do
    report = analyze('def work = :ok', call: "require_relative '../lib/copy'\nTool.work",
                                       extra: { 'lib/copy.rb' => "module Tool\n  module_function :work\nend\n" })

    expect(finding(report)).not_to be_actionable
    expect(finding(report).blockers).to include(have_attributes(kind: :declaration_dependency,
                                                                metadata: include('file' => 'lib/copy.rb', 'line' => 2)))
  end

  ["module_function\n  def work = 1", 'module_function def work = 1'].each do |body|
    it "protects the source of a live singleton copy in #{body.inspect}" do
      report = analyze(body, call: 'Tool.work')

      expect(finding(report)).not_to be_actionable
      expect(report.reachability.runtime_paths).not_to have_key(finding(report).node.graph_id)
    end
  end

  it 'protects a public copy when its private instance definition is used through a mixin' do
    report = analyze("module_function\n  def work = 1", call: <<~RUBY)
      class Job
        include Tool
        def run = work
      end
      Job.new.run
    RUBY

    expect(finding(report, 'Tool.work')).not_to be_actionable
  end

  it 'keeps standalone visibility wrappers and unrelated declarations eligible' do
    report = analyze("private def work = 1\n  def self.build = 1\n  private_class_method def self.spare = 2")

    expect(finding(report)).to be_actionable
    expect(finding(report, 'Tool.spare')).to be_actionable
    expect(finding(report, 'Tool.build')).to be_actionable
  end

  it 'retains review candidates when neither copy is needed' do
    report = analyze("module_function\n  def work = :unused")

    expect(finding(report)).to be_actionable
    expect(finding(report, 'Tool.work')).to be_actionable
  end

  ['private :work', 'alias run work', 'module_function :work', 'undef work', 'undef_method :work', 'remove_method :work'].each do |directive|
    it "resolves a reopened module alias for #{directive}" do
      report = analyze('def work = :ok', call: "T = Tool\nmodule T\n  #{directive}\nend")

      expect(finding(report)).not_to be_actionable
    end
  end

  it 'resolves nested declarations under a qualified module alias' do
    report = analyze("module Nested\n    def work = 1\n  end",
                     call: "T = Tool\nmodule T::Nested\n  alias copy work\nend")
    expect(finding(report, 'Tool::Nested#work')).not_to be_actionable
  end

  ['undef work', 'alias run work', 'private :work', 'module_function :work'].each do |directive|
    it "bounds #{directive} to all possible modules in a conditional alias" do
      report = analyze('def work = :used', call: <<~RUBY)
        module Spare
          def work = :possible
        end
        module Other
          def work = :unused
        end
        T = ARGV.empty? ? Tool : Spare
        module T
          #{directive}
        end
      RUBY
      expect(finding(report)).not_to be_actionable
      expect(finding(report, 'Spare#work')).not_to be_actionable
      expect(finding(report, 'Other#work')).to be_actionable
    end
  end

  it 'keeps the name in scope if the target of a reopened module cannot be determined' do
    report = analyze("def work = :ok\n  def spare = :unused", call: <<~RUBY)
      def self.choose = Tool
      T = choose
      module T
        remove_method :work
      end
    RUBY
    expect(finding(report)).not_to be_actionable
    expect(finding(report, 'Tool#spare')).to be_actionable
  end

  it 'keeps a new nested module separate from an outer alias of the same name' do
    report = analyze('def work = :ok', call: <<~RUBY)
      T = Tool
      module Library
        module T
          def work = 1
          private :work
        end
      end
    RUBY

    expect(finding(report)).to be_actionable
    expect(finding(report, 'Library::T#work')).not_to be_actionable
  end

  ['Tool.send(:public, :work)', 'Tool.send(:module_function, :work)', 'Tool.__send__(:alias_method, :copy, :work)',
   'module Tool; send(:alias_method, :copy, :work); end', 'module Tool; send(:module_function, :work); end',
   'name = :work; Tool.send(:alias_method, :copy, name)'].each do |directive|
    it "protects the original definition for #{directive}" do
      report = analyze("def work = :ok\n  def self.spare = :ok\n  def spare = 1", call: directive)

      expect(finding(report)).not_to be_actionable
      expect(finding(report, 'Tool.spare')).to be_actionable
      expect(finding(report, 'Tool#spare')).to be_actionable
    end
  end

  it 'reports redefinitions when a reflected copy replaces an existing method' do
    report = analyze("def work = :ok\n  def self.work = :old\n  def copy = :old",
                     call: "Tool.send(:alias_method, :copy, :work)\nTool.send(:module_function, :work)")

    %w[Tool.work Tool#copy].each do |name|
      expect(report.graph.definitions_for(name).length).to eq(2)
      expect(finding(report, name).blockers).to include(have_attributes(kind: :duplicate_definition))
    end
  end

  it 'distinguishes reflected class method visibility from instance method visibility' do
    report = analyze("def work = :ok\n  def self.work = :ok", call: 'Tool.send(:public_class_method, :work)')

    expect(finding(report)).to be_actionable
    expect(finding(report, 'Tool.work')).not_to be_actionable
  end

  ['Tool.send(:alias_method, :copy, name)', 'Tool.alias_method(:copy, name)',
   'Tool.__send__(:alias_method, :copy, :work)'].each do |operation|
    it "follows the body invoked through #{operation}" do
      report = analyze("def work = helper\n  private def helper = :ok\n  def self.helper = :unused", call: <<~RUBY)
        name = :work
        #{operation}
        class Job
          include Tool
        end
        Job.new.copy
      RUBY

      expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Tool#helper').graph_id)
      expect(finding(report, 'Tool.helper')).to be_actionable
    end
  end

  ['Tool.send(:module_function, :work)', 'name = :work; Tool.send(:module_function, name)',
   'module Tool; name = :work; module_function name; end'].each do |operation|
    it "switches the body receiver for #{operation}" do
      report = analyze("def work = helper\n  private def helper = :unused\n  def self.helper = :ok",
                       call: "#{operation}\nTool.work")

      expect(report.reachability.runtime_paths).to have_key(report.graph.nodes.fetch('Tool.helper').graph_id)
      expect(finding(report, 'Tool#helper')).to be_actionable
    end
  end
end

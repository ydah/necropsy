# frozen_string_literal: true

RSpec.describe 'Conversions through wrapped super results' do
  {
    'invoked arrow lambda' => ['-> { super(value) }.call', 'A'],
    'invoked Kernel lambda' => ['lambda { super(value) }.call', 'A'],
    'stored Kernel lambda' => ['fn = lambda { super(value) }; fn.call', 'A'],
    'parameter of a stored Kernel lambda' => ['fn = lambda { |arg| super(arg) }; fn.call(value)', 'A'],
    'reassigned capture' => ['fn = lambda { super(value) }; value = B.new; fn.call', 'B'],
    'argument to an identity method' => ['result = super(value); Wrapper.identity(result)', 'A'],
    'discarded identity result' => ['Wrapper.identity(super(value)); B.new', 'B'],
    'uncalled Kernel lambda' => ['lambda { super(value) }; B.new', 'B'],
    'overridden lambda' => ['lambda { super(value) }.call || B.new', 'B', 'class << self; def lambda = -> { nil }; end']
  }.each do |description, (body, used, override)|
    it "retains only the conversions used through #{description}" do
      files = {
        'lib/factory.rb' => <<~RUBY,
          class A
            private def to_s = 'A'
            private def to_proc = ->(item) { item }
            private def to_ary = [1]
            private def to_hash = {}
          end
          class B
            private def to_s = 'B'
            private def to_proc = ->(item) { item }
            private def to_ary = [1]
            private def to_hash = {}
          end
          class Base
            def self.new(value) = value
          end
          class Parent < Base
            def self.new(...) = super(...)
          end
          class Child < Parent
            #{override}
            def self.new(value)
              #{body}
            end
          end
          class Wrapper
            def self.identity(value) = value
            def self.owner = Child
          end
        RUBY
        'bin/run.rb' => <<~RUBY,
          require_relative '../lib/factory'
          value = Wrapper.owner.new(A.new)
          String(value)
          [1].map(&value)
          Array(value)
          Hash(value)
        RUBY
        '.necropsy.yml' => "cache:\n  enabled: true\n"
      }
      with_project(files: files) do |root|
        %i[miss hit].each do |status|
          report = Necropsy.analyze(root: root)
          expect_valid_analysis(report)
          expect(report.project.scan_cache_status).to eq(status)
          candidates = report.actionable_candidates.map { |finding| finding.node.symbol_id }.grep(/\A[AB]#to_/)
          unused = used == 'A' ? 'B' : 'A'
          expect(candidates).to contain_exactly(*%w[to_s to_proc to_ary to_hash].map { |name| "#{unused}##{name}" })
        end
      end
    end
  end
end

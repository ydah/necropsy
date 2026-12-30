# frozen_string_literal: true

RSpec.describe Necropsy::Guardrail::Diff do
  it 'keeps project-relative paths intact across whitespace, non-ASCII names and newlines' do
    status = instance_double(Process::Status, success?: true)
    paths = ['app/model.rb', ' lib/価格.rb', "spec/multi\nline_spec.rb", 'trailing.rb ']
    allow(Open3).to receive(:capture3).and_return(["#{paths.join("\0")}\0", '', status])

    expect(described_class.changed_files(root: '/repo', diff_base: 'origin/main')).to eq(paths.to_set)
    expect(Open3).to have_received(:capture3).with(
      'git',
      '-C',
      '/repo',
      'diff',
      '--relative',
      '--name-only',
      '-z',
      'origin/main...HEAD'
    )
  end

  it 'raises a domain error when git diff fails' do
    status = instance_double(Process::Status, success?: false)
    allow(Open3).to receive(:capture3).and_return(['', 'fatal: bad revision', status])

    expect do
      described_class.changed_files(root: '/repo', diff_base: 'main')
    end.to raise_error(Necropsy::Error, /bad revision/)
  end
end

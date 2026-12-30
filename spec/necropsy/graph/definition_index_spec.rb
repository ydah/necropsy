# frozen_string_literal: true

RSpec.describe Necropsy::DefinitionIndex do
  def physical_definition(definition_id, file:, line:)
    node(
      'Sample#run',
      symbol_id: 'Sample#run',
      definition_id: definition_id,
      body_digest: 'body-digest', ordinal: line, file: file, line: line
    )
  end

  it 'supports exact physical and unique logical lookup' do
    definition = physical_definition('def:v1:one', file: 'lib/sample.rb', line: 1)
    index = described_class.new([definition])

    expect(index.exact(definition.definition_id)).to eq(definition)
    expect(index.lookup(definition.definition_id)).to have_attributes(status: :exact, node: definition)
    expect(index.lookup(definition.symbol_id)).to have_attributes(status: :unique, node: definition)
    expect(index[definition.symbol_id]).to eq(definition)
    expect(index.lookup('Missing#run')).to be_missing
  end

  it 'returns every physical definition without silently resolving ambiguity' do
    second = physical_definition('def:v1:second', file: 'lib/second.rb', line: 2)
    first = physical_definition('def:v1:first', file: 'lib/first.rb', line: 1)
    index = described_class.new([second, first])

    lookup = index.lookup('Sample#run')

    expect(lookup).to be_ambiguous
    expect(lookup.definitions).to eq([first, second])
    expect(index.definitions_for('Sample#run')).to eq([first, second])
    expect { index['Sample#run'] }.to raise_error(
      described_class::AmbiguousDefinitionError,
      /matches 2 physical definitions/
    )
  end

  it 'keeps empty and unique definition snapshots frozen when more definitions are added' do
    first = physical_definition('def:v1:first', file: 'lib/first.rb', line: 1)
    second = physical_definition('def:v1:second', file: 'lib/second.rb', line: 2)
    index = described_class.new

    missing = index.definitions_for('Sample#run')
    index.add(second)
    unique = index.definitions_for('Sample#run')
    index.add(first)

    expect(missing).to be_frozen.and be_empty
    expect(unique).to be_frozen.and eq([second])
    expect(index.definitions_for('Sample#run')).to be_frozen.and eq([first, second])
  end

  it 'resolves frozen logical and physical matches after adding a second definition' do
    older = physical_definition('def:v1:older', file: 'lib/older.rb', line: 2)
    newer = physical_definition('def:v1:newer', file: 'lib/newer.rb', line: 1)
    index = described_class.new([older])

    initial = index.resolve('Sample#run')
    index.add(newer)

    expect(initial).to be_frozen.and eq([older])
    expect(index.resolve('Sample#run')).to be_frozen.and eq([newer, older])
    expect(index.resolve(older.graph_id)).to be_frozen.and eq([older])
    expect(index.resolve('Missing#run')).to be_frozen.and be_empty
  end

  it 'orders ambiguous definitions by their current source locations' do
    first = physical_definition('def:v1:first', file: String.new('lib/first.rb'), line: 1)
    second = physical_definition('def:v1:second', file: 'lib/second.rb', line: 2)
    index = described_class.new([first, second])

    expect(index.definitions_for('Sample#run')).to eq([first, second])
    first.file.replace('lib/third.rb')
    expect(index.definitions_for('Sample#run')).to eq([second, first])
  end

  it 'enumerates definitions deterministically regardless of insertion order' do
    first = physical_definition('def:v1:first', file: 'lib/first.rb', line: 1)
    second = physical_definition('def:v1:second', file: 'lib/second.rb', line: 2)
    forward = described_class.new([first, second])
    reverse = described_class.new([second, first])

    expect(reverse.values).to eq(forward.values)
    expect(reverse.keys).to eq(forward.keys)
    expect(reverse.each.to_a).to eq(forward.each.to_a)
  end

  it 'keeps legacy nodes addressable by their logical id' do
    legacy = node('Sample#run')
    index = described_class.new([legacy])

    expect(index['Sample#run']).to eq(legacy)
    expect(index.fetch('Missing#run', :fallback)).to eq(:fallback)
    expect(index.fetch('Missing#run') { |identifier| identifier }).to eq('Missing#run')
  end

  it 'does not let a legacy graph key shadow a physical definition with the same logical id' do
    legacy = node('Sample#run', file: 'lib/legacy.rb')
    physical = physical_definition('def:v1:physical', file: 'lib/physical.rb', line: 2)
    index = described_class.new([legacy, physical])

    expect(index.lookup('Sample#run')).to have_attributes(
      status: :ambiguous,
      definitions: contain_exactly(legacy, physical)
    )
    expect { index['Sample#run'] }.to raise_error(described_class::AmbiguousDefinitionError)
    expect(index.lookup('def:v1:physical')).to have_attributes(status: :exact, node: physical)
  end
end

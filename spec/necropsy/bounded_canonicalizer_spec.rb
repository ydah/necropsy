# frozen_string_literal: true

RSpec.describe Necropsy::BoundedCanonicalizer do
  it 'canonicalizes typed hash keys independently of insertion order' do
    forward = { a: 1, 'a' => 2 }
    reverse = { 'a' => 2, a: 1 }

    expect(described_class.dump(reverse)).to eq(described_class.dump(forward))
    expect(described_class.dump(forward)).not_to eq(described_class.dump({ 'a' => 2 }))
  end

  it 'handles invalid bytes without replacing or merging them' do
    first = described_class.dump("\xFF".b)
    second = described_class.dump("\xFE".b)

    expect(first).not_to eq(second)
    expect(first).to include('ASCII-8BIT', 'ff')
  end

  it 'normalizes equivalent valid strings across serialization encodings' do
    utf8 = 'plain'.encode(Encoding::UTF_8)
    ascii = 'plain'.encode(Encoding::US_ASCII)
    latin1 = "\xE9".dup.force_encoding(Encoding::ISO_8859_1)

    expect(described_class.dump(ascii)).to eq(described_class.dump(utf8))
    expect(described_class.dump(latin1)).to eq(described_class.dump('é'))
  end

  it 'preserves the canonical bytes and encoding of a mixed payload' do
    latin1 = "\xE9".dup.force_encoding(Encoding::ISO_8859_1)
    invalid_utf8 = "\xFF".dup.force_encoding(Encoding::UTF_8)
    payload = [{ a: 1, 'a' => latin1 }, "\xFF".b, invalid_utf8, "a\n", -0.0, true, nil]
    expected = '["array",[["hash",[[["string",["UTF-8","61"]],["string",["UTF-8","c3a9"]]],' \
               '[["symbol",["UTF-8","61"]],["integer","1"]]]],["string",["ASCII-8BIT","ff"]],' \
               '["string",["UTF-8","ff"]],["string",["UTF-8","610a"]],["float","-0.0"],["boolean",true],["nil"]]]'

    result = described_class.dump(payload)

    expect(result).to eq(expected)
    expect(result.encoding).to eq(Encoding::BINARY)
  end

  it 'rejects cycles, unsupported values, and configured limits with typed errors' do
    cyclic = []
    cyclic << cyclic

    expect { described_class.dump(cyclic) }.to raise_error(described_class::CycleError)
    expect { described_class.dump(Object.new) }.to raise_error(described_class::UnsupportedTypeError)
    expect do
      described_class.dump([[[1]]], max_depth: 2)
    end.to raise_error(described_class::LimitError, /depth/)
    expect do
      described_class.dump(%w[a b c], max_items: 2)
    end.to raise_error(described_class::LimitError, /item count/)
  end

  it 'canonicalizes payloads deeper than the Ruby stack when the depth limit permits it' do
    depth = 12_000
    nested = :leaf
    depth.times { nested = [nested] }
    expected = %(#{'["array",[' * depth}["symbol",["UTF-8","6c656166"]]#{']]' * depth})

    expect(described_class.dump(nested, max_depth: depth)).to eq(expected)
  end

  it 'distinguishes nested records that expose the same object_id field' do
    fields = Module.new { attr_reader :object_id }
    record = Class.new(Hash) { include fields }
    parent = record.new
    parent[:child] = record.new.merge(id: 42)

    expect(described_class.validate!(parent)).to be_nil
    expect(described_class.dump(parent)).to include('["integer","42"]')
    parent[:child][:parent] = parent
    expect { described_class.validate!(parent) }.to raise_error(described_class::CycleError)
  end

  it 'counts both the encoded hash pairs and their copies in the output toward the byte budget' do
    payload = { 'a' => nil, nil => true }
    first_pair = '[["nil"],["boolean",true]]'
    second_pair = '[["string",["UTF-8","61"]],["nil"]]'
    expected = %(["hash",[#{first_pair},#{second_pair}]])
    work_bytes = expected.bytesize + first_pair.bytesize + second_pair.bytesize

    expect(described_class.dump(payload, max_total_bytes: work_bytes)).to eq(expected)
    expect(described_class.validate!(payload, max_total_bytes: work_bytes)).to be_nil
    expect do
      described_class.dump(payload, max_total_bytes: work_bytes - 1)
    end.to raise_error(described_class::LimitError, /maximum size/)
    expect do
      described_class.validate!(payload, max_total_bytes: work_bytes - 1)
    end.to raise_error(described_class::LimitError, /maximum size/)
  end

  it 'uses the iterator returned by an overridden each_pair method' do
    payload = { ignored: true }
    def payload.method
      'POST'
    end

    def payload.each_pair
      [[nil, false]].each
    end

    expect(described_class.dump(payload)).to eq('["hash",[[["nil"],["boolean",false]]]]')
  end

  it 'enforces an aggregate work budget before visiting later hash entries' do
    payload = { 'first' => 'a' * 20, 'second' => 'b' * 20, 'sentinel' => Object.new }

    expect do
      described_class.dump(payload, max_total_bytes: 100)
    end.to raise_error(described_class::LimitError, /maximum size/)
  end

  it 'checks item and depth limits after reusing keys' do
    warmup = { 'id' => nil }
    payload = { 'id' => { 'id' => true }, 'kind' => nil }
    [{ max_items: 6 }, { max_depth: 1 }].each do |limits|
      encoder = described_class.new(**limits)
      3.times { expect(encoder.dump(warmup)).to eq(described_class.dump(warmup)) }
      expect { encoder.dump(payload) }.to raise_error(described_class::LimitError)
      expect(encoder.dump(warmup)).to eq(described_class.dump(warmup))
    end
  end

  it 'charges the full key prefix again on a warm encoder' do
    payload = { 'id' => true }
    pair = '[["string",["UTF-8","6964"]],["boolean",true]]'
    limit = described_class.dump(payload).bytesize + pair.bytesize - 1
    encoder = described_class.new(max_total_bytes: limit)
    3.times { encoder.dump({ 'id' => nil }) }
    expect { encoder.dump(payload) }.to raise_error(described_class::LimitError, /maximum size/)
  end

  it 'rechecks mutable keys and user-defined conversions on reused encoders' do
    mutable = String.new('id')
    special = String.new('id')
    bytes = %w[61 62 63]
    special.define_singleton_method(:unpack1) { |_format| bytes.shift }
    special.freeze
    payload = {}.compare_by_identity
    payload[mutable] = payload[special] = true
    encoder = described_class.new
    %w[61 62 63].each do |hex|
      mutable << 'x'
      expect(encoder.dump(payload)).to include(mutable.unpack1('H*'), %(["UTF-8","#{hex}"]))
    end
  end

  describe '.validate!' do
    it 'counts strings, symbols and binary values at their exact encoded boundary' do
      values = ['plain', :plain, :名前, 'あ', "\xFE".b, "\xFE".dup.force_encoding(Encoding::UTF_8), -12, 2**96, false, true]
      bytes = described_class.dump(values).bytesize

      expect(described_class.validate!(values, max_total_bytes: bytes)).to be_nil
      expect { described_class.validate!(values, max_total_bytes: bytes - 1) }.to raise_error(described_class::LimitError)
    end

    it 'honors custom string conversion when checking byte limits' do
      value = String.new('a')
      def value.unpack1(_format) = 'ab' * 30

      expect { described_class.dump(value, max_total_bytes: 32) }.to raise_error(described_class::LimitError)
      expect { described_class.validate!(value, max_total_bytes: 32) }.to raise_error(described_class::LimitError)
    end

    it 'charges nested hash copies and the transcoded string at the same byte boundary as dump' do
      latin1 = "\xE9".dup.force_encoding(Encoding::ISO_8859_1)
      payload = { nil => { true => latin1 } }
      inner_pair = '[["boolean",true],["string",["UTF-8","c3a9"]]]'
      outer_pair = %([["nil"],["hash",[#{inner_pair}]]])
      encoded = %(["hash",[#{outer_pair}]])
      work_bytes = encoded.bytesize + outer_pair.bytesize + inner_pair.bytesize

      expect(described_class.dump(payload, max_total_bytes: work_bytes)).to eq(encoded)
      expect(described_class.validate!(payload, max_total_bytes: work_bytes)).to be_nil
      expect do
        described_class.validate!(payload, max_total_bytes: work_bytes - 1)
      end.to raise_error(described_class::LimitError, /maximum size/)
    end

    it 'counts empty nested hashes and both pairs yielded by a deep custom iterator' do
      value = {}
      def value.each_pair
        [[nil, {}], [true, nil]].each
      end

      depth = 300
      payload = depth.times.reduce(value) { |entry, _| [entry] }
      first_pair = '[["nil"],["hash",[]]]'
      second_pair = '[["boolean",true],["nil"]]'
      hash = %(["hash",[#{first_pair},#{second_pair}]])
      bytes = (depth * '["array",[]]'.bytesize) + hash.bytesize + first_pair.bytesize + second_pair.bytesize

      expect(described_class.validate!(payload, max_depth: depth + 2, max_total_bytes: bytes)).to be_nil
      expect do
        described_class.validate!(payload, max_depth: depth + 2, max_total_bytes: bytes - 1)
      end.to raise_error(described_class::LimitError)
    end

    it 'enforces the byte budget before visiting a later pair from a custom iterator' do
      payload = {}
      def payload.each_pair
        [[nil, 'a' * 20], [nil, Object.new]].each
      end

      expect do
        described_class.validate!(payload, max_total_bytes: 40)
      end.to raise_error(described_class::LimitError, /maximum size/)
    end
  end
end

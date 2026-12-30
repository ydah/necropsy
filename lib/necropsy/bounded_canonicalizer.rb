# frozen_string_literal: true

require 'json'

module Necropsy
  class BoundedCanonicalizer
    MAX_DEPTH = 256
    MAX_ITEMS = 1_000_000
    MAX_STRING_BYTES = 64 * 1024 * 1024
    MAX_TOTAL_BYTES = 256 * 1024 * 1024
    RECURSIVE_DEPTH = 64
    HASH_OPEN = '["hash",['
    HASH_CLOSE = ']]'
    HASH_WRAPPER_BYTES = HASH_OPEN.bytesize + HASH_CLOSE.bytesize
    private_constant :RECURSIVE_DEPTH, :HASH_OPEN, :HASH_CLOSE, :HASH_WRAPPER_BYTES

    class Error < StandardError; end
    class CycleError < Error; end
    class LimitError < Error; end
    class UnsupportedTypeError < Error; end

    def self.dump(value, **limits)
      new(**limits).dump(value)
    end

    def self.validate!(value, **limits)
      Validator.new(**limits).dump(value)
      nil
    end

    def initialize(max_depth: MAX_DEPTH, max_items: MAX_ITEMS, max_string_bytes: MAX_STRING_BYTES,
                   max_total_bytes: MAX_TOTAL_BYTES)
      @max_depth = positive_limit(max_depth, :max_depth)
      @max_items = positive_limit(max_items, :max_items)
      @max_string_bytes = positive_limit(max_string_bytes, :max_string_bytes)
      @max_total_bytes = positive_limit(max_total_bytes, :max_total_bytes)
    end

    # Kept for callers that need the canonical Ruby representation rather than bytes.
    def call(value)
      JSON.parse(dump(value), max_nesting: false)
    end

    def dump(value)
      reset_state
      output = new_output
      process_value(nil, value, 0, output)
      output
    rescue JSON::GeneratorError => e
      raise Error, "Could not encode canonical payload: #{e.message}"
    rescue SystemStackError => e
      raise CycleError, "Could not canonicalize payload: #{e.message}"
    end

    private

    def reset_state
      if @active_containers && !@key_prefixes
        @key_prefixes = {}.compare_by_identity
        @prefix_budget = 64
      end
      @active_containers = {}.compare_by_identity
      @items = 0
      @written_bytes = 0
    end

    def process(stack)
      until stack.empty?
        action, *arguments = stack.pop
        send(action, stack, *arguments)
      end
    end

    def process_value(stack, value, depth, output)
      return process([[:process_value, value, depth, output]]) if depth == RECURSIVE_DEPTH && !stack

      @items += 1
      raise LimitError, "Canonical payload exceeds maximum item count #{@max_items}" if @items > @max_items
      raise LimitError, "Canonical payload exceeds maximum depth #{@max_depth}" if depth > @max_depth

      case value
      when Hash then start_hash(stack, value, depth, output)
      when Array then start_array(stack, value, depth, output)
      when Symbol then append_string(output, 'symbol', value.name)
      when String then append_string(output, 'string', value)
      when Integer then append(output, %(["integer","#{value}"]))
      when Float then append(output, %(["float",#{json_string(canonical_float(value))}]))
      when true then append(output, '["boolean",true]')
      when false then append(output, '["boolean",false]')
      when nil then append(output, '["nil"]')
      else start_object(stack, value, depth, output)
      end
    end

    def start_array(stack, value, depth, output)
      enter_container!(value)
      append(output, '["array",[')
      if stack
        stack << [:process_array_next, value, 0, depth, output]
        return
      end

      index = 0
      while index < value.length
        append(output, ',') if index.positive?
        process_value(nil, value.fetch(index), depth + 1, output)
        index += 1
      end
      append(output, ']]')
      leave_container(value)
    end

    def process_array_next(stack, value, index, depth, output)
      if index >= value.length
        append(output, ']]')
        leave_container(value)
        return
      end

      append(output, ',') if index.positive?
      stack << [:process_array_next, value, index + 1, depth, output]
      stack << [:process_value, value.fetch(index), depth + 1, output]
    end

    def start_hash(stack, value, depth, output)
      enter_container!(value)
      if stack
        stack << [:process_hash_next, value, value.each_pair, [], depth, output]
        return
      end

      @object_method ||= Kernel.instance_method(:method)
      each_pair = @object_method.bind_call(value, :each_pair)
      return process([[:process_hash_next, value, value.each_pair, [], depth, output]]) if each_pair.owner != Hash || each_pair.source_location

      pairs = []
      each_pair.call do |key, item|
        if (prefix = @key_prefixes&.[](key)) && depth < @max_depth && @items < @max_items
          @items += 1
          @written_bytes += prefix.bytesize
          raise_byte_limit! if @written_bytes > @max_total_bytes

          pair = prefix.dup
        else
          pair = new_output
          append(pair, '[')
          process_value(nil, key, depth + 1, pair)
          append(pair, ',')
          remember_prefix(key, pair) if @prefix_budget
        end
        process_value(nil, item, depth + 1, pair)
        append(pair, ']')
        pairs << pair
      end
      finish_hash(value, pairs, output)
    end

    def remember_prefix(key, pair)
      @prefix_budget -= 1
      @prefix_budget = nil if @prefix_budget.zero?
      return unless pair && pair.bytesize <= 256

      case key
      when String
        # Only an interned plain string can match the identity of this copy.
        @key_prefixes[key] = pair.dup if (-String.new(key)).equal?(key)
      end
    end

    def process_hash_next(stack, value, iterator, pairs, depth, output)
      key, item = iterator.next
      pair = new_output
      append(pair, '[')
      stack << [:process_hash_pair_complete, value, iterator, pairs, depth, output, pair]
      stack << [:process_raw, pair, ']']
      stack << [:process_value, item, depth + 1, pair]
      stack << [:process_raw, pair, ',']
      stack << [:process_value, key, depth + 1, pair]
    rescue StopIteration
      finish_hash(value, pairs, output)
    end

    def finish_hash(value, pairs, output)
      append(output, HASH_OPEN)
      append_pairs(output, pairs)
      append(output, HASH_CLOSE)
      leave_container(value)
    end

    def append_pairs(output, pairs)
      separator = ''
      pairs.sort!.each do |pair|
        @written_bytes += separator.bytesize + pair.bytesize
        raise_byte_limit! if @written_bytes > @max_total_bytes

        output << separator << pair
        separator = ','
      end
    end

    def process_hash_pair_complete(stack, value, iterator, pairs, depth, output, pair)
      pairs << pair
      stack << [:process_hash_next, value, iterator, pairs, depth, output]
    end

    def start_object(stack, value, depth, output)
      converted = convert_object(value, output)
      if stack
        stack << [:process_object_complete, value, output]
        stack << [:process_value, converted, depth + 1, output]
      else
        process_value(nil, converted, depth + 1, output)
        process_object_complete(nil, value, output)
      end
    end

    def convert_object(value, output)
      raise UnsupportedTypeError, "Unsupported canonical payload type: #{value.class}" unless value.respond_to?(:to_h)

      enter_container!(value)
      converted = value.to_h
      append(output, %(["object",#{json_string(value.class.name.to_s)},))
      converted
    rescue Error
      raise
    rescue StandardError => e
      leave_container(value)
      raise UnsupportedTypeError, "Could not convert #{value.class} to a canonical payload: #{e.class}"
    end

    def process_object_complete(_stack, value, output)
      append(output, ']')
      leave_container(value)
    end

    def process_raw(_stack, output, bytes)
      append(output, bytes)
    end

    def append_string(output, type, value)
      check_scalar_size!(value)
      normalized = value.encoding == Encoding::UTF_8 ? value : value.encode(Encoding::UTF_8)
      append(output, %(["#{type}",["UTF-8","#{normalized.unpack1('H*')}"]]))
    rescue EncodingError
      append(output, %(["#{type}",[#{json_string(value.encoding.name)},"#{value.unpack1('H*')}"]]))
    end

    def canonical_float(value)
      raise UnsupportedTypeError, 'Canonical payload contains a non-finite float' unless value.finite?

      value.to_s
    end

    def json_string(value)
      JSON.generate(value)
    end

    def append(output, bytes)
      @written_bytes += bytes.bytesize
      raise_byte_limit! if @written_bytes > @max_total_bytes

      output << (bytes.ascii_only? ? bytes : bytes.b)
    end

    def raise_byte_limit!
      raise LimitError, "Canonical payload exceeds maximum size #{@max_total_bytes}"
    end

    def enter_container!(value)
      raise CycleError, "Canonical payload contains a cycle at #{value.class}" if @active_containers.key?(value)

      @active_containers[value] = true
    end

    def leave_container(value)
      @active_containers.delete(value)
    end

    def check_scalar_size!(value)
      return if value.bytesize <= @max_string_bytes

      raise LimitError, "Canonical string exceeds maximum size #{@max_string_bytes}"
    end

    def positive_limit(value, name)
      value = Integer(value)
      raise ArgumentError, "#{name} must be positive" unless value.positive?

      value
    end

    def new_output
      ''.b
    end

    class Validator < self
      private

      def reset_state
        super
        @copied_bytes = 0
        @hash_byte_starts = []
      end

      def start_hash(stack, value, depth, output)
        @hash_byte_starts << (@written_bytes - @copied_bytes)
        super
      end

      def new_output
        nil
      end

      def finish_hash(value, pairs, _output)
        # Subtract nested pair copies to count only the bytes encoded in this hash's pairs.
        pair_bytes = @written_bytes - @copied_bytes - @hash_byte_starts.pop
        @copied_bytes += pair_bytes
        @written_bytes += HASH_WRAPPER_BYTES + pair_bytes + (pairs.empty? ? 0 : pairs.length - 1)
        raise_byte_limit! if @written_bytes > @max_total_bytes

        leave_container(value)
      end

      def append_string(_output, type, value)
        return super unless value.instance_of?(String) && value.singleton_methods.empty?
        return super unless value.encoding == Encoding::UTF_8 || (value.encoding == Encoding::US_ASCII && value.ascii_only?)

        check_scalar_size!(value)
        @written_bytes += '["",["UTF-8",""]]'.bytesize + type.bytesize + (2 * value.bytesize)
        raise_byte_limit! if @written_bytes > @max_total_bytes
      end

      def append(_output, bytes)
        @written_bytes += bytes.bytesize
        raise_byte_limit! if @written_bytes > @max_total_bytes
      end
    end
    private_constant :Validator
  end
end

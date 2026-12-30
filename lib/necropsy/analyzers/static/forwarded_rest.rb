# frozen_string_literal: true

module Necropsy
  module Analyzers
    module Static
      class ForwardedRest
        attr_reader :size

        def initialize(rest, size)
          @rest = rest
          @original_size = @size = size
          @first = 0
          return unless rest['writes']

          @values = {}
          rest.fetch('writes').each { |change| apply(change) }
        end

        def input(index, from_end:)
          position = @first + index
          return @values[position] if @values&.key?(position)
          return unless position >= 0 && position < @original_size

          offset = from_end ? -@original_size - @rest.fetch('trailing') : @rest.fetch('leading')
          { 'position' => offset + position }
        end

        private

        def apply(change)
          if (values = change['replace'])
            @values.clear
            @original_size = @size = @first = 0
            append(values)
          elsif change.key?('store')
            index = change.fetch('store')
            index += @size if index.negative?
            return if index.negative?

            @size = [@size, index + 1].max
            @values[@first + index] = change['value']
          else
            if (values = change['prepend'])
              @first -= values.length
              @size += values.length
              values.each_with_index { |value, index| @values[@first + index] = value }
            end
            append(change['append']) if change['append']
          end
        end

        def append(values)
          values.each do |value|
            @values[@first + @size] = value
            @size += 1
          end
        end
      end
    end
  end
end

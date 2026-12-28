# frozen_string_literal: true

require_relative "../road"

class Road
  # Opt-in conversion of scalar values from an explicit parameter hash.
  class TypedParams
    DECIMAL = /\A([+-]?)0*([0-9]{1,18})\z/

    class Invalid < ArgumentError
      attr_reader :field

      def initialize(field)
        @field = field
        super("invalid parameter: #{field}")
      end
    end

    def initialize(params) = @params = params

    def integer(name, default: nil, min: nil, max: nil)
      return default unless @params.key?(name)

      value = @params[name]
      match = DECIMAL.match(value.b) if value.is_a?(String)
      raise Invalid.new(name) unless match

      number = match[2].to_i
      number = -number if match[1] == "-"
      raise Invalid.new(name) if (min && number < min) || (max && number > max)

      number
    end

    def boolean(name, default: nil)
      return default unless @params.key?(name)

      value = @params[name]
      raise Invalid.new(name) unless value.is_a?(String)

      return true if value == "true" || value == "1"
      return false if value == "false" || value == "0"

      raise Invalid.new(name)
    end
  end
end

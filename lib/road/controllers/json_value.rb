require "json"

class Road
  module Controllers
    # What render json: sends. A record is its to_api, which a generated model has: without one it
    # raises, so that a password's digest is never sent by accident. A String is JSON already, as
    # in Rails.
    module JsonValue
      def self.text(value) = value.is_a?(String) ? value : JSON.generate(plain(value))

      def self.plain(value)
        case value
        when nil, true, false, String, Integer, Float then value
        when Hash then value.to_h { |key, item| [key.to_s, plain(item)] }
        when Array then value.map { |item| plain(item) }
        when Symbol then value.to_s
        when Time then value.getutc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
        else object(value)
        end
      end

      # :reek:ManualDispatch -- an app's class says how it is sent by having to_api.
      def self.object(value)
        return plain(value.to_api) if value.respond_to?(:to_api)
        return plain(value.to_h) if value.is_a?(Struct) || value.is_a?(Data)
        return value.iso8601 if value.respond_to?(:iso8601)
        return value.to_s if value.is_a?(Numeric)

        raise ArgumentError, "render json: cannot send a #{value.class}: give it a method to_api that returns a Hash of what to send"
      end
    end
  end
end

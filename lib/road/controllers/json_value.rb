require "json"

class Road
  module Controllers
    # What render json: sends. A record is its to_api, which a generated model has, or else all
    # its columns. A String is JSON already, as in Rails.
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

      # :reek:ManualDispatch -- an app's class says how it is sent by having one of these methods.
      def self.object(value)
        return plain(value.to_api) if value.respond_to?(:to_api)
        return plain(value.to_h) if value.respond_to?(:to_h)

        value.to_s
      end
    end
  end
end

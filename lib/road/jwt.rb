# frozen_string_literal: true

# JSON Web Tokens signed with HS256 (RFC 7519): what apps sharing one sign-in pass around.
#
#   require "road/jwt"
#
#   token = Road::JWT.encode({"sub" => "olena", "exp" => Time.now.to_i + 3600}, secret)
#   Road::JWT.decode(token, secret)     # => {"sub" => "olena", "exp" => ...}
#
# decode raises Road::JWT::Error unless the token is HS256, signed with secret and inside its
# exp and nbf, when it has them. Every other claim is the app's to check. A token naming
# another algorithm ("none" included) is refused before its signature is looked at.
#
# In a route or filter, bearer_token is the token the request carries, or nil.
require "json"
require "openssl"
require_relative "secure"

class Road
  BEARER = /\Abearer +(\S+)\s*\z/i

  # The token in "Authorization: Bearer <token>", or nil when the header is missing or has
  # another scheme. The scheme's case does not matter (RFC 9110).
  def self.bearer_token = header("authorization").to_s[BEARER, 1]

  module JWT
    class Error < StandardError
    end

    HEADER = "{\"alg\":\"HS256\",\"typ\":\"JWT\"}"

    def self.encode(payload, secret)
      signed = "#{Road.base64url(HEADER)}.#{Road.base64url(JSON.generate(payload))}"
      "#{signed}.#{Road.base64url(sign(signed, secret))}"
    end

    # now is in seconds, for tests.
    def self.decode(token, secret, now: Time.now.to_i)
      parts = token.to_s.split(".", -1)
      raise Error, "not a JWT" unless parts.size == 3
      raise Error, "unexpected alg" unless object(parts[0])["alg"] == "HS256"

      signature = Road.unbase64url(parts[2])
      expected = sign("#{parts[0]}.#{parts[1]}", secret)
      raise Error, "bad signature" unless signature && Road.secure_compare(signature, expected)

      payload = object(parts[1])
      raise Error, "expired" if payload.key?("exp") && seconds(payload["exp"]) <= now
      raise Error, "not valid yet" if payload.key?("nbf") && seconds(payload["nbf"]) > now

      payload
    end

    def self.sign(text, secret)
      raise ArgumentError, "a JWT needs a secret" if secret.to_s.empty?

      OpenSSL::HMAC.digest("SHA256", secret, text)
    end

    def self.seconds(value)
      case value
      when Integer then value
      when Float then value.to_i
      else raise Error, "exp and nbf must be numbers"
      end
    end

    # The JSON object a base64url segment holds.
    def self.object(segment)
      text = Road.unbase64url(segment)
      value = text ? JSON.parse(text.force_encoding(Encoding::UTF_8)) : nil
      raise Error, "malformed JWT" unless value.is_a?(Hash)

      value
    rescue JSON::ParserError
      raise Error, "malformed JWT"
    end
  end
end

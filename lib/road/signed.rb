# frozen_string_literal: true

# Purpose-scoped HMAC-SHA256 signed values with optional expiry.
#
#   require "road/signed"
#
#   signer = Road::Signed.new(ENV.fetch("SECRET_KEY_BASE"))
#   token = signer.generate("42", "avatar")
#   signer.verify(token, "avatar")   # => "42"
#   signer.verify(token, "transfer") # => ""
require "openssl"
require_relative "secure"

class Road
  class Signed
    MAX_TOKEN_BYTES = 4096

    def initialize(secret, salt: "road.signed.v1")
      raise ArgumentError, "Road::Signed needs a secret" if secret.to_s.empty?

      @key = OpenSSL::HMAC.digest("SHA256", secret, salt)
    end

    # expires_at is in seconds since the epoch. 0 never expires.
    def generate(value, purpose, expires_at = 0)
      payload = Road.base64url("#{expires_at}:#{value}")
      "#{payload}--#{signature(payload, purpose)}"
    end

    # The signed value, or "" when the token is damaged, expired or for another purpose.
    def verify(token, purpose, now: Time.now.to_i)
      payload, mac = split(token)
      return "" unless Road.secure_compare(mac, signature(payload, purpose))

      expires_at, value = decode64(payload).split(":", 2)
      expires_at.to_i > 0 && expires_at.to_i <= now ? "" : value.to_s
    end

    def signature(payload, purpose) = OpenSSL::HMAC.hexdigest("SHA256", @key, "#{purpose}:#{payload}")

    def split(token)
      payload, _, mac = token.bytesize > MAX_TOKEN_BYTES ? ["", "", ""] : token.partition("--")
      [payload, mac]
    end

    # Standard or URL-safe Base64, padded or not, as UTF-8, or "".
    def decode64(text)
      padded = text.tr("-_", "+/").delete("=")
      (padded + "=" * (-padded.length % 4)).unpack1("m0").to_s.force_encoding(Encoding::UTF_8)
    rescue ArgumentError
      ""
    end
  end
end

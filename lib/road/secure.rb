# frozen_string_literal: true

# Helpers for signed values: a constant-time comparison and base64url. Links no crypto, so
# an app can compare a token without openssl. road/session and road/jwt build on it.
require_relative "../road"

class Road
  # Equal Strings, compared in time that depends on the length only.
  def self.secure_compare(a, b)
    return false unless a.bytesize == b.bytesize

    diff = 0
    i = 0
    n = a.bytesize
    while i < n
      diff |= a.getbyte(i) ^ b.getbyte(i)
      i += 1
    end
    diff == 0
  end

  def self.base64url(bytes) = [bytes].pack("m0").tr("+/", "-_").delete("=")

  def self.unbase64url(str)
    return nil unless str.match?(/\A[A-Za-z0-9_-]*\z/)

    padded = str.tr("-_", "+/")
    padded += "=" * ((4 - padded.length % 4) % 4)
    padded.unpack1("m0")
  rescue ArgumentError
    nil
  end
end

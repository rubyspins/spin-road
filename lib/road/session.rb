# Signed cookie sessions and CSRF protection for Road apps.
#
#   require_relative "../lib/road/session"
#
#   class App < Road
#     sessions secret: ENV.fetch("SESSION_SECRET")   # at least 32 bytes
#     csrf_protection                                # POST/PUT/PATCH/DELETE need the token
#
#     post "/login" do
#       session["user_id"] = user.id.to_s            # another type raises
#       redirect "/"
#     end
#
#     get "/form" do
#       html "<form method=post>#{csrf_tag}...</form>"
#     end
#   end
#
# The session is a Hash of String keys and String values, kept in one cookie as
# base64url(JSON) and an HMAC-SHA256 of it under the secret. Anyone can read it, nobody
# without the secret can change it. Setting a value to nil removes it; saving any other
# key or value that is not a String raises, as it could not be read back. A cookie with a bad signature or a value that is not
# a String reads as an empty session. The cookie is written only when the session
# changed, and not on a 5xx answer. Browsers drop cookies over about 4 KB, so saving a
# bigger session raises (and the request answers 500): keep ids there, not records.
#
# OpenSSL and SecureRandom come from Spinel's own packages natively, which link the
# system libcrypto; this file is separate so apps without sessions link no crypto.
require "json"
require "openssl"
require "securerandom"
require_relative "../road"
require_relative "secure"

class Road
  CSRF_FIELD = "_csrf" # form field, and the session key holding the token
  SAFE_METHODS = ["GET", "HEAD", "OPTIONS"].freeze

  # The JSON both stores keep, holding only what loading a session gives back.
  def self.session_json(session)
    session.delete_if { |_key, value| value.nil? }
    session.each do |key, value|
      next if key.is_a?(String) && value.is_a?(String)
      raise ArgumentError, "session keys must be Strings, not #{key.class}: #{key.inspect}" unless key.is_a?(String)
      raise ArgumentError, "session[#{key.inspect}] must be a String, not #{value.class}: store value.to_s"
    end
    JSON.generate(session)
  end

  class SignedCookies < SessionStore
    LIMIT = 4000 # bytes of cookie value

    def initialize(secret, name, max_age, secure)
      raise ArgumentError, "session secret must be at least 32 bytes" if secret.bytesize < 32
      @secret = secret
      @name = name
      @max_age = max_age
      @secure = secure
    end

    def load_session(ctx)
      raw = ctx.req.cookie(@name)
      data = raw ? decode(raw) : nil
      session = {}
      data&.each { |key, value| session[key] = value if value.is_a?(String) }
      ctx.session_json = JSON.generate(session)
      session
    end

    def save_session(ctx)
      json = Road.session_json(ctx.session)
      return if json == ctx.session_json
      res = ctx.res
      return res.delete_cookie(@name) if ctx.session.empty?
      value = encode(json)
      raise ArgumentError, "session cookie is #{value.bytesize} bytes, over #{LIMIT}" if value.bytesize > LIMIT
      res.set_cookie(@name, value, max_age: @max_age, secure: @secure)
    end

    def encode(json)
      payload = Road.base64url(json)
      "#{payload}.#{sign(payload)}"
    end

    # The Hash a cookie value holds, or nil when it is forged, cut or not JSON.
    def decode(value)
      dot = value.index(".")
      return nil unless dot
      payload = value[0, dot]
      return nil unless Road.secure_compare(value[dot + 1, value.length - dot - 1], sign(payload))
      json = Road.unbase64url(payload)
      return nil unless json
      data = JSON.parse(json)
      data.is_a?(Hash) ? data : nil
    rescue JSON::ParserError
      nil
    end

    private

    def sign(payload) = Road.base64url(OpenSSL::HMAC.digest("SHA256", @secret, payload))
  end

  class << self
    # Turns on signed cookie sessions for this app (and anything mounted in it).
    def sessions(secret:, cookie: "road.session", max_age: nil, secure: false)
      router.store = SignedCookies.new(secret, cookie, max_age, secure)
    end

    # Every POST, PUT, PATCH and DELETE must carry the session's CSRF token, in the
    # _csrf form field or an X-CSRF-Token header, or it answers 403.
    def csrf_protection
      before { verify_csrf! }
    end

    # The session's CSRF token, made on first use.
    def csrf_token
      token = session[CSRF_FIELD]
      return token if token
      session[CSRF_FIELD] = Road.base64url(SecureRandom.random_bytes(32))
    end

    def csrf_tag = %(<input type="hidden" name="#{CSRF_FIELD}" value="#{csrf_token}">)

    def current_csrf_token = CURRENT.store == NO_SESSIONS ? nil : csrf_token

    def verify_csrf!
      return if SAFE_METHODS.include?(request_method)
      expected = session[CSRF_FIELD]
      given = header("x-csrf-token") || params[CSRF_FIELD]
      return if expected && given && Road.secure_compare(given, expected)
      halt 403, "Invalid CSRF token"
    end
  end
end

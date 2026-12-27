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
# non-String key or value raises. Invalid or expired cookies load as an empty session.
# A save writes a cookie when the session changes or opt-in renewal is due. 5xx
# responses skip the save. Saving a cookie larger than 4 KB raises.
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

  class SystemClock
    def now_s = Time.now.to_i
  end

  # A clock that stands still until moved, for tests.
  class ManualClock
    attr_reader :now_s

    def initialize(now_s) = @now_s = now_s

    def advance(seconds)
      @now_s += seconds
      self
    end
  end

  class SignedCookies < SessionStore
    LIMIT = 4000 # bytes of cookie value

    def initialize(secret, name, max_age, secure, renew = nil, clock = SystemClock.new, legacy_cutoff = nil)
      raise ArgumentError, "session secret must be at least 32 bytes" if secret.bytesize < 32
      unless renew.nil?
        unless max_age.is_a?(Integer) && max_age > 0
          raise ArgumentError, "renew requires a positive max_age in seconds"
        end
        unless renew.is_a?(Integer) && renew > 0 && renew < max_age
          raise ArgumentError, "renew must be a positive number of seconds less than max_age"
        end
      end
      unless legacy_cutoff.nil?
        raise ArgumentError, "legacy_cutoff requires renew" if renew.nil?
        unless legacy_cutoff.is_a?(Integer) && legacy_cutoff >= 0
          raise ArgumentError, "legacy_cutoff must be a nonnegative Unix timestamp in seconds"
        end
      end
      @secret = secret
      @name = name
      @max_age = max_age
      @secure = secure
      @renew = renew
      @clock = clock
      @legacy_cutoff = legacy_cutoff
    end

    def load_session(ctx)
      raw = ctx.req.cookie(@name)
      data = if raw
        @renew.nil? ? decode(raw) : decode_cookie(raw, ctx)
      end
      session = {}
      data&.each { |key, value| session[key] = value if value.is_a?(String) }
      ctx.session_json = JSON.generate(session)
      session
    end

    def save_session(ctx)
      json = Road.session_json(ctx.session)
      changed = json != ctx.session_json
      res = ctx.res
      if ctx.session.empty?
        return res.delete_cookie(@name) if changed
        return
      end

      renew = @renew
      if renew.nil?
        return unless changed
      else
        now = @clock.now_s
        issued_at = ctx.session_issued_at
        return unless changed || issued_at < 0 || now - issued_at >= renew
        json = "[#{now},#{now + @max_age},#{json}]"
      end

      value = encode(json)
      raise ArgumentError, "session cookie is #{value.bytesize} bytes, over #{LIMIT}" if value.bytesize > LIMIT
      res.set_cookie(@name, value, max_age: @max_age, secure: @secure)
      res.headers["cache-control"] = "private, no-store" unless renew.nil?
    end

    def encode(json)
      payload = Road.base64url(json)
      "#{payload}.#{sign(payload)}"
    end

    # The Hash a cookie value holds, or nil when it is invalid or expired.
    def decode(value) = decode_cookie(value)

    private

    # Before renewal, the payload was a bare Hash, with no signed lifetime.
    def decode_cookie(value, ctx = nil)
      dot = value.index(".")
      return nil unless dot
      payload = value[0, dot]
      return nil unless Road.secure_compare(value[dot + 1, value.length - dot - 1], sign(payload))
      json = Road.unbase64url(payload)
      return nil unless json
      data = JSON.parse(json)
      if data.is_a?(Hash)
        cutoff = @legacy_cutoff
        return nil if !cutoff.nil? && @clock.now_s >= cutoff
        return data
      end
      return nil unless data.is_a?(Array) && data.length == 3

      issued_at, expires_at, session = data
      return nil unless issued_at.is_a?(Integer) && issued_at >= 0
      return nil unless expires_at.is_a?(Integer) && expires_at > issued_at && @clock.now_s < expires_at
      return nil unless session.is_a?(Hash)
      ctx.session_issued_at = issued_at if ctx
      session
    rescue JSON::ParserError
      nil
    end

    def sign(payload) = Road.base64url(OpenSSL::HMAC.digest("SHA256", @secret, payload))
  end

  class << self
    # Turns on signed cookie sessions for this app (and anything mounted in it).
    # renew and max_age are in seconds. Renewal requires 0 < renew < max_age.
    # legacy_cutoff is the Unix timestamp when Road stops accepting untimed cookies.
    def sessions(secret:, cookie: "road.session", max_age: nil, secure: false, renew: nil,
                 legacy_cutoff: nil, clock: SystemClock.new)
      router.store = SignedCookies.new(secret, cookie, max_age, secure, renew, clock, legacy_cutoff)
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

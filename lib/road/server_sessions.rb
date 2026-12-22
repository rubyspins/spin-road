# Server-side sessions: the cookie holds only an opaque random identifier, and the
# session lives in a backend the app chooses, so it can be logged out, revoked for an
# account and expired on the server. Signed cookie sessions (road/session) stay the
# default; this file is optional, and the SQLite backend (road/sqlite_sessions) is a
# separate file again, so neither links into an app that does not require it.
#
#   require "road/server_sessions"
#   require "road/sqlite_sessions"
#
#   SESSIONS = Road::SQLiteSessions.new("sessions.sqlite3")   # SESSIONS.install once
#
#   class App < Road
#     server_sessions SESSIONS, max_age: 14 * 24 * 3600, secure: true
#     csrf_protection                       # unchanged: the token lives in the session
#
#     post "/login" do
#       user = Users.authenticate(params["email"], params["password"])  # the app's own
#       halt 401, "no" unless user
#       login_session(user.id.to_s)          # a new identifier; the old one stops working
#       redirect "/"
#     end
#
#     post "/logout" do
#       logout_session                       # this session only
#       redirect "/"
#     end
#
#     post "/password" do
#       revoke_sessions(session_account)     # every session of the account, this one too
#     end
#   end
#
# The rules:
#
# - The identifier is 32 random bytes, base64url (43 characters). The backend stores its
#   SHA-256, so a copy of the session table holds no usable cookie.
# - A session is stored on its first change, expires max_age seconds after it was created
#   or logged in to (absolute, not sliding), and the cookie's Max-Age matches.
# - login_session(account) rotates: the old identifier is deleted, a new one is issued
#   with the session's data and the account, and the CSRF token is dropped, so a token
#   planted before login is useless after it. Which account a user is, is the app's
#   business: the store keeps the String it is given.
# - A save updates an existing session; it never creates one under an old identifier.
#   A request that loaded a session which was logged out, revoked or rotated while it ran
#   saves nothing and leaves the cookie alone: a revoked session stays revoked.
# - Clearing the session (session.clear) deletes it, as logout_session does. Deleting
#   the cookie uses the same path and domain as setting it.
# - A backend that fails raises: the request answers 500 (the app's error handler). There
#   is no fallback to an empty or a signed-cookie session.
# - retire: "road.session" deletes a cookie of that name (the old signed session) when a
#   request carrying it touches the session: the migration path from road/session.
# - A signed-out session holding nothing but its CSRF token (any page that renders
#   csrf_tag) is not stored: the token goes in a second cookie, "<cookie>.csrf"
#   (HttpOnly, same attributes), and is checked against the form or header as before.
#   The backend gets a row only when the session holds something else or logs in, and
#   the CSRF cookie is then deleted. So anonymous page views cannot fill the table.
# - Every sweep_every-th session created (100; 0 turns it off) also deletes up to that
#   many expired sessions, so the table does not grow without a cron job. expire(limit)
#   is still there for a job that cleans up on a schedule.
#
# A backend implements these, each taking the SHA-256 hex digest of the identifier and
# times as Integer seconds (the store's clock: clock.now_s, Road::SystemClock by
# default):
#
#   session_read(digest, now)            -> Road::SessionRecord (account, data JSON) or nil
#   session_create(digest, account, data, expires_at, now)
#   session_update(digest, data, now)    -> true, or false when there is no live session
#   session_delete(digest)
#   session_revoke(account)              -> sessions removed
#   session_expire(now, limit)           -> sessions removed (at most limit)
#
# Road::MemorySessions is one for a single process and for tests.
require "digest"
require "json"
require "securerandom"
require_relative "../road"
require_relative "session"

class Road
  class SessionRecord
    attr_reader :account, :data

    def initialize(account, data)
      @account = account
      @data = data
    end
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

  # Sessions in this process's memory: lost on restart, not shared between workers.
  class MemorySessions
    def initialize
      @rows = {}
    end

    def session_read(digest, now)
      row = @rows[digest]
      return nil if row.nil? || row[2].to_i <= now
      SessionRecord.new(row[0].to_s, row[1].to_s)
    end

    def session_create(digest, account, data, expires_at, _now)
      @rows[digest] = [account, data, expires_at]
      nil
    end

    def session_update(digest, data, now)
      row = @rows[digest]
      return false if row.nil? || row[2].to_i <= now
      @rows[digest] = [row[0], data, row[2]]
      true
    end

    def session_delete(digest)
      @rows.delete(digest)
      nil
    end

    def session_revoke(account)
      return 0 if account.empty? # "" is every anonymous session, never an account
      gone = @rows.keys.select { |digest| @rows[digest][0] == account }
      gone.each { |digest| @rows.delete(digest) }
      gone.length
    end

    def session_expire(now, limit)
      gone = @rows.keys.select { |digest| @rows[digest][2].to_i <= now }.first(limit)
      gone.each { |digest| @rows.delete(digest) }
      gone.length
    end
  end

  class ServerSessions < SessionStore
    ID = /\A[A-Za-z0-9_-]{43}\z/
    LIMIT = 65_536 # bytes of session JSON

    attr_reader :backend, :clock

    def initialize(backend, cookie, max_age, secure, domain, path, retire, clock, sweep_every = 100)
      raise ArgumentError, "max_age must be a positive number of seconds" unless max_age.is_a?(Integer) && max_age > 0
      @backend = backend
      @cookie = cookie
      @max_age = max_age
      @secure = secure
      @domain = domain
      @path = path
      @retire = retire
      @clock = clock
      @csrf_cookie = "#{cookie}.csrf"
      @sweep_every = sweep_every
      @created = 0
    end

    def load_session(ctx)
      retire = @retire
      ctx.res.delete_cookie(retire, path: @path, domain: @domain, secure: @secure) if retire && ctx.req.cookie(retire)
      session = {}
      raw = ctx.req.cookie(@cookie)
      if raw && ID.match?(raw)
        record = @backend.session_read(digest(raw), @clock.now_s)
        if record
          ctx.session_id = raw
          ctx.session_account = record.account
          data = parse(record.data)
          data&.each { |key, value| session[key] = value if value.is_a?(String) }
        end
      end
      if ctx.session_id.empty?
        token = ctx.req.cookie(@csrf_cookie)
        session[CSRF_FIELD] = token if token && ID.match?(token)
      end
      ctx.session_json = JSON.generate(session)
      session
    end

    def save_session(ctx)
      session = ctx.session
      json = Road.session_json(session)
      return if json == ctx.session_json
      id = ctx.session_id
      if id.empty?
        if session.empty?
          drop_csrf_cookie(ctx)
        elsif session.length == 1 && session.key?(CSRF_FIELD)
          ctx.res.set_cookie(@csrf_cookie, session[CSRF_FIELD], path: @path, domain: @domain, max_age: @max_age,
                                                                 secure: @secure)
          ctx.session_json = json
        else
          start(ctx, "", json)
        end
      elsif session.empty? && ctx.session_account.empty?
        finish(ctx)
      else
        check_size(json)
        @backend.session_update(digest(id), json, @clock.now_s) # false: gone meanwhile, stays gone
      end
      nil
    end

    # A new identifier for the session in flight, logged in to account.
    def login(ctx, account)
      unless account.is_a?(String) && !account.empty? && account.bytesize <= 255
        raise ArgumentError, "the account must be a non-empty String of up to 255 bytes"
      end
      session = ctx.session
      session.delete(CSRF_FIELD)
      old = ctx.session_id
      @backend.session_delete(digest(old)) unless old.empty?
      start(ctx, account, Road.session_json(session))
    end

    # Ends the session in flight, on the server and in the browser.
    def logout(ctx)
      ctx.session.clear
      finish(ctx)
      ctx.session_json = "{}"
    end

    # Ends every session logged in to account; "" (no account) revokes nothing.
    def revoke(account) = account.empty? ? 0 : @backend.session_revoke(account)

    # Deletes up to limit expired sessions; returns how many. Run it from a job or cron.
    def expire(limit = 1000) = @backend.session_expire(@clock.now_s, limit)

    def digest(id) = Digest::SHA256.hexdigest(id)

    private

    def start(ctx, account, json)
      check_size(json)
      id = Road.base64url(SecureRandom.random_bytes(32))
      now = @clock.now_s
      @backend.session_create(digest(id), account, json, now + @max_age, now)
      drop_csrf_cookie(ctx)
      @created += 1
      @backend.session_expire(now, @sweep_every) if @sweep_every > 0 && @created % @sweep_every == 0
      ctx.session_id = id
      ctx.session_account = account
      ctx.session_json = json
      ctx.res.set_cookie(@cookie, id, path: @path, domain: @domain, max_age: @max_age, secure: @secure)
    end

    def finish(ctx)
      id = ctx.session_id
      @backend.session_delete(digest(id)) unless id.empty?
      drop_csrf_cookie(ctx)
      ctx.session_id = ""
      ctx.session_account = ""
      ctx.res.delete_cookie(@cookie, path: @path, domain: @domain, secure: @secure)
    end

    def drop_csrf_cookie(ctx)
      return unless ctx.req.cookie(@csrf_cookie)
      ctx.res.delete_cookie(@csrf_cookie, path: @path, domain: @domain, secure: @secure)
    end

    def check_size(json)
      raise ArgumentError, "session is #{json.bytesize} bytes, over #{LIMIT}" if json.bytesize > LIMIT
    end

    def parse(json)
      data = JSON.parse(json)
      data.is_a?(Hash) ? data : nil
    rescue JSON::ParserError
      nil
    end
  end

  class << self
    # Turns on server-side sessions in backend for this app (and anything mounted in it).
    # retire names an old session cookie to delete (see above).
    def server_sessions(backend, cookie: "road.sid", max_age: 14 * 24 * 3600, secure: false, domain: nil, path: "/",
                        retire: nil, clock: SystemClock.new, sweep_every: 100)
      router.store = ServerSessions.new(backend, cookie, max_age, secure, domain, path, retire, clock, sweep_every)
    end

    # Rotates the session's identifier and records the account it belongs to.
    def login_session(account)
      session
      server_store.login(CURRENT, account)
    end

    def logout_session
      session
      server_store.logout(CURRENT)
    end

    # The account the session was logged in to, or "".
    def session_account
      session
      CURRENT.session_account
    end

    # Ends every session of account (on every device); returns how many.
    def revoke_sessions(account) = server_store.revoke(account)

    def server_store
      store = CURRENT.store
      raise ArgumentError, "server sessions are off: call server_sessions(backend) in the app" unless store.is_a?(ServerSessions)
      store
    end
  end
end

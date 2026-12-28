# Server-side sessions (road/server_sessions) in SQLite (road/sqlite_sessions), driven
# like browsers: cookie jars carry each client's session. Two apps on two independent
# connections to one temporary database stand in for two workers. Identifiers are
# random, so they print as their shape; everything else prints in full.
require_relative "../../lib/road/server_sessions"
require_relative "../../lib/road/sqlite_sessions"
require_relative "support"

DB_PATH = "build/api_server_sessions.sqlite3"
Dir.mkdir("build") unless Dir.exist?("build")
[DB_PATH, "#{DB_PATH}-wal", "#{DB_PATH}-shm"].each { |f| File.delete(f) if File.exist?(f) }
CLOCK = Road::ManualClock.new(1_800_000_000)
FIRST = Road::SQLiteSessions.new(DB_PATH)
SECOND = Road::SQLiteSessions.new(DB_PATH)
FIRST.install
$hook = nil # runs inside /count between loading and saving, to race a request

class SiteA < Road
  STORE = server_sessions FIRST, max_age: 3600, clock: CLOCK, domain: "example.test", retire: "road.session"
  csrf_protection

  get "/count" do
    n = (session["n"] || "0").to_i + 1
    hook = $hook
    hook&.call
    session["n"] = n.to_s
    text "count #{n}"
  end

  get "/whoami" do
    text "account=#{session_account.inspect} n=#{session["n"].inspect}"
  end

  get "/form" do
    text csrf_token
  end

  get "/plain" do
    text "no session touched"
  end

  post "/login" do
    login_session(params["account"].to_s)
    text "logged in"
  end

  post "/logout" do
    logout_session
    text "logged out"
  end

  post "/revoke" do
    text "revoked #{revoke_sessions(params["account"].to_s)}"
  end
end

class SiteB < Road
  server_sessions SECOND, max_age: 3600, clock: CLOCK, domain: "example.test"

  get "/count" do
    n = (session["n"] || "0").to_i + 1
    session["n"] = n.to_s
    text "count #{n} (second connection)"
  end
end

class Broken
  def session_read(_digest, _now) = raise(Spinoff::SQLiteError, "disk I/O error")
  def session_create(_digest, _account, _data, _expires_at, _now) = nil
  def session_update(_digest, _data, _now) = true
  def session_delete(_digest) = nil
  def session_revoke(_account) = 0
  def session_expire(_now, _limit) = 0
end

class BrokenSite < Road
  server_sessions Broken.new
  get "/count" do
    text "count #{session["n"]}"
  end
end

BUSY = Road::SQLiteSessions.new(DB_PATH, busy_timeout: 0)

class BusySite < Road
  server_sessions BUSY, clock: CLOCK
  get "/count" do
    session["n"] = "1"
    text "count 1"
  end
end

# One request; returns [status line, set-cookie lines, body].
def visit(app, method, target, jar, head = "", body = "")
  q = target.index("?")
  path = q ? target[0, q] : target
  query = q ? target[q + 1, target.length - q - 1] : ""
  headers = jar ? "Cookie: #{jar}" : ""
  headers = headers.empty? ? head : "#{headers}\r\n#{head}" unless head.empty?
  raw = app.serve(method, path, query, headers, body, +"")
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  cookies = []
  lines.each { |line| cookies << line[12, line.length - 12] if line.start_with?("set-cookie: ") }
  [lines[0], cookies, raw[sep + 4, raw.bytesize - sep - 4]]
end

# A set-cookie line with its random value shown as its length.
def shape(cookie)
  name, rest = cookie.split("=", 2)
  value, attrs = rest.split(";", 2)
  "#{name}=<#{value.length}>;#{attrs}"
end

# A browser: one cookie per name, a Max-Age=0 line removes it.
class Jar
  def initialize = @cookies = {}

  def take(lines)
    lines.each do |line|
      pair = line.split(";")[0]
      name, value = pair.split("=", 2)
      if line.include?("Max-Age=0")
        @cookies.delete(name)
      else
        @cookies[name] = value
      end
    end
    self
  end

  def put(name, value) = @cookies[name] = value
  def [](name) = @cookies[name]
  def header = @cookies.empty? ? nil : @cookies.map { |name, value| "#{name}=#{value}" }.join("; ")
end

def step(label, app, method, target, jar, form = nil)
  head = form ? "Content-Type: application/x-www-form-urlencoded" : ""
  status, cookies, out = visit(app, method, target, jar.header, head, form || "")
  jar.take(cookies)
  shown = out.match?(/\A[A-Za-z0-9_-]{43}\z/) ? "<token>" : out
  puts "#{label}: #{status} | #{shown} | set-cookie: #{cookies.empty? ? "-" : cookies.map { |c| shape(c) }.join(" ~ ")}"
  out
end

def ops(label)
  before = FIRST.operations
  yield
  puts "  #{label}: #{FIRST.operations - before} SQL statements"
end

ada = Jar.new
bob = Jar.new
step("ada first visit", SiteA, "GET", "/count", ada)
step("ada again, second connection", SiteB, "GET", "/count", ada)
FIRST.close
step("ada after a restart (reopened)", SiteA, "GET", "/count", ada)
step("bob first visit, own session", SiteA, "GET", "/count", bob)
step("bob does not see ada", SiteA, "GET", "/whoami", bob)
puts "stored digest, not the cookie: #{FIRST.count(CLOCK.now_s)} sessions, " \
     "cookie in table #{FIRST.send(:db).single_value("SELECT count(*) FROM road_sessions WHERE id_digest = ?", [ada["road.sid"].to_s])}"

before = ada["road.sid"]
token = step("ada form", SiteA, "GET", "/form", ada)
step("login without token", SiteA, "POST", "/login", ada, "account=ada")
step("ada logs in", SiteA, "POST", "/login", ada, "account=ada&_csrf=#{token}")
puts "identifier rotated: #{ada["road.sid"] != before}"
old = Jar.new
old.put("road.sid", before.to_s)
step("old identifier no longer works", SiteA, "GET", "/whoami", old)
step("ada after login keeps data", SiteA, "GET", "/whoami", ada)
step("pre-login CSRF token refused", SiteA, "POST", "/logout", ada, "_csrf=#{token}")
fresh = step("ada new form", SiteA, "GET", "/form", ada)
puts "new CSRF token: #{fresh != token} (#{fresh.length} chars)"

tablet = Jar.new
tablet_token = step("ada's tablet form", SiteA, "GET", "/form", tablet)
step("ada logs in on the tablet", SiteA, "POST", "/login", tablet, "account=ada&_csrf=#{tablet_token}")
bob_token = step("bob form", SiteA, "GET", "/form", bob)
step("bob logs in", SiteA, "POST", "/login", bob, "account=bob&_csrf=#{bob_token}")
puts "ada sessions #{FIRST.count(CLOCK.now_s, "ada")}, bob sessions #{FIRST.count(CLOCK.now_s, "bob")}"
tablet_token = step("tablet form after login", SiteA, "GET", "/form", tablet)
step("tablet revokes every ada session", SiteA, "POST", "/revoke", tablet, "account=ada&_csrf=#{tablet_token}")
step("ada's laptop is logged out", SiteA, "GET", "/whoami", ada)
step("ada's tablet is logged out", SiteA, "GET", "/whoami", tablet)
step("bob is still in", SiteA, "GET", "/whoami", bob)
puts "revoking no account revokes nothing: #{SiteA::STORE.revoke("")}, live #{FIRST.count(CLOCK.now_s)}"

$hook = -> { SECOND.session_revoke("bob") }
step("bob's request in flight while revoked", SiteA, "GET", "/count", bob)
$hook = nil
puts "bob not resurrected: #{FIRST.count(CLOCK.now_s, "bob")} sessions"
step("bob afterwards", SiteA, "GET", "/whoami", bob)

carol = Jar.new
carol_token = step("carol form", SiteA, "GET", "/form", carol)
step("carol logs in", SiteA, "POST", "/login", carol, "account=carol&_csrf=#{carol_token}")
stale = carol["road.sid"].to_s
$hook = -> { SECOND.session_delete(SiteA::STORE.digest(stale)) }
step("carol's request in flight while logged out elsewhere", SiteA, "GET", "/count", carol)
$hook = nil
puts "carol not resurrected: #{FIRST.count(CLOCK.now_s, "carol")} sessions"

dave = Jar.new
dave_token = step("dave form", SiteA, "GET", "/form", dave)
step("dave logs in", SiteA, "POST", "/login", dave, "account=dave&_csrf=#{dave_token}")
dave_token = step("dave form after login", SiteA, "GET", "/form", dave)
step("dave logs out (same Domain and Path)", SiteA, "POST", "/logout", dave, "_csrf=#{dave_token}")
puts "dave sessions: #{FIRST.count(CLOCK.now_s, "dave")}"

erin = Jar.new
step("erin visits", SiteA, "GET", "/count", erin)
3.times { visit(SiteA, "GET", "/count", nil) }
puts "live before expiry: #{FIRST.count(CLOCK.now_s)}"
CLOCK.advance(3599)
step("erin one second before expiry", SiteA, "GET", "/whoami", erin)
CLOCK.advance(1)
step("erin at expiry", SiteA, "GET", "/whoami", erin)
puts "expired removed: #{SiteA::STORE.expire(2)} then #{SiteA::STORE.expire(2)} then #{SiteA::STORE.expire(100)}"

# Signed-out page views that render a CSRF token store nothing; the token rides in a
# cookie of its own and still guards the form (api-decisions #23).
before_views = FIRST.count(CLOCK.now_s)
20.times { visit(SiteA, "GET", "/form", nil) }
puts "20 signed-out forms stored #{FIRST.count(CLOCK.now_s) - before_views} sessions"
gina = Jar.new
gina_token = step("gina form", SiteA, "GET", "/form", gina)
step("gina's form again, same token", SiteA, "GET", "/form", gina)
puts "same token: #{visit(SiteA, "GET", "/form", gina.header)[2] == gina_token}"
step("gina logout with a wrong token", SiteA, "POST", "/logout", gina, "_csrf=#{"b" * 43}")
step("gina logout with her token", SiteA, "POST", "/logout", gina, "_csrf=#{gina_token}")
step("a forged csrf cookie is just a token", SiteA, "POST", "/logout",
  Jar.new.tap { |j| j.put("road.sid.csrf", "not-a-token") }, "_csrf=not-a-token")

# Every sweep_every-th new session deletes expired ones without a cron job; the same
# visits with sweeping off leave them for expire().
SWEEP_CLOCK = Road::ManualClock.new(1_900_000_000)
class SweptSite < Road
  STORE = server_sessions Road::MemorySessions.new, max_age: 60, clock: SWEEP_CLOCK, sweep_every: 3
  get("/count") do
    session["n"] = "1"
    text "ok"
  end
end

class UnsweptSite < Road
  STORE = server_sessions Road::MemorySessions.new, max_age: 60, clock: SWEEP_CLOCK, sweep_every: 0
  get("/count") do
    session["n"] = "1"
    text "ok"
  end
end
2.times { visit(SweptSite, "GET", "/count", nil) }
2.times { visit(UnsweptSite, "GET", "/count", nil) }
SWEEP_CLOCK.advance(61)
visit(SweptSite, "GET", "/count", nil)
visit(UnsweptSite, "GET", "/count", nil)
puts "expired left with sweep_every 3: #{SweptSite::STORE.expire(100)}, with sweep_every 0: #{UnsweptSite::STORE.expire(100)}"

legacy = Jar.new
legacy.put("road.session", "eyJuIjoiOSJ9.c2lnbmVk")
step("old signed cookie retired", SiteA, "GET", "/count", legacy)
step("untouched session writes nothing", SiteA, "GET", "/plain", legacy)

puts "SQL statements per request (this connection):"
frank = Jar.new
ops("first change (insert)") { visit(SiteA, "GET", "/count", nil) }
_, cookies, = visit(SiteA, "GET", "/count", nil)
frank.take(cookies)
ops("read only") { visit(SiteA, "GET", "/whoami", frank.header) }
ops("changed") { visit(SiteA, "GET", "/count", frank.header) }
ops("not touched") { visit(SiteA, "GET", "/plain", frank.header) }
frank_token = visit(SiteA, "GET", "/form", frank.header)[2]
ops("login (delete + insert)") do
  visit(SiteA, "POST", "/login", frank.header, "Content-Type: application/x-www-form-urlencoded", "account=frank&_csrf=#{frank_token}")
end

# Each 500 logs a line to stderr: flush stdout first, so both runtimes interleave alike.
$stdout.flush
step("store failure answers 500", BrokenSite, "GET", "/count", Jar.new.tap { |j| j.put("road.sid", "a" * 43) })
$stdout.flush
lock = Spinoff.sqlite(DB_PATH, busy_timeout: 0)
lock.transaction(immediate: true) do
  $stdout.flush
  step("store locked on save answers 500", BusySite, "GET", "/count", Jar.new)
  $stdout.flush
end
lock.close
begin
  Road::ServerSessions.new(FIRST, "s", 0, false, nil, "/", nil, CLOCK)
rescue ArgumentError => e
  puts "max_age 0: #{e.message}"
end

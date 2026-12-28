# CRuby only: overlapping Rack calls each keep their own request context. A route
# parks mid-request while other requests (another app, the same app, a failing
# route, a nested call) run to completion on other threads, then resumes and must
# still see its own request, response and session. Every wait is bounded, so a
# deadlocking implementation fails instead of hanging. Run: ruby probes/rack/isolation.rb
require "timeout"
require_relative "../../lib/road"
require_relative "../../lib/road/session"

LIMIT = 5
SECRET = "0123456789abcdef0123456789abcdef-isolation"

# One gate per parked request: the route announces it is inside, then waits.
class Gate
  def initialize
    @entered = Queue.new
    @resume = Queue.new
  end

  def park
    @entered << true
    Timeout.timeout(LIMIT) { @resume.pop }
  end

  def wait_inside = Timeout.timeout(LIMIT) { @entered.pop }
  def release = @resume << true
end

GATES = {}
STARTED = []

class Accounts < Road
  sessions secret: SECRET, cookie: "accounts.session"
  default_headers "x-app" => "accounts"
  error { |e| text "accounts failed: #{e.message} on #{path}" }

  get "/users/:id" do |id|
    set_header "x-user", id
    session["user"] = id
    set_cookie "seen", id
    GATES[req.query["gate"]]&.park
    text "user #{id} path=#{path} q=#{query["tag"]} session=#{session["user"]}"
  end

  get "/boom" do
    GATES[req.query["gate"]]&.park
    raise "kaboom #{query["n"]}"
  end

  # Calls another app inside a route, then keeps using its own context.
  get "/nested" do
    inner = Catalog.call(env("/items/7"))
    set_header "x-inner", inner[1]["x-item"]
    text "outer path=#{path} inner=#{inner[2].join}"
  end
end

class Catalog < Road
  default_headers "x-app" => "catalog"

  get "/items/:id(int)" do |id|
    set_header "x-item", id.to_s
    GATES[req.query["gate"]]&.park
    text "item #{id} path=#{path}"
  end
end

def env(target, cookie = nil)
  path, query = target.split("?", 2)
  e = { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => query || "" }
  e["HTTP_COOKIE"] = cookie if cookie
  e
end

def hit(app, target, cookie = nil)
  status, headers, body = app.call(env(target, cookie))
  [status, headers, body.join]
end

# Starts a request that parks inside its route; returns [thread, gate].
def parked(app, target, name)
  gate = GATES[name] = Gate.new
  sep = target.include?("?") ? "&" : "?"
  thread = Thread.new { hit(app, "#{target}#{sep}gate=#{name}") }
  STARTED << thread
  thread.report_on_exception = false
  gate.wait_inside
  [thread, gate]
end

def finish(thread, gate)
  gate.release
  Timeout.timeout(LIMIT) { thread.value }
end

$failures = 0
def check(label, actual, expected)
  if actual == expected
    puts "ok   #{label}"
  else
    $failures += 1
    puts "FAIL #{label}\n     expected #{expected.inspect}\n     actual   #{actual.inspect}"
  end
end

def session_cookie(headers) = Array(headers["set-cookie"]).join("\n").split("\n").find { |c| c.start_with?("accounts.session=") }

# Route failures log a line each to $stderr; the checks assert them instead.
require "stringio"
$stderr = StringIO.new
at_exit do
  crash = $!
  STDOUT.puts "CRASH #{crash.class}: #{crash.message}\n  #{crash.backtrace.first(4).join("\n  ")}" if crash && !crash.is_a?(SystemExit)
end

# 1. The brief's reproduction across two app classes: A parks, B runs, A resumes.
a, gate = parked(Accounts, "/users/ada?tag=x", "a")
b = hit(Catalog, "/items/42")
check "other app during park: status", b[0], 200
check "other app during park: body", b[2], "item 42 path=/items/42"
check "other app during park: headers", [b[1]["x-app"], b[1]["x-item"], b[1]["x-user"]], ["catalog", "42", nil]
check "other app during park: no cookies", b[1]["set-cookie"], nil
ra = finish(a, gate)
check "parked request: body", ra[2], "user ada path=/users/ada q=x session=ada"
check "parked request: headers", [ra[1]["x-app"], ra[1]["x-user"], ra[1]["x-item"]], ["accounts", "ada", nil]
check "parked request: own cookies", Array(ra[1]["set-cookie"]).join("\n").lines.map { |l| l.split(";").first.split("=").first },
  ["seen", "accounts.session"]

# 2. Same app, same route, different captures and sessions.
a, gate = parked(Accounts, "/users/grace?tag=g", "same")
b = hit(Accounts, "/users/linus?tag=l")
check "same route during park: body", b[2], "user linus path=/users/linus q=l session=linus"
check "same route during park: header", b[1]["x-user"], "linus"
ra = finish(a, gate)
check "same route after park: body", ra[2], "user grace path=/users/grace q=g session=grace"
check "same route after park: header", ra[1]["x-user"], "grace"
grace = session_cookie(ra[1]).split(";").first
linus = session_cookie(b[1]).split(";").first
check "sessions stay apart", grace == linus, false

# 3. A session cookie read back while another session's request is parked.
a, gate = parked(Accounts, "/users/hopper", "cookie")
b = hit(Catalog, "/items/5", grace)
ra = finish(a, gate)
check "session cookie survives overlap", ra[2], "user hopper path=/users/hopper q= session=hopper"
check "catalog ignores accounts session", b[1]["set-cookie"], nil

# 4. A raised exception while another request is parked, and a parked one that raises.
a, gate = parked(Accounts, "/users/kay", "err")
e = hit(Accounts, "/boom?n=1")
check "error during park: status", e[0], 500
check "error during park: body", e[2], "accounts failed: kaboom 1 on /boom"
ra = finish(a, gate)
check "parked request after other error", ra[2], "user kay path=/users/kay q= session=kay"
a, gate = parked(Accounts, "/boom?n=2", "err2")
ok = hit(Catalog, "/items/9")
ra = finish(a, gate)
check "parked error: body", [ra[0], ra[2]], [500, "accounts failed: kaboom 2 on /boom"]
check "request beside parked error", ok[2], "item 9 path=/items/9"

# 5. A nested call inside a route, alone and while another request is parked.
n = hit(Accounts, "/nested")
check "nested call: outer keeps its context", [n[2], n[1]["x-inner"], n[1]["x-app"]],
  ["outer path=/nested inner=item 7 path=/items/7", "7", "accounts"]
a, gate = parked(Catalog, "/items/3", "nest")
n = hit(Accounts, "/nested")
ra = finish(a, gate)
check "nested call during park", n[2], "outer path=/nested inner=item 7 path=/items/7"
check "parked request after nested call", [ra[2], ra[1]["x-app"], ra[1]["x-inner"]], ["item 3 path=/items/3", "catalog", nil]

# 6. Many overlapping requests at once, released in reverse order.
threads = (1..8).map { |i| parked(Accounts, "/users/u#{i}?tag=t#{i}", "many#{i}") }
results = threads.reverse.map { |t, g| finish(t, g) }.reverse
check "eight overlapping requests", results.map { |r| r[2] },
  (1..8).map { |i| "user u#{i} path=/users/u#{i} q=t#{i} session=u#{i}" }

# 7. A later request on the main thread sees nothing left over.
later = hit(Accounts, "/users/zed")
check "later request: body", later[2], "user zed path=/users/zed q= session=zed"
check "later request: headers", [later[1]["x-user"], later[1]["x-inner"]], ["zed", nil]
check "no request threads left behind", STARTED.count(&:alive?), 0
check "no context left on the main thread", Thread.current[:road_context], nil

puts $failures.zero? ? "rack isolation: all checks passed" : "rack isolation: #{$failures} failed"
exit($failures.zero? ? 0 : 1)

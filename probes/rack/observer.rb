# CRuby/Rack only: optional instrumentation observer over Rack (App.call), including
# overlapped concurrent threads, nested App.call (same observer, distinct observers,
# 3-level mixed nesting), early max_body transport rejection outside dispatch, WebSocket
# upgrade ending HTTP tracing before hijack callbacks, fork state reset, error isolation,
# and zero secret/path-id leaks.
require "socket"
require "stringio"
require "timeout"
require_relative "../../lib/road"
require_relative "../../lib/road/session"
require_relative "../../lib/road/websocket"

LIMIT = 5
SECRET = "rack-observer-secret-0123456789abcdef"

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

# Thread-safe contract-v1 observer with per-fiber lanes (mirroring SpinProfiler::Sink).
class RackObserver
  attr_reader :orphans

  def initialize(name = "rack")
    @name = name
    @lock = Mutex.new
    @lanes = {}
    @lane_ids = 0
    @events = []
    @orphans = 0
  end

  def clear
    @lock.synchronize do
      @lanes.clear
      @lane_ids = 0
      @events.clear
      @orphans = 0
    end
  end

  def events = @lock.synchronize { @events.dup }

  def open_count = @lock.synchronize { @lanes.values.sum { |ln| ln[:stack].length } }

  def hello(host, capabilities) = @lock.synchronize { @events << [:hello, 0, "#{host}:#{capabilities}"] }

  def request_start(method, route)
    @lock.synchronize do
      ln = lane_locked
      @events << [:req_start, ln[:id], ln[:stack].length, method, route]
      ln[:stack] << :request
    end
  end

  def request_finish(status, outcome)
    @lock.synchronize do
      ln = lane_locked
      if ln[:stack].last == :request
        ln[:stack].pop
      else
        @orphans += 1
      end
      @events << [:req_finish, ln[:id], ln[:stack].length, status, outcome]
    end
  end

  def phase_start(name)
    @lock.synchronize do
      ln = lane_locked
      @events << [:phase_start, ln[:id], ln[:stack].length, name]
      ln[:stack] << :phase
    end
  end

  def phase_finish(outcome)
    @lock.synchronize do
      ln = lane_locked
      if ln[:stack].last == :phase
        ln[:stack].pop
      else
        @orphans += 1
      end
      @events << [:phase_finish, ln[:id], ln[:stack].length, outcome]
    end
  end

  private

  def lane_locked
    key = Fiber.current.object_id
    @lanes[key] ||= begin
      @lane_ids += 1
      { id: @lane_ids, stack: [] }
    end
  end
end

class BoomObserver
  def hello(_h, _c) = raise("SECRET-CANARY hello")
  def request_start(_m, _r) = raise("SECRET-CANARY start")
  def request_finish(_s, _o) = raise("SECRET-CANARY finish")
  def phase_start(_n) = raise("SECRET-CANARY pstart")
  def phase_finish(_o) = raise("SECRET-CANARY pfinish")
end

GATES = {}
WS_DONE = Queue.new

class WsHandler
  def opened(socket) = Accounts.phase("ws.opened") { socket.close(1000) }

  def received(_socket, _data) = nil

  def closed(_socket) = WS_DONE << true
end

class Catalog < Road
  default_headers "x-app" => "catalog"

  get "/items/:id(int)" do |id|
    set_header "x-item", id.to_s
    text "item #{id}"
  end
end

class UnobservedMid < Road
  get "/relay/:id(int)" do |id|
    status, headers, body = Catalog.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/items/#{id}", "QUERY_STRING" => "" })
    set_header "x-relay", headers["x-item"]
    text "relay:#{status}:#{body.join}"
  end
end

class Accounts < Road
  sessions secret: SECRET, cookie: "accounts.session"
  default_headers "x-app" => "accounts"

  before "/secure" do
    halt 401, "denied" unless header("x-auth") == "ok"
  end

  csrf_protection

  error { |_e| text "accounts failed" }

  get "/login" do
    session["user"] = "ada@example.com"
    text csrf_token
  end

  get "/users/:id" do |id|
    set_header "x-user", id
    session["user"] = id
    GATES[req.query["gate"]]&.park
    rendered = phase("render") { "user #{id} path=#{path}" }
    text rendered
  end

  post "/secure/action" do
    text "secure-ok"
  end

  post "/upload", max_body: 4 do
    text "uploaded:#{body.bytesize}"
  end

  get "/go" do
    redirect "/users/ada", 302
  end

  post "/halt" do
    halt 422, "bad"
  end

  get "/boom" do
    raise "SECRET-CANARY rack boom"
  end

  get "/ws" do
    websocket(WsHandler.new)
  end

  get "/nested" do
    inner = Catalog.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/items/7", "QUERY_STRING" => "" })
    set_header "x-inner", inner[1]["x-item"]
    text "outer:#{path}:#{inner[2].join}"
  end

  get "/nested3" do
    mid = UnobservedMid.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/relay/9", "QUERY_STRING" => "" })
    text "outer3:#{mid[2].join}"
  end
end

def rack_env(method, target, body: "", headers: {})
  path, query = target.split("?", 2)
  e = {
    "REQUEST_METHOD" => method,
    "PATH_INFO" => path,
    "QUERY_STRING" => query || "",
    "rack.input" => StringIO.new(body),
    "CONTENT_LENGTH" => body.bytesize.to_s
  }
  headers.each do |k, v|
    key = k.upcase.tr("-", "_")
    e[key == "CONTENT_TYPE" ? key : "HTTP_#{key}"] = v
  end
  e
end

def hit(app, method, target, body: "", headers: {})
  status, h, parts = app.call(rack_env(method, target, body:, headers:))
  [status, h, parts.join]
end

$stderr = StringIO.new
at_exit do
  crash = $!
  STDOUT.puts "CRASH #{crash.class}: #{crash.message}\n  #{crash.backtrace.first(4).join("\n  ")}" if crash && !crash.is_a?(SystemExit)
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

# 1. Baseline vs observed vs failing observer across Rack statuses + early max_body 413.
login = hit(Accounts, "GET", "/login")
cookie = login[1]["set-cookie"].split(";").first
csrf = login[2]

cases = [
  ["200", "GET", "/users/ada?token=SECRET-CANARY", "", { "cookie" => cookie }],
  ["redirect", "GET", "/go", "", {}],
  ["401", "POST", "/secure/action", "", {}],
  ["403", "POST", "/secure/action", "", { "x-auth" => "ok", "cookie" => cookie }],
  ["404", "GET", "/missing/SECRET-CANARY?pw=SECRET-CANARY", "", {}],
  ["405", "DELETE", "/users/ada", "", { "cookie" => cookie, "x-csrf-token" => csrf }],
  ["halt", "POST", "/halt", "", { "cookie" => cookie, "x-csrf-token" => csrf }],
  ["500", "GET", "/boom?pw=SECRET-CANARY", "", {}],
  ["413 early max_body", "POST", "/upload", "12345", { "cookie" => cookie, "x-csrf-token" => csrf }]
]

baseline = cases.map { |_, m, t, b, h| hit(Accounts, m, t, body: b, headers: h) }

sink = RackObserver.new
Accounts.observer = sink
sink.clear

all_events = []
cases.each_with_index do |(label, m, t, b, h), idx|
  sink.clear
  res = hit(Accounts, m, t, body: b, headers: h)
  check "rack parity (#{label})", res, baseline[idx]
  reqs = sink.events.select { |ev| ev[0] == :req_start || ev[0] == :req_finish }
  if label == "413 early max_body"
    check "413 outside dispatch emits 0 events", sink.events, []
  else
    check "balanced single request (#{label})",
      [reqs.count { |e| e[0] == :req_start }, reqs.count { |e| e[0] == :req_finish }, sink.open_count, sink.orphans],
      [1, 1, 0, 0]
  end
  all_events.concat(sink.events)
end

joined = all_events.map(&:inspect).join("\n")
["SECRET-CANARY", "ada", "ada@example.com", "/missing/"].each do |bad|
  check "rack no leak of #{bad}", joined.include?(bad), false
end

# 2. WebSocket upgrade over rack.hijack: HTTP trace ends at 101; opened() starts separate root trace.
sink.clear
server_io, client_io = Socket.pair(:UNIX, :STREAM)
hijack_env = rack_env("GET", "/ws?token=SECRET-CANARY", headers: {
  "upgrade" => "websocket",
  "connection" => "Upgrade",
  "sec-websocket-version" => "13",
  "sec-websocket-key" => "dGhlIHNhbXBsZSBub25jZQ=="
})
hijack_env["rack.hijack"] = -> { server_io }
ws_res = Accounts.call(hijack_env)
Timeout.timeout(LIMIT) { WS_DONE.pop }
begin
  client_io.close
rescue StandardError
  nil
end
begin
  server_io.close
rescue StandardError
  nil
end
check "rack websocket hijack status", ws_res[0], -1
req_finish = sink.events.find { |ev| ev[0] == :req_finish }
ws_phase = sink.events.find { |ev| ev[0] == :phase_start && ev[3] == "ws.opened" }
check "websocket HTTP request ended with 101 ok", req_finish ? [req_finish[3], req_finish[4]] : nil, [101, "ok"]
check "websocket opened phase started at depth 0 (separate trace)", ws_phase ? ws_phase[2] : nil, 0
check "websocket trace balanced", [sink.open_count, sink.orphans], [0, 0]

# 3. Two overlapped concurrent Rack requests on separate threads.
sink.clear
gate = GATES["overlap"] = Gate.new
t1 = Thread.new { hit(Accounts, "GET", "/users/ada?gate=overlap&token=SECRET-CANARY") }
t1.report_on_exception = false
gate.wait_inside
r2 = hit(Accounts, "GET", "/users/linus?token=SECRET-CANARY")
gate.release
r1 = Timeout.timeout(LIMIT) { t1.value }

check "overlapped req1 response", [r1[0], r1[2], r1[1]["x-user"]], [200, "user ada path=/users/ada", "ada"]
check "overlapped req2 response", [r2[0], r2[2], r2[1]["x-user"]], [200, "user linus path=/users/linus", "linus"]
lanes = sink.events.map { |ev| ev[1] }.uniq
check "overlapped requests used 2 distinct lanes", lanes.length, 2
check "overlapped requests balanced", [sink.open_count, sink.orphans], [0, 0]
check "overlapped requests leak no path ids",
  sink.events.map(&:inspect).join("\n").match?(/ada|linus|SECRET-CANARY/) || false, false

# 4. Nested App.call: same observer, distinct observers, and 3-level mixed nesting.
# 4a. Same observer on Accounts and Catalog.
sink.clear
Catalog.observer = sink
sink.clear
n_same = hit(Accounts, "GET", "/nested")
check "nested same observer response", [n_same[0], n_same[2], n_same[1]["x-inner"]], [200, "outer:/nested:item 7", "7"]
check "nested same observer 1 request + nested_request phase",
  [sink.events.count { |e| e[0] == :req_start },
   sink.events.count { |e| e[0] == :req_finish },
   sink.events.any? { |e| e[0] == :phase_start && e[3] == "nested_request" },
   sink.open_count, sink.orphans],
  [1, 1, true, 0, 0]

# 4b. Distinct observers on Accounts (sink) and Catalog (sink2).
sink2 = RackObserver.new("cat")
Catalog.observer = sink2
sink.clear
sink2.clear
n_diff = hit(Accounts, "GET", "/nested")
check "nested distinct observers response", [n_diff[0], n_diff[2]], [200, "outer:/nested:item 7"]
check "nested distinct outer balanced",
  [sink.events.count { |e| e[0] == :req_start }, sink.events.count { |e| e[0] == :req_finish }, sink.open_count, sink.orphans],
  [1, 1, 0, 0]
check "nested distinct inner balanced",
  [sink2.events.count { |e| e[0] == :req_start }, sink2.events.count { |e| e[0] == :req_finish }, sink2.open_count, sink2.orphans],
  [1, 1, 0, 0]

# 4c. 3-level mixed nesting: Accounts(sink) -> UnobservedMid(nil) -> Catalog(sink).
Catalog.observer = sink
sink.clear
n3 = hit(Accounts, "GET", "/nested3")
check "nested 3-level response", [n3[0], n3[2]], [200, "outer3:relay:200:item 9"]
check "nested 3-level balanced with 0 orphans",
  [sink.events.count { |e| e[0] == :req_start },
   sink.events.count { |e| e[0] == :req_finish },
   sink.events.any? { |e| e[0] == :phase_start && e[3] == "nested_request" },
   sink.open_count, sink.orphans],
  [1, 1, true, 0, 0]
Catalog.observer = nil

# 5. Failing observer on Rack: isolated and counted.
Accounts.observer = BoomObserver.new
boom_res = hit(Accounts, "GET", "/users/ada?token=SECRET-CANARY", headers: { "cookie" => cookie })
check "rack failing observer matches baseline", boom_res, baseline[0]
check "rack failing observer errors counted", Accounts.observer_errors > 0, true

# 6. Fork resets per-process observer bookkeeping in child; parent keeps its own.
parent_errors = Accounts.observer_errors
rd, wr = IO.pipe
pid = fork do
  rd.close
  child_before = Accounts.observer_errors
  hit(Accounts, "GET", "/go")
  child_after = Accounts.observer_errors
  Accounts.reset_after_fork
  child_reset = Accounts.observer_errors
  wr.puts "#{child_before},#{child_after > 0},#{child_reset}"
  wr.close
  exit!(0)
end
wr.close
child_line = rd.read.strip
Process.wait(pid)
check "fork child resets observer_errors automatically and via reset_after_fork", child_line, "0,true,0"
check "fork parent preserves its own observer_errors", Accounts.observer_errors, parent_errors

# 7. Clean thread state after all requests.
Accounts.observer = nil
check "no road_context left on thread", Thread.current[:road_context], nil
check "no road_observing left on thread", Thread.current[:road_observing], nil

puts $failures.zero? ? "rack observer: all checks passed" : "rack observer: #{$failures} failed"
exit($failures.zero? ? 0 : 1)

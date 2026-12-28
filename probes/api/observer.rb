# Optional per-app instrumentation observer (profiling contract v1) on CRuby and
# Spinel native, with zero dependency on spin-profiler. Checks registration, balanced
# requests and phases across 200, HEAD, redirect, 401/403, 404, 405, halt, 500 and
# WebSocket upgrade, mounted apps, explicit app phases, privacy/redaction, mid-request
# swap and detach, error isolation, recursive observer calls, nested serve, background
# phases and response/log parity with the observer absent.
require_relative "../../lib/road"
require_relative "../../lib/road/session"
require_relative "../../lib/road/websocket"

SECRET = "observer-probe-secret-0123456789abcdef"
UNSAFE = %w[POST PUT PATCH DELETE].freeze
TICKS = [0.0]

# Minimal contract-v1 observer: tracks span balance and emits deterministic lines.
class TraceObserver
  attr_reader :events, :orphans, :requests_started, :requests_finished

  def initialize(name = "a")
    @name = name
    @events = []
    @stack = []
    @orphans = 0
    @requests_started = 0
    @requests_finished = 0
  end

  def clear
    @events.clear
    @stack.clear
    @orphans = 0
    @requests_started = 0
    @requests_finished = 0
  end

  def open_count = @stack.length

  def hello(host, capabilities) = @events << "#{@name}:hello #{host}:#{capabilities}"

  def request_start(method, route)
    @requests_started += 1
    @events << "#{@name}:req.start[d=#{@stack.length}] #{method} #{route}"
    @stack << "request"
  end

  def request_finish(status, outcome)
    @requests_finished += 1
    if @stack.empty? || @stack.last != "request"
      @orphans += 1
    else
      @stack.pop
    end
    @events << "#{@name}:req.finish[d=#{@stack.length}] #{status} #{outcome}"
  end

  def phase_start(name)
    @events << "#{@name}:phase.start[d=#{@stack.length}] #{name}"
    @stack << "phase"
  end

  def phase_finish(outcome)
    if @stack.empty? || @stack.last != "phase"
      @orphans += 1
    else
      @stack.pop
    end
    @events << "#{@name}:phase.finish[d=#{@stack.length}] #{outcome}"
  end
end

# Raises StandardError from every callback: must never change responses.
class FailingObserver
  def hello(_host, _capabilities) = raise("SECRET-CANARY hello boom")
  def request_start(_method, _route) = raise("SECRET-CANARY start boom")
  def request_finish(_status, _outcome) = raise("SECRET-CANARY finish boom")
  def phase_start(_name) = raise("SECRET-CANARY phase start boom")
  def phase_finish(_outcome) = raise("SECRET-CANARY phase finish boom")
end

# Calls back into the same Road app from inside request_start and request_finish.
class RecursiveObserver
  attr_reader :events, :inner_responses

  def initialize(app)
    @app = app
    @events = []
    @inner_responses = []
  end

  def hello(host, capabilities) = @events << "rec:hello #{host}:#{capabilities}"

  def request_start(method, route)
    @events << "rec:req.start #{method} #{route}"
    @inner_responses << @app.serve("GET", "/ping", "", "", "", +"")
  end

  def request_finish(status, outcome)
    @events << "rec:req.finish #{status} #{outcome}"
    @inner_responses << @app.serve("GET", "/ping", "", "", "", +"")
  end

  def phase_start(name) = @events << "rec:phase.start #{name}"

  def phase_finish(outcome) = @events << "rec:phase.finish #{outcome}"
end

class DummyWsHandler
  def opened(_socket) = nil
  def received(_socket, _data) = nil
  def closed(_socket) = nil
end

class MountedSub < Road
  get "/items/:id(int)" do |id|
    val = phase("mounted_work") { "item-#{id}" }
    text val
  end
end

class InnerApp < Road
  get "/nested/:id(int)" do |id|
    text "inner-#{id}"
  end
end

SWAP_TARGETS = [nil]

class ObsApp < Road
  sessions secret: SECRET
  default_headers "x-frame-options" => "DENY"
  log_requests do
    TICKS[0] += 0.001
    TICKS[0]
  end

  around "/posts" do |_req, rest|
    res = rest.call
    res["x-around"] = "yes"
    res
  end

  before "/api" do
    halt 401, { error: "unauthorized" } if UNSAFE.include?(request_method) && session["user"].nil?
  end

  csrf_protection

  after "/posts" do
    set_header "x-after", "yes"
  end

  not_found do
    { error: "not_found" }
  end

  error do |_e|
    { error: "failed" }
  end

  get "/ping" do
    text "pong"
  end

  get "/login" do
    session["user"] = "alice@example.com"
    text csrf_token
  end

  get "/posts/:id(int)" do |id|
    not_found! if id == 999
    session["seen"] = id.to_s
    rendered = phase("render") { "<p>post #{id}</p>" }
    html rendered
  end

  post "/posts/:id(int)/go" do |id|
    redirect "/posts/#{id}", 303
  end

  post "/api/items" do
    status 201
    { ok: true }
  end

  post "/halt" do
    halt 422, "invalid"
  end

  get "/boom" do
    session["dirty"] = "SECRET-CANARY"
    raise "SECRET-CANARY exploded for alice@example.com"
  end

  get "/ws" do
    websocket(DummyWsHandler.new)
  end

  get "/files/*name" do |name|
    text "file:#{name}"
  end

  get "/swap" do
    ObsApp.observer = SWAP_TARGETS[0]
    text "swapped"
  end

  get "/call-inner" do
    raw = InnerApp.serve("GET", "/nested/88", "", "", "", +"")
    body = raw[raw.index("\r\n\r\n") + 4, raw.bytesize]
    text "outer:#{body}"
  end

  mount "/mounted", MountedSub
end

def session_cookie(raw)
  raw.split("\r\n").each do |line|
    next unless line.start_with?("set-cookie: road.session=")

    return line[12, line.length - 12].split(";")[0]
  end
  ""
end

def body_of(raw) = raw[raw.index("\r\n\r\n") + 4, raw.bytesize]

def ws_headers = "upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n"

$failures = 0
def check(label, actual, expected)
  if actual == expected
    puts "ok   #{label}"
  else
    $failures += 1
    puts "FAIL #{label}\n     expected #{expected.inspect}\n     actual   #{actual.inspect}"
  end
end

# 1. Absent observer: default nil, phase() passes through, capture baseline responses.
check "default observer is nil", ObsApp.observer, nil
check "default observer_errors is 0", ObsApp.observer_errors, 0
check "phase passes through when absent", ObsApp.phase("render") { "plain" }, "plain"

TICKS[0] = 0.0
login_raw = ObsApp.serve("GET", "/login", "", "", "", +"")
cookie = session_cookie(login_raw)
csrf = body_of(login_raw)
signed = "cookie: #{cookie}\r\n"
signed_csrf = "#{signed}x-csrf-token: #{csrf}\r\n"

CASES = [
  ["200", "GET", "/posts/42", "token=SECRET-CANARY", signed, ""],
  ["HEAD", "HEAD", "/posts/42", "token=SECRET-CANARY", signed, ""],
  ["redirect", "POST", "/posts/42/go", "next=SECRET-CANARY", signed_csrf, ""],
  ["401", "POST", "/api/items", "pw=SECRET-CANARY", "", ""],
  ["403", "POST", "/api/items", "", signed, ""],
  ["404 unmatched", "GET", "/secret-path-999/SECRET-CANARY", "token=SECRET-CANARY", "", ""],
  ["404 not_found!", "GET", "/posts/999", "token=SECRET-CANARY", signed, ""],
  ["405", "DELETE", "/posts/42", "", signed_csrf, ""],
  ["halt 422", "POST", "/halt", "", signed_csrf, ""],
  ["500", "GET", "/boom", "pw=SECRET-CANARY", signed, ""],
  ["101 upgrade", "GET", "/ws", "token=SECRET-CANARY", ws_headers, ""],
  ["mounted", "GET", "/mounted/items/77", "", "", ""],
  ["splat", "GET", "/files/secret-file-123/SECRET-CANARY", "", "", ""],
  ["unknown method", "BREW", "/posts/42", "", "", ""]
]

def run_cases(cases)
  out = []
  cases.each do |label, method, path, query, head, body|
    $stdout.flush if label == "500"
    raw = ObsApp.serve(method, path, query, head, body, +"")
    $stdout.flush if label == "500"
    out << raw
  end
  out
end

puts "== baseline (absent observer)"
TICKS[0] = 0.0
baseline = run_cases(CASES)

# 2. Attach observer: verify hello, exact balance per case, phases, privacy, response parity.
puts "== observed"
sink = TraceObserver.new("s1")
ObsApp.observer = sink
check "observer getter", ObsApp.observer.equal?(sink), true
check "hello emitted", sink.events, ["s1:hello road:request,phase"]
sink.clear

TICKS[0] = 0.0
observed_responses = []
all_events = []
CASES.each_with_index do |c, idx|
  label, method, path, query, head, body = c
  sink.clear
  $stdout.flush if label == "500"
  raw = ObsApp.serve(method, path, query, head, body, +"")
  $stdout.flush if label == "500"
  observed_responses << raw
  check "response matches baseline (#{label})", raw == baseline[idx], true
  check "balanced single request (#{label})",
    [sink.requests_started, sink.requests_finished, sink.open_count, sink.orphans],
    [1, 1, 0, 0]
  puts "trace #{label}: #{sink.events.join(" | ")}"
  sink.events.each { |ev| all_events << ev }
end

# Privacy / redaction assertions: no concrete path IDs or secret canaries in any event.
joined = all_events.join("\n")
["SECRET-CANARY", "alice@example.com", "secret-path-999", "secret-file-123",
 "/posts/42", "/posts/999", "/mounted/items/77", "token=", "pw=", "BREW"].each do |forbidden|
  check "no leak of #{forbidden}", joined.include?(forbidden), false
end

# 3. Background callback after upgrade starts a separate root trace (depth 0).
sink.clear
bg = ObsApp.phase("ws.message") { "delivered" }
check "background phase return value", bg, "delivered"
check "background phase separate root trace", sink.events,
  ["s1:phase.start[d=0] ws.message", "s1:phase.finish[d=0] ok"]

# 4. Mid-request observer swap and detach.
sink_b = TraceObserver.new("s2")
sink.clear
SWAP_TARGETS[0] = sink_b
raw_swap = ObsApp.serve("GET", "/swap", "", "", "", +"")
check "swap response", body_of(raw_swap), "swapped"
check "old sink finishes in-flight request",
  [sink.requests_started, sink.requests_finished, sink.open_count, sink.orphans], [1, 1, 0, 0]
check "new sink only saw hello during swap", sink_b.events, ["s2:hello road:request,phase"]

sink.clear
sink_b.clear
ObsApp.serve("GET", "/ping", "", "", "", +"")
check "old sink sees nothing after swap", sink.events, []
check "new sink sees next request",
  [sink_b.requests_started, sink_b.requests_finished, sink_b.open_count, sink_b.orphans], [1, 1, 0, 0]

# Detach mid-request.
sink_b.clear
SWAP_TARGETS[0] = nil
ObsApp.serve("GET", "/swap", "", "", "", +"")
check "detached sink finishes in-flight request",
  [sink_b.requests_started, sink_b.requests_finished, sink_b.open_count, sink_b.orphans], [1, 1, 0, 0]
check "observer is nil after detach", ObsApp.observer, nil
sink_b.clear
ObsApp.serve("GET", "/ping", "", "", "", +"")
check "detached sink sees nothing on next request", sink_b.events, []

# 5. Nested serve across two apps sharing one observer.
sink.clear
ObsApp.observer = sink
InnerApp.observer = sink
sink.clear
nested_raw = ObsApp.serve("GET", "/call-inner", "", "", "", +"")
check "nested serve response", body_of(nested_raw), "outer:inner-88"
check "nested serve balanced",
  [sink.requests_started, sink.requests_finished, sink.open_count, sink.orphans], [1, 1, 0, 0]
puts "trace nested: #{sink.events.join(" | ")}"
check "nested serve no concrete id", sink.events.join("\n").include?("88"), false
InnerApp.observer = nil

# 6. Failing observer: errors isolated and counted, responses identical to baseline.
ObsApp.observer = nil
TICKS[0] = 0.0
fail_baseline = ObsApp.serve("GET", "/posts/42", "", signed, "", +"")
before_errors = ObsApp.observer_errors
ObsApp.observer = FailingObserver.new
TICKS[0] = 0.0
fail_observed = ObsApp.serve("GET", "/posts/42", "", signed, "", +"")
check "failing observer preserves response", fail_observed == fail_baseline, true
check "failing observer errors counted", ObsApp.observer_errors > before_errors, true
puts "failing observer_errors delta: #{ObsApp.observer_errors - before_errors}"

# 7. Recursive observer: calling App.serve from inside request_start and request_finish.
ObsApp.observer = nil
TICKS[0] = 0.0
rec_baseline_outer = ObsApp.serve("GET", "/posts/42", "", signed, "", +"")
TICKS[0] = 0.0
rec_baseline_inner = ObsApp.serve("GET", "/ping", "", "", "", +"")

rec = RecursiveObserver.new(ObsApp)
ObsApp.observer = rec
TICKS[0] = 0.0
rec_outer = ObsApp.serve("GET", "/posts/42", "", signed, "", +"")
check "recursive observer outer response intact", rec_outer == rec_baseline_outer, true
check "recursive observer inner calls ran", rec.inner_responses.length, 2
check "recursive observer inner responses intact",
  rec.inner_responses.all? { |r| r == rec_baseline_inner }, true
puts "trace recursive: #{rec.events.join(" | ")}"

ObsApp.observer = nil
puts $failures.zero? ? "api observer: all checks passed" : "api observer: #{$failures} failed"
exit($failures.zero? ? 0 : 1)

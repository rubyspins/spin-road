# The order of one request's steps, as an app sees it (docs/contract.md, "Request
# order"). x-trace records each step; mutations counts route side effects; the session
# store counts loads and saves. Two apps declare the same auth filter and
# csrf_protection in both orders, because the order of declaration is the order of
# running: a common order answers a signed-out write 401 and a signed-in one with
# a missing or wrong token 403, and the other order answers both 403.
#
# The server's body limit (max_body:) runs before any of this, in Road::Server or
# Road.call, and is in probes/body_limit.rb and probes/rack/request_order.rb.
require_relative "../../lib/road"
require_relative "../../lib/road/session"
require_relative "support"

SECRET = "request-order-probe-secret-0123456789abcdef"
$mutations = 0
$loads = 0
$saves = 0

def trace(step)
  res = Road::CURRENT.res
  current = res["x-trace"]
  res["x-trace"] = current.nil? || current.empty? ? step : "#{current},#{step}"
end

# The signed-cookie store, counting: the session loads on first use and saves once,
# after everything else, unless the answer is a 5xx.
class CountingCookies < Road::SignedCookies
  def load_session(ctx)
    $loads += 1
    trace "session-load"
    super
  end

  def save_session(ctx)
    $saves += 1
    trace "session-save"
    super
  end
end

UNSAFE = %w[POST PUT PATCH DELETE].freeze

# The sign-in check, then CSRF.
class AuthFirst < Road
  default_headers "x-frame-options" => "DENY"

  around do |_req, rest|
    trace "around-out:in"
    rest.call
    trace "around-out:out"
  end

  around "/api" do |_req, rest|
    trace "around-api:in"
    rest.call
    trace "around-api:out"
  end

  around "/api/early" do |_req, _rest|
    trace "around-early:answers"
    Road::CURRENT.res.text("answered by the around block")
  end

  around "/api/twice" do |_req, rest|
    rest.call
    rest.call
  end

  before "/api" do
    trace "auth"
    halt 401, { error: "unauthorized" } if UNSAFE.include?(request_method) && session["user"].nil?
  end
  csrf_protection
  before { trace "before" }
  after { trace "after" }

  not_found do
    trace "not-found"
    { error: "not_found" }
  end

  error do |e|
    trace "error"
    { error: e.message }
  end

  get "/login" do
    trace "handler"
    session["user"] = "7"
    text csrf_token
  end

  get "/api/items" do
    trace "handler"
    { items: $mutations }
  end

  post "/api/items" do
    trace "handler"
    $mutations += 1
    set_header "x-route", "kept"
    set_cookie "pref", "dark"
    status 201
    { created: $mutations }
  end

  post "/api/redirect" do
    trace "handler"
    redirect "/api/items", 303
  end

  post "/api/halt" do
    trace "handler"
    halt 409, { error: "conflict" }
  end

  post "/api/boom" do
    trace "handler"
    session["changed"] = "yes"
    raise "handler broke"
  end

  post "/api/early" do
    trace "handler"
    $mutations += 1
  end

  post "/api/twice" do
    trace "handler"
    $mutations += 1
    { created: $mutations }
  end
end
AuthFirst.router.store = CountingCookies.new(SECRET, "road.session", nil, false)

# The other order: CSRF first, so a signed-out write never reaches the sign-in check.
class CsrfFirst < Road
  csrf_protection
  before "/api" do
    trace "auth"
    halt 401, { error: "unauthorized" } if UNSAFE.include?(request_method) && session["user"].nil?
  end
  before { trace "before" }

  get "/login" do
    session["user"] = "7"
    text csrf_token
  end

  post "/api/items" do
    trace "handler"
    $mutations += 1
    { created: $mutations }
  end
end
CsrfFirst.router.store = CountingCookies.new(SECRET, "road.session", nil, false)

# The cookie a response sets, as a request sends it back.
def session_cookie(raw)
  raw.split("\r\n").each do |line|
    next unless line.start_with?("set-cookie: road.session=")

    return line[12, line.length - 12].split(";")[0]
  end
  ""
end

def body_of(raw) = raw[raw.index("\r\n\r\n") + 4, raw.bytesize]

def visit(app, label, method, target, head = "", body = "")
  mutations = $mutations
  loads = $loads
  saves = $saves
  show(app, label, method, target, head, body)
  puts "  mutations #{$mutations - mutations}, session loads #{$loads - loads}, saves #{$saves - saves}"
end

[AuthFirst, CsrfFirst].each do |app|
  puts "== #{app}"
  login = app.serve("GET", "/login", "", "", "", +"")
  cookie = session_cookie(login)
  token = body_of(login)
  signed = "cookie: #{cookie}\r\n"
  visit app, "signed-out write", "POST", "/api/items"
  visit app, "signed-in, no token", "POST", "/api/items", signed
  visit app, "signed-in, wrong token", "POST", "/api/items", "#{signed}x-csrf-token: nope\r\n"
  visit app, "signed-in, token header", "POST", "/api/items", "#{signed}x-csrf-token: #{token}\r\n"
  next unless app == AuthFirst

  ok = "#{signed}x-csrf-token: #{token}\r\n"
  visit app, "signed-in, token field", "POST", "/api/items",
    "#{signed}content-type: application/x-www-form-urlencoded\r\n", "_csrf=#{token}"
  visit app, "signed-out read", "GET", "/api/items"
  visit app, "HEAD", "HEAD", "/api/items"
  visit app, "redirect", "POST", "/api/redirect", ok
  visit app, "halt", "POST", "/api/halt", ok
  $stdout.flush
  visit app, "exception", "POST", "/api/boom", ok
  $stdout.flush
  visit app, "404 inside /api", "GET", "/api/nowhere"
  visit app, "404 write inside /api", "POST", "/api/nowhere", ok
  visit app, "405", "DELETE", "/api/items", ok
  visit app, "around answers itself", "POST", "/api/early", ok
  visit app, "around calls rest twice", "POST", "/api/twice", ok
  visit app, "outside /api", "GET", "/elsewhere"
end

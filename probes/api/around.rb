# around filters: order with before/after, scopes, short circuits (halt, redirect,
# writing the response), 404/405, HEAD, errors in the route and in a filter, a second
# call of the continuation, and mounted apps. x-trace records the order; $hits counts
# route runs, so a denied request is seen never to reach its route.
require_relative "../../lib/road"
require_relative "support"

$hits = 0

def trace(step)
  res = Road::CURRENT.res
  current = res["x-trace"]
  res["x-trace"] = current.nil? || current.empty? ? step : "#{current},#{step}"
end

class Inner < Road
  around do |_req, rest|
    trace "mounted-in"
    rest.call
    trace "mounted-out"
  end

  get "/ping" do
    $hits += 1
    trace "mounted-route"
    text "pong"
  end
end

class AroundApp < Road
  default_headers "x-frame-options" => "DENY"

  around do |_req, rest|
    trace "outer-in"
    res = rest.call
    trace "outer-out"
    res["x-source"] = "road"
    res
  end

  around "/api" do |req, rest|
    trace "api-in"
    halt 401, { error: "unauthorized" } unless req.header("x-token") == "secret"
    rest.call
    trace "api-out"
  end

  around "/twice" do |_req, rest|
    rest.call
    rest.call
    trace "twice-out"
  end

  around "/fail-in-filter" do |_req, rest|
    rest.call
    raise "filter broke"
  end

  around "/answer" do |_req, _rest|
    trace "answered"
    Road::CURRENT.res.text("from the filter")
  end

  around "/go" do |_req, _rest|
    redirect "/elsewhere"
  end

  before { trace "before" }
  after { trace "after" }

  get "/api/items" do
    $hits += 1
    trace "route"
    { items: [1] }
  end

  get "/plain" do
    $hits += 1
    trace "route"
    text "plain"
  end

  get "/twice" do
    $hits += 1
    trace "route"
    text "once"
  end

  get "/boom" do
    $hits += 1
    raise "route broke"
  end

  get "/fail-in-filter" do
    $hits += 1
    text "never seen"
  end

  get("/answer") { $hits += 1 }
  get("/go") { $hits += 1 }

  mount "/inner", Inner
end

def visit(label, method, target, head = "")
  before = $hits
  show(AroundApp, label, method, target, head)
  puts "  route runs: #{$hits - before}"
end

visit "scoped, authorized", "GET", "/api/items", "x-token: secret\r\n"
visit "scoped, denied", "GET", "/api/items"
visit "outside the scope", "GET", "/plain"
visit "prefix is a segment", "GET", "/apiary"
visit "405", "POST", "/plain"
visit "HEAD", "HEAD", "/plain"
$stdout.flush
visit "route error", "GET", "/boom"
$stdout.flush
visit "filter error after the route", "GET", "/fail-in-filter"
$stdout.flush
visit "continuation called twice", "GET", "/twice"
visit "filter answers itself", "GET", "/answer"
visit "filter redirects", "GET", "/go"
visit "mounted app", "GET", "/inner/ping"

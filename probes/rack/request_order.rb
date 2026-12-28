# CRuby only: where Rack middleware sits around Road's own steps (docs/contract.md,
# "Request order"). Middleware in config.ru wraps Road.call from outside: it runs before
# the body limit, sees the response after the session is saved, and is never part of a
# native binary (road build refuses config.ru middleware). probes/api/request_order.rb
# has the steps inside Road on both runtimes. Run: ruby probes/rack/request_order.rb
require "stringio"
require_relative "../../lib/road"
require_relative "../../lib/road/session"

$events = []

class Outer
  def initialize(app) = @app = app

  def call(env)
    $events << "middleware:in"
    status, headers, body = @app.call(env)
    $events << "middleware:out #{status} cookie=#{headers.key?("set-cookie")}"
    [status, headers, body]
  end
end

class Counting < Road::SignedCookies
  def load_session(ctx)
    $events << "session-load"
    super
  end

  def save_session(ctx)
    $events << "session-save"
    super
  end
end

class RackOrder < Road
  around do |_req, rest|
    $events << "around:in"
    rest.call
    $events << "around:out"
  end
  before { $events << "before" }
  after { $events << "after" }

  post "/upload", max_body: 8 do
    $events << "handler"
    session["seen"] = "1"
    { bytes: body.bytesize }
  end

  get "/stream" do
    $events << "handler"
    text "streamed"
  end
end
RackOrder.router.store = Counting.new("rack-order-probe-secret-0123456789abcdef", "road.session", nil, false)

APP = Outer.new(RackOrder)

def call(label, method, path, body = "")
  $events = []
  env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => "",
         "rack.input" => StringIO.new(body), "CONTENT_LENGTH" => body.bytesize.to_s }
  status, _headers, chunks = APP.call(env)
  text = +""
  chunks.each { |chunk| text << chunk }
  puts "#{label}: #{status} #{text}"
  puts "  #{$events.join(", ")}"
end

call "within the body limit", "POST", "/upload", "12345678"
call "over the body limit", "POST", "/upload", "123456789"
call "a read", "GET", "/stream"
call "no route", "GET", "/nowhere"

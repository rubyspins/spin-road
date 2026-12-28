# halt, redirect, not_found!, the not_found and error handlers, before/after filters.
require_relative "../../lib/road"
require_relative "support"

class HooksApp < Road
  before do
    set_header "x-trace", "b1"
  end

  before "/admin" do
    halt 401, "Sign in first" unless header("x-user") == "ada"
  end

  after do
    set_header "x-trace", "#{res["x-trace"]},a1"
  end

  after "/admin" do
    set_header "x-trace", "#{res["x-trace"]},a-admin"
  end

  get "/" do
    text "home"
  end

  get "/admin" do
    text "admin home"
  end

  get "/admin/stats" do
    html "<b>stats</b>"
  end

  get "/administrator" do
    text "not under /admin"
  end

  get "/halt/:code" do |code|
    set_header "x-trace", "#{res["x-trace"]},route"
    halt code.to_i
  end

  get "/halt-html" do
    html "<p>kept type</p>"
    halt 403, "<p>no</p>"
  end

  get "/go" do
    redirect "/there"
    text "never"
  end

  get "/go-303" do
    redirect "/there", 303
  end

  get "/posts/:id" do |id|
    not_found! unless id == "1"
    text "post 1"
  end

  get "/boom" do
    raise ArgumentError, "boom"
  end

  get "/rescued" do
    halt 202, "halt passes through rescue => e"
  rescue StandardError => e
    text "swallowed #{e.message}"
  end

  not_found do
    html "<h1>Nothing at #{Road.h(path)}</h1>"
  end

  error do |e|
    status 503 if e.is_a?(ArgumentError)
    text "Sorry: #{e.message}"
  end
end

# No handlers: the defaults.
class PlainApp < Road
  get "/boom" do
    raise "plain boom"
  end

  get "/halt" do
    halt 418
  end
end

# Handlers that fail themselves.
class BrokenHandlersApp < Road
  get "/boom" do
    raise "first"
  end

  error do |_e|
    raise "second"
  end

  not_found do
    not_found!
  end
end

show HooksApp, "root", "GET", "/"
show HooksApp, "admin denied", "GET", "/admin"
show HooksApp, "admin denied deep", "GET", "/admin/stats"
show HooksApp, "admin allowed", "GET", "/admin/stats", "X-User: ada"
show HooksApp, "prefix is a segment", "GET", "/administrator"
show HooksApp, "halt 204", "GET", "/halt/204"
show HooksApp, "halt 409", "GET", "/halt/409"
show HooksApp, "halt keeps content type", "GET", "/halt-html"
show HooksApp, "redirect", "GET", "/go"
show HooksApp, "redirect 303", "GET", "/go-303"
show HooksApp, "not_found!", "GET", "/posts/2"
show HooksApp, "found", "GET", "/posts/1"
show HooksApp, "unmatched path", "GET", "/nope/<x>"
show HooksApp, "405 keeps default", "POST", "/"
show HooksApp, "error handler", "GET", "/boom"
show HooksApp, "halt is not a StandardError", "GET", "/rescued"
show PlainApp, "plain error", "GET", "/boom"
show PlainApp, "plain 404", "GET", "/x"
show PlainApp, "plain halt", "GET", "/halt"
show BrokenHandlersApp, "error handler raises", "GET", "/boom"
show BrokenHandlersApp, "not_found handler halts into itself", "GET", "/x"

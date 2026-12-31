# default_headers: on every response, 404/405/500 and halts included; a route,
# filter or handler can overwrite them.
require_relative "../../lib/road"
require_relative "support"

class DefaultsApp < Road
  default_headers "x-frame-options" => "DENY", "X-Content-Type-Options" => "nosniff"
  default_headers "x-frame-options" => "SAMEORIGIN" # a later call replaces a name

  get "/" do
    text "home"
  end

  get "/embed" do
    set_header "x-frame-options", "ALLOW-FROM https://example.com"
    text "embeddable"
  end

  get "/bare" do
    res.headers.delete("x-content-type-options")
    text "no nosniff"
  end

  get "/boom" do
    set_header "x-frame-options", "lost in the reset"
    raise ArgumentError, "boom"
  end

  get "/halt" do
    halt 403, "no"
  end

  get "/gone" do
    not_found!
  end
end

# Sets nothing: Road's own two.
class PlainApp < Road
  get "/" do
    text "plain"
  end
end

class RemovedApp < Road
  default_headers "X-Frame-Options" => nil, "x-never-set" => nil

  get "/" do
    text "embeddable"
  end
end

class HandledApp < Road
  default_headers "x-frame-options" => "DENY"

  get "/boom" do
    raise ArgumentError, "boom"
  end

  error do |e|
    status 503
    text "handled #{e.message}"
  end

  not_found do
    set_header "x-content-type-options", "from not_found"
    text "nothing here"
  end
end

show(DefaultsApp, "GET / (defaults)", "GET", "/")
show(DefaultsApp, "HEAD / (defaults)", "HEAD", "/")
show(DefaultsApp, "GET /embed (route overrides)", "GET", "/embed")
show(DefaultsApp, "GET /bare (route deletes)", "GET", "/bare")
show(DefaultsApp, "GET /missing (404)", "GET", "/missing")
show(DefaultsApp, "POST / (405)", "POST", "/")
show(DefaultsApp, "GET /boom (500 restores defaults)", "GET", "/boom")
show(DefaultsApp, "GET /halt (403)", "GET", "/halt")
show(DefaultsApp, "GET /gone (not_found!)", "GET", "/gone")
show(PlainApp, "GET / (Road's own)", "GET", "/")
show(PlainApp, "GET /missing (Road's own on a 404)", "GET", "/missing")
show(RemovedApp, "GET / (nil removes one)", "GET", "/")
show(HandledApp, "GET /boom (error handler)", "GET", "/boom")
show(HandledApp, "GET /nope (not_found handler)", "GET", "/nope")
status, headers, _parts = DefaultsApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/missing", "QUERY_STRING" => "" })
puts "rack GET /missing: #{status} x-frame-options=#{headers["x-frame-options"]} x-content-type-options=#{headers["x-content-type-options"]}"

response = Road::Response.new
response["X-Count"] = 42
p [response["x-COUNT"], response["missing"]]
response.reset
p response["x-count"]

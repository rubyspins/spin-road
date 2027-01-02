# Roda json-plugin semantics: a route, not_found or error block that returns a Hash or
# Array answers it as JSON when it wrote no body; halt takes a Hash or Array body too.
require_relative "../../lib/road"
require_relative "support"

class ReturnsApp < Road
  default_headers "content-type" => "application/json", "x-frame-options" => "deny"

  get "/hash" do
    { "id" => 1, "name" => "Ada", "tags" => %w[a b], "ok" => true, "none" => nil }
  end

  get "/symbols" do
    { error: "not_found", count: 2 }
  end

  get "/array" do
    status 201
    [1, 2.5, "three"]
  end

  get "/written" do
    text "explicit body wins"
    { "ignored" => true }
  end

  get "/string" do
    set_header "x-trace", "returned a String" # not sent either way; probes/tools/unsent_string.rb has the warning
    "returned a String"
  end

  get "/halt/:code" do |code|
    halt code.to_i, { error: "nope", code: code.to_i }
    { "never" => true }
  end

  get "/halt-text" do
    halt 409, "plain conflict"
  end

  get "/halt-array" do
    halt 422, ["title is required", "body is too long"]
  end

  get "/boom" do
    raise ArgumentError, "boom"
  end

  not_found do
    { error: "Not found" }
  end

  error do |e|
    { error: "Internal server error", kind: e.class.name }
  end
end

show(ReturnsApp, "GET /hash", "GET", "/hash")
show(ReturnsApp, "GET /symbols", "GET", "/symbols")
show(ReturnsApp, "GET /array", "GET", "/array")
show(ReturnsApp, "HEAD /array", "HEAD", "/array")
show(ReturnsApp, "GET /written", "GET", "/written")
show(ReturnsApp, "GET /string", "GET", "/string")
show(ReturnsApp, "GET /halt/404", "GET", "/halt/404")
show(ReturnsApp, "GET /halt-text (default content-type kept)", "GET", "/halt-text")
show(ReturnsApp, "GET /halt-array", "GET", "/halt-array")
show(ReturnsApp, "GET /missing (not_found Hash)", "GET", "/missing")
show(ReturnsApp, "GET /boom (error Hash)", "GET", "/boom")
status, headers, parts = ReturnsApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/symbols", "QUERY_STRING" => "" })
puts "rack GET /symbols: #{status} #{headers["content-type"]} #{parts.join}"

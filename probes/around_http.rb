# around filters over real HTTP (probes/around_http_check.rb): an auth wrapper on /api
# that denies before the route, a timing-style header on every response, and a
# per-request value that must not leak into the next request.
require_relative "../lib/road"
require_relative "../lib/road/server"

class AroundHttp < Road
  around do |_req, rest|
    res = rest.call
    res["x-wrapped"] = "yes"
    res
  end

  around "/api" do |req, rest|
    user = req.header("x-token") == "secret" ? "ada" : ""
    halt 401, { error: "unauthorized" } if user.empty?
    res = rest.call
    res["x-user"] = user
    res
  end

  get "/api/count" do
    $count = ($count || 0) + 1
    { count: $count }
  end

  get "/open" do
    text "open"
  end
end

Road::Server.from_env(AroundHttp.handler).run

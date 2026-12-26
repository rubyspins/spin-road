# Server under test for probes/rate_limit_http_check.rb:
# - client_ip resolved lazily without request_ids (single-threaded & threaded)
# - per-process counts across WORKERS=2
# - thread-safe counts under THREADS=4 (road/threads)
require_relative "../lib/road"
require_relative "../lib/road/server"
require_relative "../lib/road/threads"
require_relative "../lib/road/rate_limit"

class RateLimitServerApp < Road
  get "/who" do
    text "ip=#{client_ip} remote=#{req.remote_addr.inspect} pid=#{Process.pid}"
  end

  post "/hit" do
    rate_limit "hit", to: 2, within: 60
    text "ok pid=#{Process.pid}"
  end

  post "/concurrent" do
    rate_limit "concurrent", to: 5, within: 60, by: "shared"
    text "ok"
  end
end

Road::Server.from_env(RateLimitServerApp.handler).run

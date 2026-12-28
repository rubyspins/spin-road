# Per-route body limits over real HTTP (probes/body_limit_check.rb): /upload takes up to
# 3000 bytes, /big up to 2 MiB (spooled to disk above 1 MiB), everything else MAX_BODY
# (the check sets 1000). $runs counts route runs, so a refused body is seen never to
# reach its route; GET /runs reports it.
require_relative "../lib/road"
require_relative "../lib/road/server"

$runs = 0

class Limits < Road
  before { $runs += 1 if request_method == "POST" && path != "/runs" }

  post "/upload", max_body: 3000 do
    file = upload("file")
    { route: "upload", bytes: body.bytesize, file: file ? file.size : 0 }
  end

  post "/big", max_body: 2 * 1024 * 1024 do
    spooled = Road::CURRENT.req.body_path
    { route: "big", bytes: spooled ? File.size(spooled) : body.bytesize, spooled: !spooled.nil? }
  end

  post "/other" do
    { route: "other", bytes: body.bytesize }
  end

  get "/upload" do
    { route: "get upload" }
  end

  get "/runs" do
    { runs: $runs }
  end
end

Road::Server.from_env(Limits.handler).run

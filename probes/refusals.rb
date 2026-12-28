# A server that refuses bodies over 1000 bytes, driven by probes/refusals_check.rb.
require_relative "../lib/road"
require_relative "../lib/road/server"
require_relative "../lib/road/threads"

class Refusals < Road
  post("/upload", max_body: 1000) { { bytes: body.bytesize } }
  get("/") { { ok: true } }
end

Road::Server.from_env(Refusals.handler).run

# A server at its open-file limit, driven by probes/open_files_check.rb.
require_relative "../lib/road"
require_relative "../lib/road/server"
require_relative "../lib/road/threads"

class OpenFiles < Road
  get("/") { { ok: true } }
end

Road::Server.from_env(OpenFiles.handler).run

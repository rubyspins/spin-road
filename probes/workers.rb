# Server under test for probes/workers_check.rb: which worker answers.
require_relative "../lib/road"
require_relative "../lib/road/server"
require_relative "../lib/road/threads"

class WorkersApp < Road
  get("/pid") { text Process.pid.to_s }
end

Road::Server.from_env(WorkersApp.handler).run

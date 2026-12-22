# Server under test for probes/loop_routes_check.rb: on: :loop routes.
#
# A route marked on: :loop runs on the event loop instead of a pool thread. The same
# dispatch runs either way, so filters, sessions, params, errors and 404s must behave
# the same; only the hand-off is gone. A route that streams, sends a file or upgrades
# still runs once, on the loop, and the pool finishes its reply.
require_relative "../lib/road"
require_relative "../lib/road/session"
require_relative "../lib/road/server"
require_relative "../lib/road/threads"

SECRET = "0123456789abcdef0123456789abcdef-loop-routes-probe"

class LoopRoutesApp < Road
  sessions secret: SECRET

  # Which thread served it. A pool thread carries the name the pool gave it; the loop
  # is every other thread, which after a fork is the worker's own main thread.
  class << self
    def where = Thread.current[:road_pool_worker] ? "pool" : "loop"
  end

  before { set_header "x-before", "ran" }
  after { set_header "x-after", "ran" }

  get("/loop", on: :loop) { text "loop #{where}" }
  get("/pool", on: :pool) { text "pool #{where}" }
  get("/default") { text "default #{where}" }

  # Params, including typed ones, reach a loop route unchanged.
  get("/loop/:id(int)/:name", on: :loop) { |id, name| text "#{where} #{id.class} #{id} #{name} #{params["name"]}" }
  get("/loop/query", on: :loop) { text "#{where} #{query["a"]}" }

  # The session is read and written as usual.
  get("/loop/session", on: :loop) do
    session["seen"] = (session["seen"].to_i + 1).to_s
    text "#{where} #{session["seen"]}"
  end

  get("/pool/session", on: :pool) do
    session["seen"] = (session["seen"].to_i + 1).to_s
    text "#{where} #{session["seen"]}"
  end

  # An error answers 500 through the normal path, not by killing the loop.
  get("/loop/boom", on: :loop) { raise "boom" }

  # halt and 404 from a loop route.
  get("/loop/halt", on: :loop) { halt 403, "no" }

  # The pool finishes these, but the route must run once: RUNS counts each run.
  RUNS = []
  get("/loop/stream", on: :loop) { RUNS << "stream"; stream { |w| w.write("a"); w.write("b") } }
  post("/loop/file", on: :loop) { RUNS << "file"; res.send_path("text/plain", ENV.fetch("PROBE_FILE")) }

  get("/runs") { text RUNS.sort.join(",") }

  # Not a StandardError, so it escapes the router: a 500, and the process lives on.
  get("/loop/fatal", on: :loop) { raise NotImplementedError, "fatal" }

  # Holds the loop long enough to show which connections wait (see the workers case).
  get("/loop/stall", on: :loop) { sleep 1.0; text "stalled" }

  # Slow on the loop: the server says so once, not on every request.
  get("/loop/slow", on: :loop) { sleep 0.02; text "slow #{where}" }

  # A slow pool route must not hold up a loop route.
  get("/slow") { sleep 0.4; text "slow" }

  # POST on the loop, with a body.
  post("/loop/echo", on: :loop) { text "#{where} #{form["a"]}" }

  # A body big enough to spool to disk reaches a loop route exactly as it reaches a
  # pool one, and its temp file is cleaned up the same way. (body itself reads empty
  # for a spooled request on both paths: see road-spooled-body-reads-empty.md.)
  post("/loop/big", max_body: 1024 * 1024, on: :loop) { text "#{where} #{body.bytesize} spooled=#{!req.body_path.nil?}" }
  post("/pool/big", max_body: 1024 * 1024, on: :pool) { text "#{where} #{body.bytesize} spooled=#{!req.body_path.nil?}" }

  # on: on update registers both PATCH and PUT.
  update("/loop/both", on: :loop) { text "#{where} #{request_method}" }
end

Road::Server.from_env(LoopRoutesApp.handler).run

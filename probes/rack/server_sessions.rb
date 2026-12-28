# CRuby only: server-side sessions under overlapping Rack calls. Ada's request parks
# after loading her session while Bob's request, on another thread, logs in and
# changes his; Ada's then resumes and must still see her own account and save into her
# own session. Run: ruby probes/rack/server_sessions.rb
require "timeout"
require_relative "../../lib/road/server_sessions"

LIMIT = 5
ENTERED = Queue.new
RESUME = Queue.new
STORE_BACKEND = Road::MemorySessions.new

class Site < Road
  STORE = server_sessions STORE_BACKEND

  get "/login/:name" do |name|
    login_session(name)
    session["name"] = name
    text "in"
  end

  get "/touch" do
    before = session_account
    if params["park"]
      ENTERED << true
      Timeout.timeout(LIMIT) { RESUME.pop }
    end
    session["touched"] = before
    text "#{before} #{session_account} #{session["name"]}"
  end
end

def call(target, cookie = nil)
  path, query = target.split("?", 2)
  env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => query || "" }
  env["HTTP_COOKIE"] = cookie if cookie
  status, headers, body = Site.call(env)
  sid = Array(headers["set-cookie"]).join("\n").split("\n").find { |c| c.start_with?("road.sid=") }
  [status, sid ? sid.split(";")[0] : nil, body.join]
end

$failures = 0
def check(label, actual, expected)
  ok = actual == expected
  $failures += 1 unless ok
  puts "#{ok ? "ok  " : "FAIL"} #{label}#{": #{actual.inspect}, expected #{expected.inspect}" unless ok}"
end

ada = call("/login/ada")[1]
check "ada logged in", ada.to_s.length, "road.sid=".length + 43
waiting = Thread.new { call("/touch?park=1", ada) }
Timeout.timeout(LIMIT) { ENTERED.pop }
bob_status, bob, = call("/login/bob")
check "bob logs in while ada's request is parked", [bob_status, bob != ada], [200, true]
check "bob's request sees bob", call("/touch", bob)[2], "bob bob bob"
RESUME << true
check "ada's request still sees ada", Timeout.timeout(LIMIT) { waiting.value }[2], "ada ada ada"
digest = ->(cookie) { Site::STORE.digest(cookie.split("=", 2)[1]) }
check "ada's save went to ada's session", JSON.parse(STORE_BACKEND.session_read(digest.call(ada), Time.now.to_i).data)["touched"], "ada"
check "bob's session untouched by ada", JSON.parse(STORE_BACKEND.session_read(digest.call(bob), Time.now.to_i).data)["touched"], "bob"
check "no context left on the main thread", Thread.current[:road_context], nil
puts $failures.zero? ? "rack server sessions: all checks passed" : "rack server sessions: #{$failures} failed"
exit($failures.zero? ? 0 : 1)

# CRuby only: two overlapping Rack requests can each renew the same signed cookie.
require "timeout"
require_relative "../../lib/road/session"

CLOCK = Road::ManualClock.new(1_800_000_000)
ENTERED = Queue.new
RESUME = Queue.new
LIMIT = 10

class RackRenewal < Road
  STORE = sessions secret: "rack-renewal-probe-secret-0123456789abcdef",
                   max_age: 100, renew: 20, clock: CLOCK

  get "/start" do
    session["name"] = "Ada"
    text "signed in"
  end

  get "/read" do
    name = session.fetch("name", "empty")
    if params["park"]
      ENTERED << true
      Timeout.timeout(LIMIT) { RESUME.pop }
    end
    text "#{name} #{session.fetch("name", "empty")}"
  end
end

def call(path, cookie = nil, query = "")
  env = {"REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => query}
  env["HTTP_COOKIE"] = cookie if cookie
  status, headers, body = RackRenewal.call(env)
  [status, body.join, headers["set-cookie"]&.split(";", 2)&.first]
end

def check(label, actual, expected)
  raise "#{label}: got #{actual.inspect}, expected #{expected.inspect}" unless actual == expected
  puts "ok #{label}"
end

status, body, original = call("/start")
check "initial request issued a cookie", [status, body, !original.nil?], [200, "signed in", true]
CLOCK.advance(20)

waiting = Thread.new { call("/read", original, "park=1") }
Timeout.timeout(LIMIT) { ENTERED.pop }
status, body, first = call("/read", original)
check "second request renewed while the first was parked", [status, body, !first.nil?, first != original],
      [200, "Ada Ada", true, true]

CLOCK.advance(1)
RESUME << true
status, body, second = Timeout.timeout(LIMIT) { waiting.value }
check "parked request kept its session and issued its own renewal",
      [status, body, !second.nil?, second != original, second != first], [200, "Ada Ada", true, true, true]

check "first replacement reads without another renewal", call("/read", first), [200, "Ada Ada", nil]
check "second replacement reads without another renewal", call("/read", second), [200, "Ada Ada", nil]

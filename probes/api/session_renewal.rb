# Exercise renewal over simulated time, with deterministic signed cookie values.
require_relative "../../lib/road/session"

RENEW_SECRET = "0123456789abcdef0123456789abcdef-renewal"
RENEW_CLOCK = Road::ManualClock.new(1_800_000_000)
LEGACY_STORE = Road::SignedCookies.new(RENEW_SECRET, "road.session", 100, true)

class RenewalApp < Road
  STORE = sessions secret: RENEW_SECRET, max_age: 100, renew: 20, secure: true,
                   legacy_cutoff: 1_800_000_020, clock: RENEW_CLOCK

  get("/write") do
    session["n"] = (session.fetch("n", "0").to_i + 1).to_s
    text session["n"]
  end

  get("/read") { text session.fetch("n", "empty") }
  get("/unused") { text "no session" }

  get("/error") do
    session["n"] = "error"
    halt 500, "error"
  end

  get("/clear") do
    session.clear
    text "cleared"
  end

  get("/nested") do
    n = session.fetch("n", "empty")
    legacy = LEGACY_STORE.encode('{"n":"inner"}')
    RenewalApp.serve("GET", "/read", "", "Cookie: road.session=#{legacy}", "", +"")
    text n
  end
end

def renewal_visit(label, path, cookie = "")
  headers = cookie.empty? ? "" : "Cookie: road.session=#{cookie}"
  raw = RenewalApp.serve("GET", path, "", headers, "", +"")
  head, body = raw.split("\r\n\r\n", 2)
  lines = head.split("\r\n")
  set_cookie = lines.find { |line| line.start_with?("set-cookie: ") }
  cache_control = lines.find { |line| line.start_with?("cache-control: ") }
  puts [label, lines[0], body, set_cookie || "-", cache_control || "-"].join(" | ")
  set_cookie ? set_cookie.split(";", 2)[0].delete_prefix("set-cookie: road.session=") : ""
end

legacy = LEGACY_STORE.encode('{"n":"1"}')
renewal_visit("no session use", "/unused", legacy)
renewal_visit("empty session", "/read")
renewal_visit("forged session", "/read", legacy + "x")
renewal_visit("signed but malformed lifetime", "/read", LEGACY_STORE.encode('[1,"forever",{"n":"1"}]'))
migrated = renewal_visit("legacy upgrades on read", "/read", legacy)
puts "decode returns the session: #{RenewalApp::STORE.decode(migrated) == {"n" => "1"}}"
RENEW_CLOCK.advance(19)
renewal_visit("one second before renewal", "/read", migrated)
renewal_visit("nested request keeps the outer issue time", "/nested", migrated)
renewal_visit("legacy still upgrades a second before cutoff", "/read", legacy)
RENEW_CLOCK.advance(1)
renewal_visit("legacy rejected at cutoff", "/read", legacy)
puts "decode rejects legacy at cutoff: #{RenewalApp::STORE.decode(legacy).nil?}"
no_cutoff = Road::SignedCookies.new(RENEW_SECRET, "road.session", 100, true, 20, RENEW_CLOCK)
puts "legacy still works without a cutoff: #{no_cutoff.decode(legacy) == {"n" => "1"}}"
immediate = Road::SignedCookies.new(RENEW_SECRET, "road.session", 100, true, 20, RENEW_CLOCK, 0)
puts "zero cutoff rejects legacy immediately: #{immediate.decode(legacy).nil?}"
renewal_visit("5xx skips renewal and writes", "/error", migrated)
renewed = renewal_visit("renewal at the interval", "/read", migrated)
renewal_visit("renewed cookie needs no immediate refresh", "/read", renewed)
RENEW_CLOCK.advance(1)
written = renewal_visit("changes save inside the interval", "/write", renewed)
renewal_visit("clear deletes the cookie", "/clear", written)
RENEW_CLOCK.advance(79)
renewal_visit("old copy expires at its own deadline", "/read", migrated)
active = renewal_visit("renewed copy outlives the old deadline", "/read", renewed)
RENEW_CLOCK.advance(20)
renewal_visit("renewed copy also expires at its deadline", "/read", renewed)
renewal_visit("active copy still works", "/read", active)
RENEW_CLOCK.advance(80)
renewal_visit("expired cookie can start a fresh session", "/write", active)

begin
  Road::SignedCookies.new(RENEW_SECRET, "road.session", nil, true, 20)
rescue ArgumentError => e
  puts e.message
end
[0, 20, 1.5].each do |interval|
  begin
    Road::SignedCookies.new(RENEW_SECRET, "road.session", 20, true, interval)
  rescue ArgumentError => e
    puts e.message
  end
end

begin
  Road::SignedCookies.new(RENEW_SECRET, "road.session", 100, true, nil, RENEW_CLOCK, 0)
rescue ArgumentError => e
  puts e.message
end
begin
  Road::SignedCookies.new(RENEW_SECRET, "road.session", 100, true, 20, RENEW_CLOCK, -1)
rescue ArgumentError => e
  puts e.message
end

class CustomDecoder < Road::SignedCookies
  def decode(_value) = {"n" => "custom"}
end

class CustomSessionApp < Road
  router.store = CustomDecoder.new(RENEW_SECRET, "road.session", nil, false)
  get("/read") { text session.fetch("n", "empty") }
end

response = CustomSessionApp.serve("GET", "/read", "", "Cookie: road.session=custom", "", +"")
puts "existing store can override decode: #{response.split("\r\n\r\n", 2)[1]}"

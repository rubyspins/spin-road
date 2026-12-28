# Parity probe for road/rate_limit and client_ip spoofing resistance:
# under/over limit, Retry-After, window reset, two keys (by:), asking without halting
# and custom block redirect, forged X-Forwarded-For with non-proxy peer and unknown peer,
# proxy peer honoring X-Forwarded-For, bounded memory under flood (blocked key never reset),
# a new visitor when every slot is blocked, long keys, IPv6 networks and ports.
# Uses a movable clock, never sleep.
require_relative "../../lib/road"
require_relative "../../lib/road/rate_limit"
require_relative "../../lib/road/testing"

CLOCK = [1000.0]

class RateLimitApp < Road
  rate_limits max_keys: 20, clock: -> { CLOCK[0] }

  before "/api" do
    rate_limit "api", to: 2, within: 60, by: header("x-account")
  end

  post "/login" do
    rate_limit "login", to: 2, within: 180
    text "ok ip=#{client_ip}"
  end

  post "/custom" do
    retry_val = nil
    allowed = rate_limit("custom", to: 1, within: 90) do |retry_after|
      retry_val = retry_after
    end
    if allowed
      text "allowed"
    else
      status 303
      set_header "location", "/login?retry=#{retry_val}"
      text "redirected retry=#{retry_val}"
    end
  end

  post "/custom-halt" do
    rate_limit("custom_halt", to: 1, within: 45) do |retry_after|
      set_header "x-flash", "Try again in #{retry_after}s"
      redirect "/login", 303
    end
    text "passed"
  end

  get "/api/items" do
    text "items account=#{header("x-account")}"
  end

  get "/who" do
    text "ip=#{client_ip} remote=#{req.remote_addr.inspect}"
  end
end

client = Road::Testing::Client.new(RateLimitApp)

puts "=== basic limit, Retry-After, reset ==="
r1 = client.request("POST", "/login", remote_addr: "198.51.100.1")
r2 = client.request("POST", "/login", remote_addr: "198.51.100.1")
CLOCK[0] = 1005.2
r3 = client.request("POST", "/login", remote_addr: "198.51.100.1")
puts "1: #{r1.status} #{r1.body}"
puts "2: #{r2.status} #{r2.body}"
puts "3: #{r3.status} retry-after=#{r3.header("retry-after")} #{r3.body}"

CLOCK[0] = 1180.0
r4 = client.request("POST", "/login", remote_addr: "198.51.100.1")
puts "after reset: #{r4.status} #{r4.body}"

puts "=== forged X-Forwarded-For from non-proxy peer ==="
f1 = client.get("/who", headers: { "x-forwarded-for" => "203.0.113.9" }, remote_addr: "198.51.100.5")
puts "direct public: #{f1.status} #{f1.body}"
f2 = client.request("POST", "/login", headers: { "x-forwarded-for" => "203.0.113.10" }, remote_addr: "198.51.100.5")
f3 = client.request("POST", "/login", headers: { "x-forwarded-for" => "203.0.113.11" }, remote_addr: "198.51.100.5")
f4 = client.request("POST", "/login", headers: { "x-forwarded-for" => "203.0.113.12" }, remote_addr: "198.51.100.5")
puts "forged 1..3: #{f2.status},#{f3.status},#{f4.status} retry=#{f4.header("retry-after")}"

puts "=== proxy peer (127.0.0.1) and direct loopback ==="
p1 = client.get("/who", headers: { "x-forwarded-for" => "203.0.113.20" }, remote_addr: "127.0.0.1")
p2 = client.get("/who", remote_addr: "127.0.0.1")
puts "behind proxy: #{p1.status} #{p1.body}"
puts "direct loopback: #{p2.status} #{p2.body}"

puts "=== unknown peer shares one bucket and ignores X-Forwarded-For ==="
u1 = client.request("POST", "/login", headers: { "x-forwarded-for" => "203.0.113.30" }, remote_addr: nil)
u2 = client.request("POST", "/login", headers: { "x-forwarded-for" => "203.0.113.31" }, remote_addr: nil)
u3 = client.request("POST", "/login", headers: { "x-forwarded-for" => "203.0.113.32" }, remote_addr: nil)
puts "unknown 1..3: #{u1.status} (#{u1.body}), #{u2.status}, #{u3.status}"

puts "=== two keys with by: in before filter ==="
a1 = client.get("/api/items", headers: { "x-account" => "acct-a" }, remote_addr: "198.51.100.9")
a2 = client.get("/api/items", headers: { "x-account" => "acct-a" }, remote_addr: "198.51.100.9")
a3 = client.get("/api/items", headers: { "x-account" => "acct-a" }, remote_addr: "198.51.100.9")
b1 = client.get("/api/items", headers: { "x-account" => "acct-b" }, remote_addr: "198.51.100.9")
puts "acct-a 1..3: #{a1.status},#{a2.status},#{a3.status} acct-b 1: #{b1.status}"

puts "=== asking without halting and custom block redirect ==="
c1 = client.request("POST", "/custom", remote_addr: "198.51.100.20")
c2 = client.request("POST", "/custom", remote_addr: "198.51.100.20")
puts "custom 1: #{c1.status} #{c1.body}"
puts "custom 2: #{c2.status} loc=#{c2.header("location")} #{c2.body}"
h1 = client.request("POST", "/custom-halt", remote_addr: "198.51.100.21")
h2 = client.request("POST", "/custom-halt", remote_addr: "198.51.100.21")
puts "custom-halt 1: #{h1.status} #{h1.body}"
puts "custom-halt 2: #{h2.status} flash=#{h2.header("x-flash")} loc=#{h2.header("location")}"

puts "=== flood resistance: new keys cannot reset a blocked key ==="
RateLimitApp.rate_limiter.clear
CLOCK[0] = 2000.0
# Attacker uses up quota (2/2) and is blocked
client.request("POST", "/login", remote_addr: "198.51.100.99")
client.request("POST", "/login", remote_addr: "198.51.100.99")
pre_flood = client.request("POST", "/login", remote_addr: "198.51.100.99")
# Attacker floods 60 distinct new keys (3x max_keys=20)
60.times do |i|
  client.request("POST", "/login", remote_addr: "198.51.101.#{i + 1}")
end
post_flood = client.request("POST", "/login", remote_addr: "198.51.100.99")
puts "blocked before=#{pre_flood.status} after_flood=#{post_flood.status} size=#{RateLimitApp.rate_limiter.size}<=#{RateLimitApp.rate_limiter.max_keys}"

puts "=== all slots blocked: a new visitor still gets in ==="
RateLimitApp.rate_limiter.clear
20.times do |i|
  CLOCK[0] = 3000.0 + i
  client.request("POST", "/custom-halt", remote_addr: "198.51.102.#{i + 1}")
end
newcomer = client.request("POST", "/login", remote_addr: "198.51.102.200")
last = client.request("POST", "/custom-halt", remote_addr: "198.51.102.20")
puts "newcomer=#{newcomer.status} last_still_blocked=#{last.status == 303} size=#{RateLimitApp.rate_limiter.size}"

puts "=== long keys, IPv6 and ports ==="
limiter = Road::RateLimiter.new(clock: -> { 0.0 })
long = "k" * 100_000
puts "long key: #{[limiter.check("x", long, to: 1, within: 60), limiter.check("x", long, to: 1, within: 60),
                   limiter.check("x", long + "2", to: 1, within: 60)].inspect}"
%w[203.0.113.9 ::ffff:203.0.113.9 2001:db8:1:2:3:4:5:6 2001:DB8:0001:2::9 2001:db8::1 1::2:3:4:5:6:7 ::1].each do |address|
  puts "#{address} => #{Road::RateLimiter.network(address)}"
end
RateLimitApp.rate_limiter.clear
v6 = %w[2001:db8:5:6::1 2001:db8:5:6::2 2001:db8:5:6:7:8:9:a 2001:db8:5:7::1].map do |address|
  client.request("POST", "/login", remote_addr: address).status
end
puts "one IPv6 network 1..3, another: #{v6.join(",")}"
["203.0.113.9:5123", "[2001:db8::1]:443", "6.6.6.6, 203.0.113.9:80, 10.0.0.2:81"].each do |header|
  puts "#{header} => #{client.get("/who", headers: { "x-forwarded-for" => header }, remote_addr: "127.0.0.1").body}"
end

puts "=== argument validation ==="
[
  ["empty name", -> { RateLimitApp.rate_limiter.check("", "k", to: 1, within: 10) }],
  ["zero to", -> { RateLimitApp.rate_limiter.check("x", "k", to: 0, within: 10) }],
  ["zero within", -> { RateLimitApp.rate_limiter.check("x", "k", to: 1, within: 0) }],
  ["zero max_keys", -> { Road::RateLimiter.new(max_keys: 0) }]
].each do |label, fn|
  fn.call
  puts "#{label}: UNEXPECTED PASS"
rescue ArgumentError => e
  puts "#{label}: #{e.class}"
end

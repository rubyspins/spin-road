# CRuby-only Rack probe for road/rate_limit and client_ip:
# REMOTE_ADDR proxy vs public vs missing, and multi-threaded parallel safety under Rack/Puma.
require_relative "../../lib/road"
require_relative "../../lib/road/rate_limit"

class RackRateLimitApp < Road
  post "/login" do
    rate_limit "login", to: 2, within: 60
    text "ok ip=#{client_ip}"
  end

  post "/parallel" do
    rate_limit "parallel", to: 10, within: 60, by: "shared"
    text "ok"
  end
end

def rack_post(path, remote_addr: nil, xff: nil)
  env = { "REQUEST_METHOD" => "POST", "PATH_INFO" => path, "QUERY_STRING" => "" }
  env["REMOTE_ADDR"] = remote_addr if remote_addr
  env["HTTP_X_FORWARDED_FOR"] = xff if xff
  status, headers, body = RackRateLimitApp.call(env)
  [status, headers["retry-after"], body.join]
end

# Direct public client cannot spoof X-Forwarded-For under Rack
r1 = rack_post("/login", remote_addr: "198.51.100.8", xff: "203.0.113.1")
r2 = rack_post("/login", remote_addr: "198.51.100.8", xff: "203.0.113.2")
r3 = rack_post("/login", remote_addr: "198.51.100.8", xff: "203.0.113.3")
puts "public spoof: #{[r1[0], r2[0], r3[0]].join(",")} ip=#{r1[2]} retry_pos=#{r3[1].to_i >= 1}"

# Loopback proxy trusts X-Forwarded-For
p1 = rack_post("/login", remote_addr: "127.0.0.1", xff: "203.0.113.50")
p2 = rack_post("/login", remote_addr: "127.0.0.1", xff: "203.0.113.51")
puts "proxy xff: #{p1[0]} (#{p1[2]}), #{p2[0]} (#{p2[2]})"

# Missing REMOTE_ADDR shares one bucket and ignores X-Forwarded-For
m1 = rack_post("/login", xff: "203.0.113.60")
m2 = rack_post("/login", xff: "203.0.113.61")
m3 = rack_post("/login", xff: "203.0.113.62")
puts "missing remote: #{[m1[0], m2[0], m3[0]].join(",")} ip=#{m1[2]}"

# 8 parallel threads x 10 requests = 80 concurrent requests against limit 10
ok = 0
limited = 0
lock = Mutex.new
threads = 8.times.map do
  Thread.new do
    10.times do
      status, _ra, _body = rack_post("/parallel", remote_addr: "198.51.100.1")
      lock.synchronize do
        if status == 200
          ok += 1
        elsif status == 429
          limited += 1
        end
      end
    end
  end
end
threads.each(&:join)
puts "parallel rack: ok=#{ok} limited=#{limited}"

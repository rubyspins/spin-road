require_relative "../../lib/road"

class CookieDomainApp < Road
  get "/login" do
    set_cookie "session", "a b;=雪", domain: ".example.test", path: "/app",
      max_age: 60, same_site: "None", secure: true
    set_cookie "callback", "pending", path: "/auth"
    text "login"
  end

  get "/logout" do
    delete_cookie "session", domain: ".example.test", path: "/app", same_site: "None", secure: true
    delete_cookie "callback", path: "/auth", http_only: false, same_site: nil
    text "logout"
  end

  get "/explicit" do
    res.set_cookie "explicit", "yes", domain: "Example.test", same_site: nil, http_only: false
    text "explicit"
  end

  get "/host-only" do
    set_cookie "plain", "yes"
    delete_cookie "old"
    text "defaults"
  end

  get "/invalid" do
    set_cookie "kept", "yes"
    rejected = 0
    [".", "", "..example.test", "example..test", "example.test.", "-bad.test", "bad-.test",
     "example.test:443", " example.test", "example.test ", "example.test; Secure",
     "example.test\r\nX-Injected: yes", "example\x00.test", "bad_name.test", "eхample.test",
     "#{"x" * 64}.test", (["x" * 63] * 4).join(".")].each do |bad|
      set_cookie "broken", "no", domain: bad
    rescue ArgumentError
      rejected += 1
    end
    begin
      delete_cookie "broken", domain: "example.test/evil"
    rescue ArgumentError
      rejected += 1
    end
    text rejected.to_s
  end

  get("/plain") { text "plain" }
end

def served(path)
  raw = CookieDomainApp.serve("GET", path, "", "Host: unrelated.test", "", +"")
  head, body = raw.split("\r\n\r\n", 2)
  lines = head.split("\r\n")
  cookies = []
  lines.each do |line|
    cookies << line.delete_prefix("set-cookie: ") if line.start_with?("set-cookie: ")
  end
  [lines[0].split(" ")[1].to_i, cookies, body]
end

def check(path, expected_cookies, expected_body)
  status, headers, body = CookieDomainApp.call(
    { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "HTTP_HOST" => "unrelated.test" }
  )
  rack = [status, headers["set-cookie"].to_s.split("\n"), body.join]
  expected = [200, expected_cookies, expected_body]
  raise "#{path} Rack expected #{expected.inspect}, got #{rack.inspect}" unless rack == expected

  native = served(path)
  raise "#{path} serve expected #{expected.inspect}, got #{native.inspect}" unless native == expected

  puts "#{path}: #{expected_body} | #{expected_cookies.join(" / ")}"
end

check("/login", [
        "session=a%20b%3B%3D%E9%9B%AA; Path=/app; Domain=.example.test; Max-Age=60; HttpOnly; SameSite=None; Secure",
        "callback=pending; Path=/auth; HttpOnly; SameSite=Lax"
      ], "login")
check("/logout", [
        "session=; Path=/app; Domain=.example.test; Max-Age=0; HttpOnly; SameSite=None; Secure",
        "callback=; Path=/auth; Max-Age=0"
      ], "logout")
check("/explicit", ["explicit=yes; Path=/; Domain=Example.test"], "explicit")
check("/host-only", ["plain=yes; Path=/; HttpOnly; SameSite=Lax", "old=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax"],
  "defaults")
check("/invalid", ["kept=yes; Path=/; HttpOnly; SameSite=Lax"], "18")
check("/plain", [], "plain")

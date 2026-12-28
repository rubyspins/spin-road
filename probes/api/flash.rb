# Parity probe for road/flash: signed cookie sessions and server-side sessions,
# redirect consumption, 5xx preservation, flash.now/keep/discard, untouched routes,
# login/logout interaction, and hostile input.
require_relative "../../lib/road"
require_relative "../../lib/road/session"
require_relative "../../lib/road/server_sessions"
require_relative "../../lib/road/flash"
require_relative "../../lib/road/testing"

SECRET = "flash-probe-secret-must-be-at-least-32-bytes-long!"

class CookieFlashApp < Road
  sessions secret: SECRET, cookie: "flash.cookie"

  post "/save" do
    flash["notice"] = params["msg"] || "Saved"
    redirect "/show", 303
  end

  get "/show" do
    text "notice=#{flash["notice"] || "-"} alert=#{flash["alert"] || "-"}"
  end

  get "/untouched" do
    text "ok"
  end

  get "/boom" do
    _seen = flash["notice"]
    raise "deliberate failure"
  end

  get "/hop" do
    flash.keep("notice")
    redirect "/show", 303
  end

  get "/now" do
    flash.now["alert"] = "Immediate"
    flash["notice"] = "NextOnly"
    flash.discard("notice")
    text "alert=#{flash["alert"]} notice=#{flash["notice"] || "-"}"
  end

  post "/corrupt" do
    session[Road::FLASH_KEY] = params["raw"].to_s
    text "planted"
  end

  error { |_e| text "oops" }
end

MEMORY_STORE = Road::MemorySessions.new

class ServerFlashApp < Road
  server_sessions MEMORY_STORE, cookie: "flash.sid"

  post "/login" do
    login_session("42")
    flash["notice"] = "Welcome"
    redirect "/home", 303
  end

  post "/logout" do
    logout_session
    flash["notice"] = "Goodbye"
    redirect "/home", 303
  end

  get "/home" do
    text "account=#{session_account} notice=#{flash["notice"] || "-"}"
  end

  get "/boom" do
    _seen = flash["notice"]
    raise "boom"
  end

  error { |_e| text "oops" }
end

def apply_cookies(jar, res)
  res.header_values("set-cookie").each do |line|
    pair = line.split(";", 2).first
    name, val = pair.split("=", 2)
    if line.include?("Max-Age=0")
      jar.delete(name)
    else
      jar[name] = val
    end
  end
end

def cookie_header(jar)
  return {} if jar.empty?

  { "Cookie" => jar.map { |k, v| "#{k}=#{v}" }.join("; ") }
end

def req(client, jar, method, path, body = "")
  hdrs = cookie_header(jar)
  hdrs["Content-Type"] = "application/x-www-form-urlencoded" unless body.empty?
  res = client.request(method, path, headers: hdrs, body:)
  apply_cookies(jar, res)
  res
end

# 1. Cookie sessions
cc = Road::Testing::Client.new(CookieFlashApp)
jar = {}

r = req(cc, jar, "POST", "/save", "msg=Saved+%3Cb%3Eok%3C%2Fb%3E")
puts "cookie post: #{r.status} loc=#{r.header("location")}"

# Untouched route does not consume flash
r = req(cc, jar, "GET", "/untouched")
puts "cookie untouched: #{r.status} #{r.body}"

# 5xx keeps flash
$stdout.flush
r = req(cc, jar, "GET", "/boom")
$stdout.flush
puts "cookie 500: #{r.status} #{r.body}"

# keep preserves across one more redirect
r = req(cc, jar, "GET", "/hop")
puts "cookie hop: #{r.status} loc=#{r.header("location")}"

# First real read shows it once, second read is empty
r = req(cc, jar, "GET", "/show")
puts "cookie show 1: #{r.status} #{r.body}"
r = req(cc, jar, "GET", "/show")
puts "cookie show 2: #{r.status} #{r.body}"

# flash.now and flash.discard do not persist
r = req(cc, jar, "GET", "/now")
puts "cookie now: #{r.status} #{r.body}"
r = req(cc, jar, "GET", "/show")
puts "cookie after now: #{r.status} #{r.body}"

# Hostile/corrupted _flash values in session are safely ignored
["{not json", "[1,2,3]", '{"notice":123,"alert":"ok"}'].each_with_index do |raw, i|
  req(cc, jar, "POST", "/corrupt", "raw=#{Road.query_component(raw)}")
  r = req(cc, jar, "GET", "/show")
  puts "cookie corrupt #{i}: #{r.status} #{r.body}"
end

# 2. Server-side sessions
sc = Road::Testing::Client.new(ServerFlashApp)
sjar = {}

r = req(sc, sjar, "POST", "/login")
puts "server login: #{r.status} loc=#{r.header("location")}"
$stdout.flush
r = req(sc, sjar, "GET", "/boom")
$stdout.flush
puts "server 500: #{r.status} #{r.body}"
r = req(sc, sjar, "GET", "/home")
puts "server home 1: #{r.status} #{r.body}"
r = req(sc, sjar, "GET", "/home")
puts "server home 2: #{r.status} #{r.body}"
r = req(sc, sjar, "POST", "/logout")
puts "server logout: #{r.status} loc=#{r.header("location")}"
r = req(sc, sjar, "GET", "/home")
puts "server after logout 1: #{r.status} #{r.body}"
r = req(sc, sjar, "GET", "/home")
puts "server after logout 2: #{r.status} #{r.body}"

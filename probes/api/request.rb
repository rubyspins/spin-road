# params merging, json_body, json of a Hash or Array, cookies in and out, content_type.
require "stringio"
require_relative "../../lib/road"
require_relative "support"

class ReqApp < Road
  get "/params/:id" do |_id|
    p = params
    text p.keys.sort.map { |k| "#{k}=#{p[k]}" }.join(" ")
  end

  post "/params/:id" do |_id|
    p = params
    text p.keys.sort.map { |k| "#{k}=#{p[k]}" }.join(" ") + " path_id=#{req.param("id")}"
  end

  post "/json" do
    data = json_body
    status 201
    json({ "title" => data["title"], "tags" => data["tags"], "n" => data["n"], "nested" => data["nested"] })
  end

  get "/json/list" do
    json [1, "two", nil, true, { "x" => 1.5 }]
  end

  get "/json/text" do
    json "{\"already\":\"encoded\"}"
  end

  get "/cookies" do
    c = cookies
    text c.keys.sort.map { |k| "#{k}=#{c[k]}" }.join(" ") + " | sid=#{cookie("sid") || "none"}"
  end

  get "/login" do
    set_cookie "sid", "a b;c=d/é", max_age: 3600
    set_cookie "theme", "dark", http_only: false, same_site: nil, secure: true, path: "/app"
    delete_cookie "old"
    redirect "/"
  end

  get "/next" do
    redirect params["to"].to_s
  end

  get "/csv" do
    content_type "text/csv"
    res.body = "a,b\n1,2\n"
  end
end

FORM = "Content-Type: application/x-www-form-urlencoded"

show ReqApp, "params: path wins over query", "GET", "/params/7?id=9&q=x&page=2"
show ReqApp, "params: form needs urlencoded", "POST", "/params/7?q=query&a=1", "Content-Type: text/plain", "a=2&b=3"
show ReqApp, "params: form beats query", "POST", "/params/7?q=query&a=1", FORM, "a=2&b=3&id=99"
show ReqApp, "params: content type with charset", "POST", "/params/1", "Content-Type: Application/X-WWW-Form-Urlencoded; charset=UTF-8", "a=caf%C3%A9"
show ReqApp, "json body", "POST", "/json", "Content-Type: application/json",
  "{\"title\":\"Ü <b>\",\"tags\":[\"a\",\"b\"],\"n\":3,\"nested\":{\"k\":null}}"
show ReqApp, "json malformed", "POST", "/json", "Content-Type: application/json", "{\"title\":"
show ReqApp, "json empty", "POST", "/json"
show ReqApp, "json array", "GET", "/json/list"
show ReqApp, "json string", "GET", "/json/text"
show ReqApp, "cookies", "GET", "/cookies", "Cookie: sid=abc%20def; theme=dark;  empty=; =skip; sid=second"
show ReqApp, "no cookies", "GET", "/cookies"
show ReqApp, "set cookies", "GET", "/login"
show ReqApp, "content type", "GET", "/csv"
show ReqApp, "redirect", "GET", "/next?to=%2Fhome"
show ReqApp, "redirect refuses CRLF", "GET", "/next?to=%2F%0D%0Aset-cookie%3A+x%3D1"
show ReqApp, "HEAD keeps cookies", "HEAD", "/login"

def show_rack(label, env)
  status, headers, parts = ReqApp.call(env)
  body = +""
  parts.each { |part| body << part }
  puts "rack #{label}: #{status} [#{headers["set-cookie"].to_s.split("\n").join(" + ")}] #{body}"
end

show_rack("cookies", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/cookies", "QUERY_STRING" => "", "HTTP_COOKIE" => "sid=r1" })
show_rack("set cookies", { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/login", "QUERY_STRING" => "" })
show_rack("form params", { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/params/5", "QUERY_STRING" => "z=1",
                          "CONTENT_TYPE" => "application/x-www-form-urlencoded", "rack.input" => StringIO.new("y=2") })
puts "escape: #{Road.escape("plain-1.2_~")} #{Road.escape("a b;é")}"

# Road.query_component: one key or value, and back through the query a route parses.
puts "query_component: #{Road.query_component("a+b &雪")}"
["", "plain-1.2_~", "\"quotes\" 'single'", "a/b", "100%", "x=1&y=2", "#frag?", "Київ", "将棋 入門", :sym, 42, nil].each do |value|
  encoded = Road.query_component(value)
  back = Road.parse_pairs("v=#{encoded}")["v"]
  puts "  #{value.inspect} -> #{encoded} -> round trip #{back == value.to_s}"
end
frozen = "frozen value".freeze
puts "  frozen: #{Road.query_component(frozen)} (input still #{frozen.inspect})"
show ReqApp, "query_component through a request", "GET",
  "/params/3?q=#{Road.query_component("a+b &雪")}&#{Road.query_component("key with space")}=#{Road.query_component("Київ/将棋")}"

# A body the server spooled to disk arrives as a path and "": body, json and form read it.
SPOOLED = "build/request-spooled.bin"
Dir.mkdir("build") unless File.directory?("build")
def spooled(label, bytes, type)
  File.binwrite(SPOOLED, bytes)
  req = Road::Request.new.reset("POST", "/", "", "Content-Type: #{type}\r\n", "", nil, SPOOLED, nil)
  yield req
  puts "spooled #{label}: body #{req.body.bytesize} of #{bytes.bytesize}, again #{req.body.bytesize}, path kept #{req.body_path == SPOOLED}"
ensure
  File.delete(SPOOLED)
end

spooled("json", "{\"title\":\"Ü\",\"n\":3}", "application/json") { |req| puts "  title #{req.json["title"]} n #{req.json["n"]}" }
spooled("form", "a=caf%C3%A9&b=2", "application/x-www-form-urlencoded") { |req| puts "  a #{req.form["a"]} b #{req.form["b"]}" }
spooled("bytes", "x" * 20_000, "application/octet-stream") { |_req| puts "  raw" }

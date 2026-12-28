require_relative "../../lib/road"
raise "road eagerly loaded testing" if defined?(Road::Testing)

require_relative "../../lib/road/testing"

class TestedApp < Road
  ITEMS = []

  get "/items" do
    set_header "x-client", cookie("session").to_s
    { "items" => ITEMS, "query" => params["q"] }
  end

  post "/items" do
    name = json_body["name"]
    ITEMS << name
    status 201
    set_cookie "session", "a+b"
    set_cookie "hint", "x y"
    { "name" => name }
  end

  get "/bytes" do
    res.file("application/octet-stream", [0, 255, 13, 10, 0, 233].pack("C*"))
  end

  static "/files", File.expand_path("../..", __dir__)
end

client = Road::Testing::Client.new(TestedApp)
created = client.request("POST", "/items", headers: { "Content-Type" => "application/json" }, body: '{"name":"本"}')
raise "wrong POST status or body" unless created.status == 201 && created.body == '{"name":"本"}'.b
raise "wrong content type" unless created.header("Content-TYPE") == "application/json"

cookies = ["session=a%2Bb; Path=/; HttpOnly; SameSite=Lax", "hint=x%20y; Path=/; HttpOnly; SameSite=Lax"]
raise "wrong repeated headers" unless created.header_values("Set-Cookie") == cookies

listed = client.get("/items?q=%E7%81%AB+%2Bz", headers: { "Cookie" => "session=a%2Bb" })
raise "wrong GET status or body" unless listed.status == 200 && listed.body == '{"items":["本"],"query":"火 +z"}'.b
raise "cookie input lost" unless listed.header("X-CLIENT") == "a+b"
raise "stale headers" unless listed.header("Set-Cookie").nil? && listed.header_values("Set-Cookie") == []
raise "previous response changed" unless created.body == '{"name":"本"}'.b && created.header_values("Set-Cookie") == cookies

head = client.request("HEAD", "/items?q=%E7%81%AB+%2Bz")
raise "wrong HEAD response" unless head.status == 200 && head.body.empty? && head.header("content-length") == listed.body.bytesize.to_s
raise "wrong missing status" unless client.get("/missing").status == 404

wrong_method = client.request("DELETE", "/items")
raise "wrong method response" unless wrong_method.status == 405 && wrong_method.header("Allow") == "GET, POST"
raise "body bytes changed" unless client.get("/bytes").body.bytes == [0, 255, 13, 10, 0, 233]

begin
  client.get("/files/README.md")
  raise "file unexpectedly supported"
rescue Road::Testing::UnsupportedResponse => e
  raise "unclear file error" unless e.message.include?("streamed")
end
raise "stale file response" unless client.get("/missing").status == 404

if RUBY_ENGINE != "spinel"
  status, headers, parts = TestedApp.call(
    { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/items", "QUERY_STRING" => "q=%E7%81%AB+%2Bz", "HTTP_COOKIE" => "session=a%2Bb" }
  )
  raise "Rack fixture differs" unless status == listed.status && parts.join.b == listed.body &&
                                      headers["content-type"] == listed.header("content-type") && headers["x-client"] == listed.header("x-client")
end

puts "testing client checks passed"

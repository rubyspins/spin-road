require_relative "../../lib/road/conditional_get"

class ConditionalApp < Road
  @renders = 0
  @revision = 1

  class << self
    attr_accessor :revision
    attr_reader :renders

    def item
      halt 401, "sign in" unless header("authorization") == "Bearer demo"

      variant = header("accept") == "text/plain" ? "text" : "json"
      set_header "cache-control", "private, max-age=0"
      set_header "vary", "accept"
      etag "v#{@revision},#{variant}", weak: variant == "text"
      @renders += 1
      text "item #{@revision} #{variant}"
    end

    def check_bad_tag(tag)
      etag tag
      text "accepted"
    rescue ArgumentError
      halt 422, "invalid etag"
    end
  end

  get("/item") { item }
  post("/item") { check_bad_tag("valid") }
  get("/invalid") { check_bad_tag(header("x-tag")) }

  get "/non-success" do
    status 404
    etag "test"
    text "missing"
  end

  get "/manual-length" do
    set_header "content-length", "0"
    etag "test"
    text "unexpected"
  end

  get "/binary" do
    etag "caf\xE9".b
    text "binary"
  end
end

def expect_etag(label, actual, expected)
  raise "#{label}: expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected
end

def native_etag(method, path, header_block)
  raw = ConditionalApp.serve(method, path, "", header_block, "", +"")
  boundary = raw.index("\r\n\r\n")
  lines = raw[0, boundary].split("\r\n")
  headers = {}
  lines.drop(1).each do |line|
    name, value = line.split(": ", 2)
    headers[name] = value
  end
  [lines[0].split(" ")[1].to_i, headers, raw.byteslice(boundary + 4, raw.bytesize)]
end

def check_item(label, method, extra, expected_status, expected_tag, expected_body, added_renders, expected_length)
  before = ConditionalApp.renders
  status, headers, body = native_etag(method, "/item", "Authorization: Bearer demo\r\n#{extra}")
  expect_etag(label, status, expected_status)
  expect_etag("body", body, expected_body)
  expect_etag("tag", headers["etag"], expected_tag)
  expect_etag("length", headers["content-length"], expected_length)
  expect_etag("cache", headers["cache-control"], "private, max-age=0")
  expect_etag("vary", headers["vary"], "accept")
  expect_etag("render count", ConditionalApp.renders - before, added_renders)
  puts "#{label}: #{status} #{headers["etag"]} #{body.inspect}"
end

json_tag = '"v1,json"'
text_tag = 'W/"v1,text"'
check_item("absent", "GET", "", 200, json_tag, "item 1 json", 1, "11")
check_item("stale", "GET", 'If-None-Match: "old"', 200, json_tag, "item 1 json", 1, "11")
check_item("strong", "GET", 'If-None-Match: "v1,json"', 304, json_tag, "", 0, nil)
check_item("weak", "GET", 'If-None-Match: W/"v1,json"', 304, json_tag, "", 0, nil)
check_item("list", "GET", "If-None-Match: , W/\"some,old\" ,\t \"v1,json\",", 304, json_tag, "", 0, nil)
check_item("repeated fields", "GET", "If-None-Match: \"v1,json\"\r\nif-none-match: \"stale\"", 304, json_tag, "", 0, nil)
check_item("wildcard", "GET", "If-None-Match: \t* \t", 304, json_tag, "", 0, nil)
check_item("head matched", "HEAD", "If-None-Match: *", 304, json_tag, "", 0, nil)
check_item("head stale", "HEAD", 'If-None-Match: "old"', 200, json_tag, "", 1, "11")
check_item("variant changed", "GET", "Accept: text/plain\r\nIf-None-Match: \"v1,json\"", 200, text_tag, "item 1 text", 1, "11")
check_item("weak outgoing", "GET", "Accept: text/plain\r\nIf-None-Match: \"v1,text\"", 304, text_tag, "", 0, nil)
check_item("malformed suffix", "GET", 'If-None-Match: "v1,json", broken', 200, json_tag, "item 1 json", 1, "11")
check_item("malformed mixed wildcard", "GET", 'If-None-Match: *, "v1,json"', 200, json_tag, "item 1 json", 1, "11")
check_item("malformed prefix", "GET", 'If-None-Match: w/"v1,json"', 200, json_tag, "item 1 json", 1, "11")

before = ConditionalApp.renders
code, headers, body = native_etag("GET", "/item", "If-None-Match: *")
expect_etag("unauthorized", [code, headers["etag"], body, ConditionalApp.renders], [401, nil, "sign in", before])
code, headers, body = native_etag("POST", "/item", "If-None-Match: *")
expect_etag("unsupported method", [code, headers["etag"], body], [422, nil, "invalid etag"])
code, headers, body = native_etag("GET", "/invalid", 'X-Tag: un"quoted')
expect_etag("invalid tag", [code, headers["etag"], body], [422, nil, "invalid etag"])
code, headers, body = native_etag("GET", "/invalid", "X-Tag: has a space")
expect_etag("invalid tag with whitespace", [code, headers["etag"], body], [422, nil, "invalid etag"])
code, headers, body = native_etag("GET", "/non-success", "If-None-Match: *")
expect_etag("non-success response", [code, headers["etag"], body], [404, nil, "missing"])
code, headers, body = native_etag("GET", "/manual-length", 'If-None-Match: "test"')
expect_etag("discard pre-set length", [code, headers["content-length"], body], [304, nil, ""])
code, headers, body = native_etag("GET", "/binary", "If-None-Match: W/\"caf\xE9\"".b)
expect_etag("binary opaque tag", [code, headers["etag"], body], [304, "\"caf\xE9\"".b, ""])
puts "authorization, method guard, tag validation and 304 framing pass"

ConditionalApp.revision = 2
check_item("revision changed", "GET", 'If-None-Match: "v1,json"', 200, '"v2,json"', "item 2 json", 1, "11")
check_item("fresh after 304", "GET", "", 200, '"v2,json"', "item 2 json", 1, "11")

status, headers, body = ConditionalApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/item",
                                             "HTTP_AUTHORIZATION" => "Bearer demo",
                                             "HTTP_IF_NONE_MATCH" => 'W/"v2,json"' })
expect_etag("Rack", [status, headers["etag"], headers["cache-control"], headers["vary"], headers["content-length"], body],
  [304, '"v2,json"', "private, max-age=0", "accept", nil, []])
puts "Rack: #{status} #{headers["etag"]}"

require_relative "../../lib/road/page_cache"

# cached_page works in a stateless app that never configures sessions (and never
# requires road/session): cache miss, cache hit, etag/304, gzip, vary, and version bump.
class StatelessCacheApp < Road
  @renders = 0
  @data = 1

  class << self
    attr_accessor :data, :renders
  end

  page_cache(megabytes: 1) { StatelessCacheApp.data }

  get "/page" do
    cached_page(etag: true, vary: ["turbo-frame"]) do
      StatelessCacheApp.renders += 1
      html "<!doctype html><p>v#{StatelessCacheApp.data}</p>" + ("<i>item</i>" * 100)
    end
  end

  get "/cookie" do
    cached_page do
      StatelessCacheApp.renders += 1
      set_cookie "seen", "1"
      html "<p>cookie</p>"
    end
  end
end

def expect_eq(label, actual, expected)
  raise "#{label}: expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected
end

def fetch(method, path, head)
  raw = StatelessCacheApp.serve(method, path, "", head, "", +"")
  boundary = raw.index("\r\n\r\n")
  lines = raw[0, boundary].split("\r\n")
  headers = {}
  lines.drop(1).each do |line|
    name, value = line.split(": ", 2)
    headers[name] = value
  end
  [lines[0].split[1].to_i, headers, raw.byteslice(boundary + 4, raw.bytesize - boundary - 4)]
end

def renders_for(head, path = "/page", method = "GET")
  before = StatelessCacheApp.renders
  status, headers, body = fetch(method, path, head)
  [StatelessCacheApp.renders - before, status, headers, body]
end

GZIP = "Accept-Encoding: gzip\r\n"

added, status, headers, body = renders_for("")
expect_eq("miss", [added, status, body.start_with?("<!doctype html><p>v1</p>")], [1, 200, true])
expect_eq("vary header", headers["vary"], "turbo-frame, accept-encoding")
tag = headers["etag"]
expect_eq("etag present", tag.to_s.start_with?("W/\""), true)

added, status, headers, hit_body = renders_for("")
expect_eq("hit", [added, status, hit_body, headers["etag"]], [0, 200, body, tag])

added, status, _, not_modified = renders_for("If-None-Match: #{tag}\r\n")
expect_eq("304", [added, status, not_modified], [0, 304, ""])
added, status, = renders_for("If-None-Match: #{tag}\r\n", "/page", "HEAD")
expect_eq("HEAD 304", [added, status], [0, 304])

added, status, gz_headers, gz_body = renders_for(GZIP)
expect_eq("gzip miss", [added, status, gz_headers["content-encoding"], gz_headers["etag"]], [1, 200, "gzip", tag])
added, status, _, gz_hit = renders_for(GZIP)
expect_eq("gzip hit", [added, status, gz_hit], [0, 200, gz_body])

expect_eq("vary miss", renders_for("Turbo-Frame: list\r\n")[0], 1)
expect_eq("vary hit", renders_for("Turbo-Frame: list\r\n")[0], 0)

StatelessCacheApp.data = 2
added, status, headers, v2_body = renders_for("If-None-Match: #{tag}\r\n")
expect_eq("version bump invalidates", [added, status, v2_body.start_with?("<!doctype html><p>v2</p>")], [1, 200, true])
expect_eq("new etag", headers["etag"] == tag, false)
added, status, _, v2_hit = renders_for("")
expect_eq("v2 hit", [added, status, v2_hit], [0, 200, v2_body])

2.times { expect_eq("cookie page not kept", renders_for("", "/cookie")[0], 1) }

puts "stateless page cache: v1=#{tag} v2=#{headers["etag"]} renders=#{StatelessCacheApp.renders}"

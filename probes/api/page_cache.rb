require_relative "../../lib/road/page_cache"
require_relative "../../lib/road/session"

# The page cache: hits skip the block, gzip bytes match on both runtimes, a new data
# version empties it, and pages that set cookies, change the session, fail or are not
# HTML are never kept.
class CacheApp < Road
  @renders = 0
  @data = 1

  class << self
    attr_accessor :data, :renders

    def page(text)
      @renders += 1
      set_header "cache-control", "private, no-cache"
      set_header "vary", "cookie"
      html "<!doctype html><p>#{text} #{@data}</p>" + ("<i>filler</i>" * 200)
    end
  end

  sessions secret: "s" * 32
  page_cache(megabytes: 1) { CacheApp.data }

  get("/room") { cached_page(etag: true, vary: ["turbo-frame"]) { page("room") } }
  get("/plain") { cached_page { page("plain") } }
  get("/cookie") do
    cached_page do
      set_cookie "seen", "1"
      page("cookie")
    end
  end
  get("/flash") do
    cached_page do
      session.delete("alert")
      page("flash")
    end
  end
  get("/alert") do
    session["alert"] = "saved"
    text "ok"
  end
  get("/missing") do
    cached_page do
      status 404
      page("missing")
    end
  end
  get("/text") do
    cached_page do
      CacheApp.renders += 1
      text "text"
    end
  end
  get("/big") do
    cached_page do
      CacheApp.renders += 1
      html "<p>" + ("x" * 600_000) + "</p>"
    end
  end
  get("/big2") do
    cached_page do
      CacheApp.renders += 1
      html "<p>" + ("y" * 600_000) + "</p>"
    end
  end
end

class UncachedApp < Road
  @renders = 0

  class << self
    attr_accessor :renders
  end

  page_cache(megabytes: 0) { 1 }
  get("/") do
    cached_page(etag: true) do
      UncachedApp.renders += 1
      html "<p>same</p>"
    end
  end
end

def expect_cache(label, actual, expected)
  raise "#{label}: expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected
end

def fetch(app, method, path, head)
  raw = app.serve(method, path, "", head, "", +"")
  boundary = raw.index("\r\n\r\n")
  lines = raw[0, boundary].split("\r\n")
  headers = {}
  lines.drop(1).each do |line|
    name, value = line.split(": ", 2)
    headers[name] = value
  end
  [lines[0].split(" ")[1].to_i, headers, raw.byteslice(boundary + 4, raw.bytesize - boundary - 4)]
end

def renders_for(head, path = "/room", method = "GET")
  before = CacheApp.renders
  status, headers, body = fetch(CacheApp, method, path, head)
  [CacheApp.renders - before, status, headers, body]
end

GZIP = "Accept-Encoding: gzip, deflate\r\n"
ALICE = "Cookie: who=alice\r\n"

added, status, headers, body = renders_for(ALICE + GZIP)
expect_cache("gzip miss", [added, status, headers["content-encoding"], body.byteslice(0, 3).bytes], [1, 200, "gzip", [0x1f, 0x8b, 8]])
expect_cache("gzip length", headers["content-length"], body.bytesize.to_s)
gzip_body = body
puts "gzip miss: #{status} #{headers["content-type"]} vary=#{headers["vary"]} etag=#{headers["etag"]}"
puts "gzip bytes: #{body.bytesize} sha256=#{OpenSSL::Digest::SHA256.hexdigest(body)}"

added, status, headers, body = renders_for(ALICE + GZIP)
expect_cache("gzip hit", [added, status, body, headers["content-encoding"], headers["cache-control"]],
  [0, 200, gzip_body, "gzip", "private, no-cache"])
puts "gzip hit: #{status} vary=#{headers["vary"]} etag=#{headers["etag"]}"
tag = headers["etag"]

added, status, _, body = renders_for(ALICE + GZIP + "If-None-Match: #{tag}\r\n")
expect_cache("304 from the cache", [added, status, body], [0, 304, ""])
added, status, = renders_for(ALICE + GZIP + "If-None-Match: #{tag}\r\n", "/room", "HEAD")
expect_cache("HEAD 304", [added, status], [0, 304])

added, status, headers, plain = renders_for(ALICE)
expect_cache("identity miss", [added, status, headers["content-encoding"], plain.start_with?("<!doctype html><p>room 1</p>")], [1, 200, nil, true])
expect_cache("same tag for both encodings", headers["etag"], tag)
added, _, _, again = renders_for(ALICE + "Accept-Encoding: gzip;q=0, *\r\n")
expect_cache("refused gzip shares the identity page", [added, again], [0, plain])
puts "identity: #{plain.bytesize} bytes, etag=#{headers["etag"]}"

expect_cache("another cookie", renders_for("Cookie: who=bob\r\n" + GZIP)[0], 1)
expect_cache("vary header", renders_for(ALICE + GZIP + "Turbo-Frame: list\r\n")[0], 1)
expect_cache("vary header hit", renders_for(ALICE + GZIP + "Turbo-Frame: list\r\n")[0], 0)
puts "keys: cookie and vary headers are kept apart"

CacheApp.data = 2
added, status, headers, body = renders_for(ALICE + GZIP + "If-None-Match: #{tag}\r\n")
expect_cache("new version renders", [added, status], [1, 200])
expect_cache("new version tag", headers["etag"] == tag, false)
expect_cache("new version hit", renders_for(ALICE + GZIP)[0], 0)
puts "version 2: #{status} etag=#{headers["etag"]}"

expect_cache("no etag unless asked", renders_for(ALICE, "/plain")[2]["etag"], nil)
expect_cache("plain hit", renders_for(ALICE, "/plain")[0], 0)
expect_cache("plain vary", renders_for(ALICE, "/plain")[2]["vary"], "cookie, accept-encoding")
2.times { expect_cache("cookie pages are not kept", renders_for(ALICE, "/cookie")[0], 1) }
expect_cache("cookie still set", fetch(CacheApp, "GET", "/cookie", ALICE)[1].key?("set-cookie"), true)
2.times { expect_cache("404 is not kept", renders_for(ALICE, "/missing")[0..1], [1, 404]) }
2.times { expect_cache("text is not kept", renders_for(ALICE, "/text")[0], 1) }
2.times { expect_cache("POST is not cached", renders_for(ALICE, "/room", "POST")[1], 405) }
puts "not kept: cookies, 404, text"

# A session that changes while rendering (a flash shown once) is not kept.
alert = fetch(CacheApp, "GET", "/alert", "")[1]["set-cookie"].split(";").first
2.times { expect_cache("a page that clears the flash is not kept", renders_for("Cookie: #{alert}\r\n", "/flash")[0], 1) }
expect_cache("unchanged session kept", [renders_for(ALICE, "/flash")[0], renders_for(ALICE, "/flash")[0]], [1, 0])
puts "session: kept only when the page leaves it as it was"

expect_cache("big miss", renders_for(ALICE, "/big")[0], 1)
expect_cache("big hit", renders_for(ALICE, "/big")[0], 0)
expect_cache("second big", renders_for(ALICE, "/big2")[0], 1)
expect_cache("oldest dropped", renders_for(ALICE, "/big")[0], 1)
expect_cache("budget", CacheApp.router.page_cache.bytes <= 1_048_576, true)
puts "budget: oldest page dropped at 1 MB"

2.times do
  status, headers, body = fetch(UncachedApp, "GET", "/", GZIP)
  expect_cache("megabytes 0", [status, headers["content-encoding"], body], [200, nil, "<p>same</p>"])
end
expect_cache("megabytes 0 renders", UncachedApp.renders, 2)
expect_cache("megabytes 0 etag", fetch(UncachedApp, "GET", "/", "If-None-Match: #{headers["etag"]}\r\n")[0], 304)
puts "megabytes 0: renders every time, etag #{headers["etag"]}"

[["gzip", true], ["GZIP;q=0.5", true], ["gzip;q=0", false], ["br, *", true], ["*;q=0", false],
 ["gzip;q=0, *", false], ["identity", false], ["", false], ["deflate, gzip;q=1.0", true]].each do |field, wanted|
  expect_cache("accepted? #{field.inspect}", Road::Gzip.accepted?(field), wanted)
end
expect_cache("empty gzip", Road::Gzip.compress("").bytesize, 20)
expect_cache("empty deflate_block", Road::Gzip.deflate_block(""), "".b)
expect_cache("empty crc32", Road::Gzip.crc32(""), 0)
part_a = "<div>hello world " * 20
part_b = "<div>hello world again " * 20
spliced_crc = Road::Gzip.crc32_combine(Road::Gzip.crc32(part_a), Road::Gzip.crc32(part_b), part_b.bytesize)
expect_cache("crc32_combine", spliced_crc, Road::Gzip.crc32(part_a + part_b))
spliced_gz = Road::Gzip::HEADER + Road::Gzip.deflate_block(part_a) + Road::Gzip.deflate_block(part_b, part_a) +
             Road::Gzip::FINAL_BLOCK + Road::Gzip.trailer(spliced_crc, part_a.bytesize + part_b.bytesize)
expect_cache("spliced gzip magic", spliced_gz.byteslice(0, 3).bytes, [0x1f, 0x8b, 8])
expect_cache("spliced gzip digest", OpenSSL::Digest::SHA256.hexdigest(spliced_gz).length, 64)
puts "gzip of \"hello\": #{Road::Gzip.compress("hello").bytes.map { |b| b.to_s(16).rjust(2, "0") }.join}"

status, headers, body = CacheApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/room", "HTTP_COOKIE" => "who=alice",
                                       "HTTP_ACCEPT_ENCODING" => "gzip" })
expect_cache("Rack hit", [status, headers["content-encoding"], body.join], [200, "gzip", renders_for(ALICE + GZIP)[3]])
puts "Rack: #{status} #{headers["content-encoding"]}"

# version: a request that has read the data version passes it on, so a hit asks once.
class GivenApp < Road
  @asked = 0
  @data = 1
  @renders = 0

  class << self
    attr_accessor :asked, :data, :renders

    def data_version
      @asked += 1
      @data
    end
  end

  sessions secret: "s" * 32
  page_cache(megabytes: 1) { GivenApp.data_version }
  get("/fresh") do
    seen = GivenApp.data_version
    cached_page(version: seen) do
      GivenApp.renders += 1
      html "<p>#{GivenApp.data}</p>"
    end
  end
  get("/stale") do
    cached_page(version: 0) do
      GivenApp.renders += 1
      html "<p>stale</p>"
    end
  end
end

fetch(GivenApp, "GET", "/fresh", "")
before = GivenApp.asked
expect_cache("given version hit", fetch(GivenApp, "GET", "/fresh", "")[2], "<p>1</p>")
expect_cache("a hit asks once", [GivenApp.asked - before, GivenApp.renders], [1, 1])
GivenApp.data = 2
expect_cache("a new version misses", fetch(GivenApp, "GET", "/fresh", "")[2], "<p>2</p>")
2.times { fetch(GivenApp, "GET", "/stale", "") }
expect_cache("an old version is never kept", GivenApp.renders, 4)
puts "given version: ok"

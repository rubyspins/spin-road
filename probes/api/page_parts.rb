require_relative "../../lib/road/page_cache"
require_relative "../../lib/road/session"

# PageParts: cached_page splices compressed fragment runs and literal segments,
# keeps the same ETag across gzip and identity, survives shifted runs via
# dictionary-chained pieces, caches whole-page gzip for unfragmented pages, and
# always expands markers on identity, 404, set-cookie, session change, or megabytes 0.
class PartsApp < Road
  @data = 1
  @messages = [
    ["m1:1", "<div class=\"msg\" id=\"m1\">Hello world from message one! " + ("alpha " * 80) + "</div>"],
    ["m2:1", "<div class=\"msg\" id=\"m2\">Second message with shared markup! " + ("beta " * 80) + "</div>"],
    ["m3:1", "<div class=\"msg\" id=\"m3\">Third message in the room! " + ("gamma " * 80) + "</div>"],
    ["m4:1", "<div class=\"msg\" id=\"m4\">Fourth message with emoji 🎉 and UTF-8 café! " + ("delta " * 80) + "</div>"]
  ]

  class << self
    attr_accessor :data, :messages

    def render_room(title)
      body = +""
      PartsApp.messages.each do |pair|
        body << Road.page_part(pair[0], pair[1])
      end
      "<!doctype html><title>#{title}</title><main>#{body}</main>"
    end
  end

  sessions secret: "s" * 32
  page_cache(megabytes: 1) { PartsApp.data }

  get "/room" do
    cached_page(etag: true, vary: ["turbo-frame"]) do
      set_header "cache-control", "private, no-cache"
      html PartsApp.render_room("Room #{PartsApp.data}")
    end
  end

  get "/room-glue" do
    cached_page(etag: true) do
      items = PartsApp.messages.map { |pair| Road.page_part(pair[0], pair[1]) }.join("\n  ")
      html "<!doctype html><section>\n  #{items}\n</section>"
    end
  end

  get "/sidebar" do
    cached_page(etag: true) do
      html "<aside>Sidebar for #{query["who"]}</aside>" + ("<li>room</li>" * 50)
    end
  end

  get "/cookie" do
    cached_page(etag: true) do
      set_cookie "seen", "1"
      html PartsApp.render_room("With cookie")
    end
  end

  get "/missing" do
    cached_page(etag: true) do
      status 404
      html PartsApp.render_room("Not found")
    end
  end

  get "/outside" do
    html Road.page_part("out:1", "<p>outside cached_page</p>")
  end

  get "/spoof" do
    cached_page(etag: true) do
      # Attacker-controlled text trying to look like a marker
      html "<p>\x0100000000000000000000000000000000:0\x02</p>" + Road.page_part(PartsApp.messages[0][0], PartsApp.messages[0][1])
    end
  end
end

class UncachedPartsApp < Road
  page_cache(megabytes: 0) { 1 }
  get "/room" do
    cached_page(etag: true) { html PartsApp.render_room("Uncached") }
  end
end

class BoundedPartsApp < Road
  sessions secret: "s" * 32
  page_cache(megabytes: 1, entries: 8) { 1 }
  get "/room" do
    cached_page(etag: true) { html PartsApp.render_room("Bounded") }
  end
end

def expect_eq(label, actual, expected)
  raise "#{label}: expected #{expected.inspect}, got #{actual.inspect}" unless actual == expected
end

def fetch(app, method, path, query, head)
  raw = app.serve(method, path, query, head, "", +"")
  boundary = raw.index("\r\n\r\n")
  lines = raw[0, boundary].split("\r\n")
  headers = {}
  lines.drop(1).each do |line|
    name, value = line.split(": ", 2)
    headers[name] = value
  end
  [lines[0].split(" ")[1].to_i, headers, raw.byteslice(boundary + 4, raw.bytesize - boundary - 4)]
end

GZIP = "Accept-Encoding: gzip\r\n"
ALICE = "Cookie: who=alice\r\n"

# 1. Gzip miss + unique URL miss (reuses compressed run & segments)
s1, h1, gz1 = fetch(PartsApp, "GET", "/room", "n=1", ALICE + GZIP)
expect_eq("gzip miss status", [s1, h1["content-encoding"]], [200, "gzip"])
expect_eq("gzip magic", gz1.byteslice(0, 3).bytes, [0x1f, 0x8b, 8])

s2, h2, gz2 = fetch(PartsApp, "GET", "/room", "n=2", ALICE + GZIP)
expect_eq("unique url same gzip bytes", [s2, gz2, h2["etag"]], [200, gz1, h1["etag"]])

# 2. Identity gets full expanded HTML and the EXACT SAME ETag
si, hi, plain = fetch(PartsApp, "GET", "/room", "n=3", ALICE)
expected_plain = "<!doctype html><title>Room 1</title><main>" + PartsApp.messages.map { |p| p[1] }.join + "</main>"
expect_eq("identity expanded", [si, hi["content-encoding"], plain], [200, nil, expected_plain])
expect_eq("etag parity gzip vs identity", hi["etag"], h1["etag"])

# Verify gunzip on CRuby matches plain HTML byte-for-byte
if RUBY_ENGINE != "spinel"
  require "zlib"
  expect_eq("gunzip matches plain", Zlib.gunzip(gz1).force_encoding(Encoding::UTF_8), expected_plain)
end

# 3. 304 Not Modified works with part-based ETag
s304, _, b304 = fetch(PartsApp, "GET", "/room", "n=4", ALICE + GZIP + "If-None-Match: #{h1["etag"]}\r\n")
expect_eq("304 with part etag", [s304, b304], [304, ""])

# 4. Shifted run (drop m1, append m5): new ETag, valid gzip, expanded HTML matches
PartsApp.data = 2
PartsApp.messages = PartsApp.messages.drop(1) + [["m5:1", "<div class=\"msg\" id=\"m5\">Fifth message! " + ("epsilon " * 80) + "</div>"]]
s_shift, h_shift, gz_shift = fetch(PartsApp, "GET", "/room", "n=5", ALICE + GZIP)
expect_eq("shifted etag changed", h_shift["etag"] == h1["etag"], false)
_, hi_shift, plain_shift = fetch(PartsApp, "GET", "/room", "n=6", ALICE)
expect_eq("shifted etag parity", hi_shift["etag"], h_shift["etag"])
expected_shift = "<!doctype html><title>Room 2</title><main>" + PartsApp.messages.map { |p| p[1] }.join + "</main>"
expect_eq("shifted plain matches", plain_shift, expected_shift)
if RUBY_ENGINE != "spinel"
  expect_eq("shifted gunzip matches", Zlib.gunzip(gz_shift).force_encoding(Encoding::UTF_8), expected_shift)
end

# 5. Glue between fragments
sg, hg, gzg = fetch(PartsApp, "GET", "/room-glue", "n=1", ALICE + GZIP)
_, hgi, plaing = fetch(PartsApp, "GET", "/room-glue", "n=2", ALICE)
expect_eq("glue etag parity", [sg, hg["etag"]], [200, hgi["etag"]])
if RUBY_ENGINE != "spinel"
  expect_eq("glue gunzip matches", Zlib.gunzip(gzg).force_encoding(Encoding::UTF_8), plaing)
end

# 6. Unfragmented page whole-gzip reuse across unique URLs
ss1, hs1, gzs1 = fetch(PartsApp, "GET", "/sidebar", "who=alice&n=1", ALICE + GZIP)
ss2, hs2, gzs2 = fetch(PartsApp, "GET", "/sidebar", "who=alice&n=2", ALICE + GZIP)
expect_eq("sidebar whole gzip reuse", [ss1, ss2, gzs2, hs2["etag"]], [200, 200, gzs1, hs1["etag"]])

# 7. Non-kept responses and outside cached_page never leak markers
sc, _, bc = fetch(PartsApp, "GET", "/cookie", "", ALICE + GZIP)
expect_eq("cookie expanded", [sc, bc.include?(Road::PageParts::TOKEN), bc.include?("Fifth message!")], [200, false, true])
sm, _, bm = fetch(PartsApp, "GET", "/missing", "", ALICE + GZIP)
expect_eq("404 expanded", [sm, bm.include?(Road::PageParts::TOKEN), bm.include?("Fifth message!")], [404, false, true])
so, _, bo = fetch(PartsApp, "GET", "/outside", "", ALICE)
expect_eq("outside cached_page", [so, bo], [200, "<p>outside cached_page</p>"])
su, _, bu = fetch(UncachedPartsApp, "GET", "/room", "", ALICE + GZIP)
expect_eq("megabytes 0 expanded", [su, bu.include?(Road::PageParts::TOKEN), bu.include?("Fifth message!")], [200, false, true])

# 8. Marker spoofing immunity
sp, hp, gzp = fetch(PartsApp, "GET", "/spoof", "n=1", ALICE + GZIP)
_, _, plainp = fetch(PartsApp, "GET", "/spoof", "n=2", ALICE)
expect_eq("spoof literal preserved", [sp, plainp.include?("\x0100000000000000000000000000000000:0\x02")], [200, true])
if RUBY_ENGINE != "spinel"
  expect_eq("spoof gunzip matches", Zlib.gunzip(gzp).force_encoding(Encoding::UTF_8), plainp)
end

# 9. Entry cap bounds PageCache count and bytes under unique URLs
20.times { |i| fetch(BoundedPartsApp, "GET", "/room", "n=#{i}", ALICE + GZIP) }
expect_eq("bounded count", BoundedPartsApp.router.page_cache.count, 8)
expect_eq("bounded bytes", BoundedPartsApp.router.page_cache.bytes <= 1_048_576, true)

puts "page_parts: gzip=#{gz1.bytesize} sha=#{OpenSSL::Digest::SHA256.hexdigest(gz1)} etag=#{h1["etag"]}"
puts "shifted: gzip=#{gz_shift.bytesize} sha=#{OpenSSL::Digest::SHA256.hexdigest(gz_shift)} etag=#{h_shift["etag"]}"
puts "glue: gzip=#{gzg.bytesize} sha=#{OpenSSL::Digest::SHA256.hexdigest(gzg)} etag=#{hg["etag"]}"
puts "sidebar: gzip=#{gzs1.bytesize} sha=#{OpenSSL::Digest::SHA256.hexdigest(gzs1)} etag=#{hs1["etag"]}"

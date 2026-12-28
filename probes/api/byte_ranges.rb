# frozen_string_literal: true

# Parity probe for HTTP byte ranges (RFC 9110 section 14) on static, send_file,
# Response#send_path and Road::Assets: 206 Partial Content (closed, open-ended, suffix,
# clamped end, multi-chunk across 64 KiB boundary), 416 Range Not Satisfiable, malformed
# and multi-range fallback to 200, strong If-Range against ETag, If-None-Match precedence,
# HEAD without a body, empty files, and non-GET/HEAD methods. Identical on CRuby and Spinel.
require_relative "../../lib/road"
require_relative "../../lib/road/conditional_get"
require_relative "../../lib/road/assets"

def rm_tree(dir)
  return unless File.exist?(dir) || File.symlink?(dir)

  if File.symlink?(dir) || !File.directory?(dir)
    File.delete(dir)
    return
  end
  Dir.children(dir).each { |child| rm_tree("#{dir}/#{child}") }
  Dir.rmdir(dir)
end

BASE = "build/byte-ranges-probe-#{Process.pid}"
STATIC_DIR = "#{BASE}/static"
ASSETS_DIR = "#{BASE}/assets"
rm_tree(BASE)
Dir.mkdir("build") unless Dir.exist?("build")
Dir.mkdir(BASE)
Dir.mkdir(STATIC_DIR)
Dir.mkdir(ASSETS_DIR)

ALPHA = "0123456789abcdef" # 16 bytes
File.binwrite("#{STATIC_DIR}/alpha.bin", ALPHA)
File.binwrite("#{STATIC_DIR}/empty.bin", "")
# 150 KiB deterministic file (> 2 * Road::CHUNK) to verify seeking and multi-chunk boundaries.
BIG_DATA = (0...150).map { |i| format("%04d", i) * 256 }.join.b
File.binwrite("#{STATIC_DIR}/big.bin", BIG_DATA)
File.binwrite("#{ASSETS_DIR}/clip.txt", "ABCDEFGHIJ")

class RangeProbeApp < Road
  static "/files", STATIC_DIR

  get "/tagged" do
    etag "v1"
    res.send_path("application/octet-stream", "#{STATIC_DIR}/alpha.bin")
  end

  get "/tagged-after" do
    res.send_path("application/octet-stream", "#{STATIC_DIR}/alpha.bin")
    etag "v2"
  end

  get "/weak-tagged" do
    etag "w1", weak: true
    res.send_path("application/octet-stream", "#{STATIC_DIR}/alpha.bin")
  end

  post "/post-file" do
    res.send_path("application/octet-stream", "#{STATIC_DIR}/alpha.bin")
  end

  assets ASSETS_DIR, fallback: nil
end

def read_streamed(handler)
  path = handler.file_to_send
  return nil if path.nil?

  chunks = Road::Chunks.new("", path, true, handler.file_offset, handler.file_length)
  out = +"".b
  while (part = chunks.read)
    out << part
  end
  out
end

def check_range(label, method, path, head = "", expected_body: nil)
  raw = RangeProbeApp.serve(method, path, "", head, "", +"")
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  keep = lines[1..].select do |l|
    l.start_with?("accept-ranges:", "content-range:", "content-length:", "content-type:", "etag:")
  end
  streamed = read_streamed(RangeProbeApp.handler)
  body = streamed.nil? ? raw.byteslice(sep + 4, raw.bytesize - sep - 4) : streamed
  if expected_body
    raise "#{label}: body mismatch (#{body.bytesize} vs #{expected_body.bytesize})" unless body == expected_body

    shown = "match=#{body.bytesize}B"
  else
    shown = body.inspect
  end
  puts "#{label}: #{lines[0]} [#{keep.join(" | ")}] file=#{!streamed.nil?} body=#{shown}"
  etag_line = lines[1..].find { |l| l.start_with?("etag: ") }
  etag_line ? etag_line.delete_prefix("etag: ") : nil
end

begin
  # Basic static / send_file ranges
  check_range("full", "GET", "/files/alpha.bin")
  check_range("closed 0-9", "GET", "/files/alpha.bin", "Range: bytes=0-9\r\n")
  check_range("single byte", "GET", "/files/alpha.bin", "Range: bytes=0-0\r\n")
  check_range("open 5-", "GET", "/files/alpha.bin", "Range: bytes=5-\r\n")
  check_range("suffix -5", "GET", "/files/alpha.bin", "Range: bytes=-5\r\n")
  check_range("suffix past start", "GET", "/files/alpha.bin", "Range: bytes=-500\r\n")
  check_range("end past eof", "GET", "/files/alpha.bin", "Range: bytes=10-500\r\n")
  check_range("uppercase unit", "GET", "/files/alpha.bin", "Range: BYTES=2-5\r\n")

  # Multi-chunk slice spanning > Road::CHUNK (64 KiB)
  expected_slice = BIG_DATA.byteslice(70_000, 70_001)
  check_range("multi-chunk", "GET", "/files/big.bin", "Range: bytes=70000-140000\r\n", expected_body: expected_slice)

  # Out of range -> 416
  check_range("past eof", "GET", "/files/alpha.bin", "Range: bytes=16-\r\n")
  check_range("start past eof", "GET", "/files/alpha.bin", "Range: bytes=16-20\r\n")
  check_range("suffix zero", "GET", "/files/alpha.bin", "Range: bytes=-0\r\n")
  check_range("huge start", "GET", "/files/alpha.bin", "Range: bytes=99999999999999999999999-\r\n")
  check_range("huge end clamped", "GET", "/files/alpha.bin", "Range: bytes=12-99999999999999999999999\r\n")

  # Empty file
  check_range("empty full", "GET", "/files/empty.bin")
  check_range("empty range 0-0", "GET", "/files/empty.bin", "Range: bytes=0-0\r\n")
  check_range("empty suffix", "GET", "/files/empty.bin", "Range: bytes=-5\r\n")

  # Malformed and multi-range -> full 200
  check_range("inverted", "GET", "/files/alpha.bin", "Range: bytes=10-5\r\n")
  check_range("multi-range", "GET", "/files/alpha.bin", "Range: bytes=0-2, 5-7\r\n")
  check_range("other unit", "GET", "/files/alpha.bin", "Range: items=0-5\r\n")
  check_range("malformed dash", "GET", "/files/alpha.bin", "Range: bytes=-\r\n")
  check_range("malformed letters", "GET", "/files/alpha.bin", "Range: bytes=a-b\r\n")

  # If-Range with strong and weak ETag (before and after send_path)
  check_range("if-range match", "GET", "/tagged", "Range: bytes=0-3\r\nIf-Range: \"v1\"\r\n")
  check_range("if-range match 416", "GET", "/tagged", "Range: bytes=99-\r\nIf-Range: \"v1\"\r\n")
  check_range("if-range miss", "GET", "/tagged", "Range: bytes=0-3\r\nIf-Range: \"old\"\r\n")
  check_range("if-range weak header", "GET", "/tagged", "Range: bytes=0-3\r\nIf-Range: W/\"v1\"\r\n")
  check_range("if-range date", "GET", "/tagged", "Range: bytes=0-3\r\nIf-Range: Wed, 21 Oct 2015 07:28:00 GMT\r\n")
  check_range("if-range no etag", "GET", "/files/alpha.bin", "Range: bytes=0-3\r\nIf-Range: \"v1\"\r\n")
  check_range("if-range tag after send_path", "GET", "/tagged-after", "Range: bytes=4-7\r\nIf-Range: \"v2\"\r\n")
  check_range("if-range weak etag", "GET", "/weak-tagged", "Range: bytes=0-3\r\nIf-Range: \"w1\"\r\n")
  check_range("if-none-match wins", "GET", "/tagged", "Range: bytes=0-3\r\nIf-None-Match: \"v1\"\r\n")

  # HEAD answers like GET without a body
  check_range("head full", "HEAD", "/files/alpha.bin")
  check_range("head 206", "HEAD", "/files/alpha.bin", "Range: bytes=2-6\r\n")
  check_range("head 416", "HEAD", "/files/alpha.bin", "Range: bytes=99-\r\n")

  # Non-GET/HEAD ignores Range
  check_range("post ignores range", "POST", "/post-file", "Range: bytes=0-3\r\n")

  # Road::Assets with its computed ETag + If-Range
  asset_etag = check_range("asset full", "GET", "/clip.txt")
  check_range("asset 206", "GET", "/clip.txt", "Range: bytes=3-7\r\nIf-Range: #{asset_etag}\r\n")
  # A 416 doesn't inherit the file's cache lifetime
  ["bytes=0-3", "bytes=99-"].each do |range|
    raw = RangeProbeApp.serve("GET", "/clip.txt", "", "Range: #{range}\r\n", "", +"")
    puts "asset cache #{range}: #{raw[9, 3]} #{raw.include?("cache-control: ")}"
  end
  check_range("asset if-range miss", "GET", "/clip.txt", "Range: bytes=3-7\r\nIf-Range: \"stale\"\r\n")
ensure
  rm_tree(BASE)
end

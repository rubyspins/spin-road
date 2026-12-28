# frozen_string_literal: true

# CRuby-only Rack probe for HTTP byte ranges: verifies 200 FileBody (with to_path),
# 206 RangeFileBody (without to_path, streaming the requested byte slice in chunks),
# 416 Range Not Satisfiable, If-Range with ETag, and HEAD without a body.
require_relative "../../lib/road"
require_relative "../../lib/road/conditional_get"
require "fileutils"
require "tmpdir"

Dir.mktmpdir("road-rack-ranges") do |dir|
  data = (0...150).map { |i| format("%04d", i) * 256 }.join.b
  File.binwrite("#{dir}/alpha.bin", "0123456789abcdef")
  File.binwrite("#{dir}/big.bin", data)

  app = Class.new(Road) do
    static "/files", dir

    get "/tagged" do
      etag "v1"
      res.send_path("application/octet-stream", "#{dir}/alpha.bin")
    end
  end

  def read_body(body)
    out = +"".b
    body.each { |chunk| out << chunk }
    out
  end

  def fail!(msg) = abort "rack byte_ranges: #{msg}"

  # 200 full file keeps to_path on FileBody
  s, h, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/alpha.bin" })
  fail!("200 status #{s}") unless s == 200
  fail!("200 accept-ranges #{h["accept-ranges"]}") unless h["accept-ranges"] == "bytes"
  fail!("200 to_path missing") unless b.respond_to?(:to_path)
  fail!("200 body") unless read_body(b) == "0123456789abcdef"

  # 206 partial file omits to_path (so Rack::Sendfile won't send the whole file) and slices cleanly
  s, h, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/alpha.bin", "HTTP_RANGE" => "bytes=4-9" })
  fail!("206 status #{s}") unless s == 206
  fail!("206 content-range #{h["content-range"]}") unless h["content-range"] == "bytes 4-9/16"
  fail!("206 content-length #{h["content-length"]}") unless h["content-length"] == "6"
  fail!("206 must not expose to_path") if b.respond_to?(:to_path)
  fail!("206 body") unless read_body(b) == "456789"

  # Multi-chunk 206 over > 64 KiB
  s, h, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/big.bin", "HTTP_RANGE" => "bytes=70000-140000" })
  fail!("big 206 status #{s}") unless s == 206
  fail!("big 206 length #{h["content-length"]}") unless h["content-length"] == "70001"
  fail!("big 206 body") unless read_body(b) == data.byteslice(70_000, 70_001)

  # Suffix and open-ended
  s, h, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/alpha.bin", "HTTP_RANGE" => "bytes=-4" })
  fail!("suffix #{s} #{read_body(b)}") unless s == 206 && h["content-range"] == "bytes 12-15/16" && read_body(b) == "cdef"

  s, h, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/alpha.bin", "HTTP_RANGE" => "bytes=12-" })
  fail!("open #{s} #{read_body(b)}") unless s == 206 && h["content-range"] == "bytes 12-15/16" && read_body(b) == "cdef"

  # 416 unsatisfiable
  s, h, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/alpha.bin", "HTTP_RANGE" => "bytes=99-" })
  fail!("416 status #{s}") unless s == 416
  fail!("416 content-range #{h["content-range"]}") unless h["content-range"] == "bytes */16"
  fail!("416 body") unless read_body(b).empty?

  # Multi-range & malformed fall back to 200
  s, _, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/alpha.bin", "HTTP_RANGE" => "bytes=0-1, 4-5" })
  fail!("multi-range #{s}") unless s == 200 && read_body(b) == "0123456789abcdef"

  s, = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/files/alpha.bin", "HTTP_RANGE" => "bytes=\xFF-" })
  fail!("invalid bytes #{s}") unless s == 200

  # If-Range match vs mismatch
  s, _, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/tagged", "HTTP_RANGE" => "bytes=0-3", "HTTP_IF_RANGE" => '"v1"' })
  fail!("if-range match #{s}") unless s == 206 && read_body(b) == "0123"

  s, _, b = app.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/tagged", "HTTP_RANGE" => "bytes=0-3", "HTTP_IF_RANGE" => '"stale"' })
  fail!("if-range miss #{s}") unless s == 200 && read_body(b) == "0123456789abcdef"

  # HEAD with Range returns 206 headers and empty body
  s, h, b = app.call({ "REQUEST_METHOD" => "HEAD", "PATH_INFO" => "/files/alpha.bin", "HTTP_RANGE" => "bytes=2-6" })
  fail!("head 206 #{s}") unless s == 206 && h["content-range"] == "bytes 2-6/16" && h["content-length"] == "5" && read_body(b).empty?

  puts "rack byte_ranges ok"
end

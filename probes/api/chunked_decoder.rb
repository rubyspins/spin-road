# Unit parity probe for Road::Server framing validation and ChunkedBody decoding.
# Exercises every valid and malformed framing/chunked case both whole and one byte at
# a time, plus memory-to-disk spooling and cleanup.
require_relative "../../lib/road/server"

def framing_tag(headers, version = "HTTP/1.1")
  f = Road::Server.parse_framing(headers, version)
  return f.error.to_s if f.error

  "#{f.chunked ? "chunked" : "len=#{f.length}"}#{"+100" if f.expect_continue}"
end

def decode_once(raw, step:, limit: 1024, spool_at: 4096)
  dec = Road::Server::ChunkedBody.new("POST", "/t", "Host: x", limit, spool_at)
  rest = +""
  i = 0
  while i < raw.bytesize
    part = raw.byteslice(i, step)
    out = dec.feed(part)
    if dec.error
      code = dec.error.byteslice(9, 3)
      dec.discard
      return "err:#{code}"
    end
    if dec.done?
      rest << out
      rest << raw.byteslice(i + step, raw.bytesize - i - step) if i + step < raw.bytesize
      break
    end
    i += step
  end
  unless dec.done?
    dec.discard
    return "incomplete"
  end
  dec.close
  spooled = !dec.path.nil?
  data = spooled ? File.binread(dec.path) : dec.body
  headers_kept = dec.headers == "Host: x"
  dec.discard
  "ok:bytes=#{data.bytesize}:spooled=#{spooled}:headers_kept=#{headers_kept}:rest=#{rest.bytesize}:data=#{if data.bytesize <= 32
                                                                                                            data.inspect
else
  data.byteslice(
    0, 8
).inspect
                                                                                                          end}"
end

def check_decode(label, raw, limit: 1024, spool_at: 4096)
  whole = decode_once(raw, step: raw.bytesize > 0 ? raw.bytesize : 1, limit:, spool_at:)
  by_one = decode_once(raw, step: 1, limit:, spool_at:)
  raise "#{label}: whole=#{whole} != by_one=#{by_one}" unless whole == by_one

  puts "#{label}: #{whole}"
end

# Framing cases
[
  ["empty headers", "", "HTTP/1.1"],
  ["content-length", "Host: x\r\nContent-Length: 42", "HTTP/1.1"],
  ["chunked", "Host: x\r\nTransfer-Encoding: chunked", "HTTP/1.1"],
  ["chunked mixed case and ows", "Host: x\r\ntransfer-encoding: \tChunked ", "HTTP/1.1"],
  ["chunked + expect 100", "Host: x\r\nTransfer-Encoding: chunked\r\nExpect: 100-Continue", "HTTP/1.1"],
  ["unknown expect", "Host: x\r\nExpect: something-else", "HTTP/1.1"],
  ["te + cl", "Transfer-Encoding: chunked\r\nContent-Length: 5", "HTTP/1.1"],
  ["cl + te", "Content-Length: 5\r\nTransfer-Encoding: chunked", "HTTP/1.1"],
  ["repeated te", "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked", "HTTP/1.1"],
  ["repeated cl", "Content-Length: 5\r\nContent-Length: 5", "HTTP/1.1"],
  ["te gzip", "Transfer-Encoding: gzip", "HTTP/1.1"],
  ["te gzip, chunked", "Transfer-Encoding: gzip, chunked", "HTTP/1.1"],
  ["te chunked, chunked", "Transfer-Encoding: chunked, chunked", "HTTP/1.1"],
  ["te identity", "Transfer-Encoding: identity", "HTTP/1.1"],
  ["te empty", "Transfer-Encoding: ", "HTTP/1.1"],
  ["te param", "Transfer-Encoding: chunked;q=1", "HTTP/1.1"],
  ["chunked on HTTP/1.0", "Host: x\r\nTransfer-Encoding: chunked", "HTTP/1.0"],
  ["space before colon", "Transfer-Encoding : chunked", "HTTP/1.1"],
  ["leading space obs-fold", " Transfer-Encoding: chunked", "HTTP/1.1"],
  ["bare lf in headers", "Host: x\nTransfer-Encoding: chunked", "HTTP/1.1"],
  ["bare cr in headers", "Host: x\rTransfer-Encoding: chunked", "HTTP/1.1"],
  ["bad framing beats bad expect", "Transfer-Encoding: gzip\r\nExpect: foo", "HTTP/1.1"]
].each do |label, headers, version|
  puts "framing #{label}: #{framing_tag(headers, version)}"
end

# Size-line parser edge cases
[
  ["zero", "0"],
  ["leading zeros", "0000"],
  ["hex upper/lower", "1aF"],
  ["15 hex digits", "fffffffffffffff"],
  ["16 hex digits", "ffffffffffffffff"],
  ["16 zeros", "0000000000000000"],
  ["empty", ""],
  ["plus sign", "+5"],
  ["minus sign", "-5"],
  ["0x prefix", "0x5"],
  ["leading space", " 5"],
  ["trailing space", "5 "],
  ["non-hex", "1g"],
  ["ext flag", "5;flag"],
  ["ext kv", "5;a=1;b=two"],
  ["ext quoted semi", "5 ; a = \"hi;\\\"there\\\"\" ; b=2"],
  ["ext empty", "5;"],
  ["ext missing val", "5;a="],
  ["ext unclosed quote", "5;a=\"hi"],
  ["ext trailing space", "5;a=1 "]
].each do |label, line|
  puts "size #{label}: #{Road::Server::ChunkedBody.parse_size_line(line)}"
end

# ChunkedBody decoder cases (whole == 1-byte-at-a-time)
check_decode("empty chunked", "0\r\n\r\n")
check_decode("single chunk", "5\r\nhello\r\n0\r\n\r\n")
check_decode("multi chunk + ext + hex", "4;ext=1\r\nWiki\r\n5 ; a=\"x;y\"\r\npedia\r\nE\r\n in\r\n\r\nchunks.\r\n0000;last\r\n\r\n")
check_decode("binary with nul", "4\r\na\x00\xFFb\r\n0\r\n\r\n".b)
check_decode("trailers dropped", "5\r\nhello\r\n0\r\nX-Check: 123\r\nX-Other: ok\r\n\r\n")
check_decode("pipelined after chunked", "5\r\nhello\r\n0\r\n\r\nGET /next HTTP/1.1\r\n\r\n")
check_decode("exact limit", "5\r\nhello\r\n5\r\nworld\r\n0\r\n\r\n", limit: 10)
check_decode("one over limit", "5\r\nhello\r\n6\r\nworlds\r\n0\r\n\r\n", limit: 10)
check_decode("over limit before data", "b\r\n", limit: 10)
check_decode("zero limit empty ok", "0\r\n\r\n", limit: 0)
check_decode("zero limit non-empty 413", "1\r\na\r\n0\r\n\r\n", limit: 0)
check_decode("bad size empty", "\r\n0\r\n\r\n")
check_decode("bad size signed", "+5\r\nhello\r\n0\r\n\r\n")
check_decode("bad size too long", "1000000000000000\r\n")
check_decode("bad size non-hex", "zz\r\n")
check_decode("bare lf on size", "5\nhello\r\n0\r\n\r\n")
check_decode("bare cr on size", "5\rhello\r\n0\r\n\r\n")
check_decode("bare lf after data", "5\r\nhello\n0\r\n\r\n")
check_decode("missing crlf after data", "5\r\nhello0\r\n\r\n")
check_decode("bare lf after last chunk", "0\r\n\n")
check_decode("bare lf in trailer", "0\r\nX-A: 1\n\r\n")
check_decode("smuggled request in trailer", "0\r\nGET /evil HTTP/1.1\r\n\r\n")
check_decode("trailer over MAX_HEAD", "0\r\nX-Pad: #{"a" * 8200}\r\n\r\n")
check_decode("size line over MAX_HEAD", "5;#{"a" * 8200}\r\n")

# Spooling across SPOOL_AT and cleanup in a private TMPDIR
tmp = "#{ENV.fetch("TMPDIR", "/tmp").delete_suffix("/")}/road-chunked-unit-#{Process.pid}"
Dir.mkdir(tmp) unless Dir.exist?(tmp)
prev_tmp = ENV["TMPDIR"]
ENV["TMPDIR"] = tmp
begin
  big = "30\r\n#{"A" * 48}\r\n30\r\n#{"B" * 48}\r\n0\r\n\r\n"
  check_decode("spooled across threshold", big, limit: 200, spool_at: 64)
  check_decode("spooled then over limit", "30\r\n#{"A" * 48}\r\n30\r\n#{"B" * 48}\r\n20\r\n", limit: 100, spool_at: 64)
  # Partial disconnect mid-spool leaves no files after discard
  dec = Road::Server::ChunkedBody.new("POST", "/t", "Host: x", 200, 32)
  dec.feed("30\r\n#{"C" * 40}")
  had_file = !dec.path.nil? && File.exist?(dec.path)
  dec.discard
  puts "mid-spool disconnect: had_file=#{had_file} left=#{Dir.children(tmp).size}"
ensure
  ENV["TMPDIR"] = prev_tmp
  Dir.children(tmp).each do |f|
    File.delete("#{tmp}/#{f}")
  rescue StandardError
    nil
  end
  begin
    Dir.rmdir(tmp)
  rescue StandardError
    nil
  end
end

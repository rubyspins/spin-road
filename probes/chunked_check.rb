# Real-HTTP parity probe for chunked request bodies, strict anti-smuggling checks,
# Expect: 100-continue, and memory-to-disk spooling cleanup.
# Runs against CRuby or the compiled native binary; both outputs must match byte for byte.
require "socket"
require "timeout"
require "tmpdir"

SMUGGLED = "GET /smuggled HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"

def chunk_encode(data, slice: 1024)
  out = +"".b
  off = 0
  while off < data.bytesize
    part = data.byteslice(off, slice)
    out << part.bytesize.to_s(16) << "\r\n" << part << "\r\n"
    off += part.bytesize
  end
  out << "0\r\n\r\n"
end

def multipart(note, filename, data)
  b = "ChunkBound99"
  body = "--#{b}\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\n#{note}\r\n" \
         "--#{b}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"#{filename}\"\r\n" \
         "Content-Type: application/octet-stream\r\n\r\n".b + data.b + "\r\n--#{b}--\r\n".b
  [b, body]
end

def byte_sum(data)
  sum = 0
  data.each_byte { |b| sum = (sum + b) % 4_294_967_296 }
  sum
end

# Sends raw either all at once (by_byte: false) or one byte at a time (by_byte: true).
def exchange(port, raw, by_byte: false, close_write: true)
  sock = TCPSocket.new("127.0.0.1", port)
  sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
  out = +"".b
  if by_byte
    i = 0
    while i < raw.bytesize
      begin
        sock.write(raw.byteslice(i, 1))
      rescue Errno::EPIPE, Errno::ECONNRESET
        break
      end
      # Drain any early response (100 Continue, 400, 413) so the socket never deadlocks.
      loop do
        part = sock.read_nonblock(4096, exception: false)
        break if part == :wait_readable

        if part.nil?
          i = raw.bytesize
          break
        end
        out << part
      rescue Errno::ECONNRESET
        i = raw.bytesize
        break
      end
      i += 1
    end
  else
    begin
      sock.write(raw)
    rescue Errno::EPIPE, Errno::ECONNRESET
    end
  end
  begin
    sock.close_write if close_write
  rescue StandardError
    nil
  end
  Timeout.timeout(10) do
    loop do
      out << sock.readpartial(65_536)
    rescue EOFError, Errno::ECONNRESET
      break
    end
  end
  out
ensure
  begin
    sock&.close
  rescue StandardError
    nil
  end
end

# Summarizes one or more HTTP responses (including 100 Continue) on a single connection.
def summarize(raw)
  parts = []
  rest = raw
  while rest && !rest.empty?
    head, tail = rest.split("\r\n\r\n", 2)
    break if head.nil?

    status = head.lines.first.to_s.chomp
    if status.start_with?("HTTP/1.1 100 ")
      parts << status
      rest = tail
      next
    end
    cl = head[/^content-length:[ \t]*(\d+)/i, 1]
    if cl
      len = cl.to_i
      body = (tail || "").byteslice(0, len) || ""
      rest = (tail || "").byteslice(len, (tail || "").bytesize) || ""
    else
      body = tail || ""
      rest = ""
    end
    allow = head[/^allow:[ \t]*([^\r\n]+)/i, 1]
    extra = allow ? " [allow: #{allow}]" : ""
    parts << "#{status}#{extra} #{body}"
  end
  parts.join(" | ")
end

def check_both(port, label, raw)
  whole = summarize(exchange(port, raw, by_byte: false))
  by_one = summarize(exchange(port, raw, by_byte: true))
  raise "#{label}: whole=#{whole.inspect} != by_one=#{by_one.inspect}" unless whole == by_one

  puts "#{label}: #{whole}"
end

def check_refusal(port, label, raw, expect_status)
  # Append a valid smuggled request after the malformed one; connection must close
  # with a Connection: close header without ever executing /smuggled.
  payload = raw + SMUGGLED
  raw_whole = exchange(port, payload, by_byte: false, close_write: false)
  raw_one = exchange(port, payload, by_byte: true, close_write: false)
  head_whole = raw_whole.split("\r\n\r\n", 2).first.to_s
  head_one = raw_one.split("\r\n\r\n", 2).first.to_s
  raise "#{label}: missing connection: close (whole)" unless head_whole.match?(/^connection:[ \t]*close[ \t]*$/i)
  raise "#{label}: missing connection: close (by_one)" unless head_one.match?(/^connection:[ \t]*close[ \t]*$/i)

  whole = summarize(raw_whole)
  by_one = summarize(raw_one)
  raise "#{label}: whole=#{whole.inspect} != by_one=#{by_one.inspect}" unless whole == by_one
  unless whole == "HTTP/1.1 #{expect_status} " || whole.start_with?("HTTP/1.1 #{expect_status} ")
    raise "#{label}: expected #{expect_status}, got #{whole.inspect}"
  end
  raise "#{label}: second response leaked: #{whole.inspect}" if whole.include?(" | ")

  puts "refuse #{label}: #{whole.strip}"
end

def check_interactive_100(port, label, head, body)
  sock = TCPSocket.new("127.0.0.1", port)
  sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
  sock.write(head)
  interim = +""
  Timeout.timeout(5) do
    interim << sock.readpartial(1024) until interim.include?("\r\n\r\n")
  end
  raise "#{label}: expected 100 Continue, got #{interim.inspect}" unless interim == "HTTP/1.1 100 Continue\r\n\r\n"

  sock.write(body)
  sock.close_write
  rest = +""
  Timeout.timeout(5) do
    loop do
      rest << sock.readpartial(65_536)
    rescue EOFError
      break
    end
  end
  puts "#{label}: #{summarize(interim + rest)}"
ensure
  begin
    sock&.close
  rescue StandardError
    nil
  end
end

Dir.mktmpdir do |tmp|
  port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
  env = {
    "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1",
    "MAX_BODY" => "1000", "SPOOL_AT" => "4096", "IDLE_TIMEOUT" => "1", "TMPDIR" => tmp
  }
  pid = Process.spawn(env, *ARGV, out: File::NULL)
  begin
    Timeout.timeout(5) do
      loop do
        TCPSocket.new("127.0.0.1", port).close
        break
      rescue Errno::ECONNREFUSED
        sleep 0.025
      end
    end

    # Valid table (each verified whole AND 1 byte at a time)
    b_small, mp_small = multipart("hi", "small.txt", "chunked-file-bytes")
    utf8 = '{"name":"Олена 雪"}'
    valid = [
      ["empty chunked",
       "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n0\r\n\r\n"],
      ["single chunk",
       "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n"],
      ["multi chunk + ext + hex",
       "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\nConnection: close\r\n\r\n" \
       "4;ext=1\r\nWiki\r\n5 ; a=\"x;y\"\r\npedia\r\nE\r\n in\r\n\r\nchunks.\r\n0000;last\r\n\r\n"],
      ["json_body chunked",
       "POST /json HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" \
       "#{chunk_encode('{"name":"ada","count":7}', slice: 10)}"],
      ["json_body UTF-8",
       "POST /json-block HTTP/1.1\r\nHost: x\r\nContent-Length: #{utf8.bytesize}\r\nConnection: close\r\n\r\n#{utf8}"],
      ["json_body UTF-8 chunked",
       "POST /json-block HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" \
       "#{chunk_encode(utf8, slice: 10)}"],
      ["json_body UTF-8 malformed",
       "POST /json-block HTTP/1.1\r\nHost: x\r\nContent-Length: #{utf8.bytesize - 1}\r\nConnection: close\r\n\r\n" \
       "#{utf8.byteslice(0, utf8.bytesize - 1)}"],
      ["multipart upload chunked",
       "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=#{b_small}\r\n" \
       "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n#{chunk_encode(mp_small, slice: 37)}"],
      ["trailers dropped",
       "POST /headers HTTP/1.1\r\nHost: x\r\nX-Real: ok\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" \
       "5\r\nhello\r\n0\r\nX-Trailer: injected\r\nX-Real: spoofed\r\n\r\n"],
      ["route limit exact (3000)",
       "POST /limited HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" \
       "#{chunk_encode("a" * 3000, slice: 1000)}"],
      ["default MAX_BODY exact (1000)",
       "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" \
       "#{chunk_encode("z" * 1000, slice: 250)}"],
      ["pipelined keep-alive after chunked",
       "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n" \
       "GET /ping HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"],
      ["expect 100-continue chunked",
       "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n" \
       "5\r\nhello\r\n0\r\n\r\n"],
      ["expect 100-continue content-length",
       "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nExpect: 100-continue\r\nConnection: close\r\n\r\nhello"],
      ["expect 100-continue on HTTP/1.0 ignored",
       "POST /echo HTTP/1.0\r\nHost: x\r\nContent-Length: 5\r\nExpect: 100-continue\r\nConnection: close\r\n\r\nhello"]
    ]
    valid.each { |label, raw| check_both(port, label, raw) }

    # Interactive 100-continue: pause after head, wait for 100 Continue, then send body.
    check_interactive_100(
      port, "interactive 100-continue chunked",
      "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n",
      "5\r\nhello\r\n0\r\n\r\n"
    )
    check_interactive_100(
      port, "interactive 100-continue content-length",
      "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n",
      "hello"
    )

    # Expect: 100-continue refused before body (no 100 Continue emitted, connection closed,
    # trailing smuggled request never read).
    check_refusal(
      port, "expect 100 over route limit",
      "POST /limited HTTP/1.1\r\nHost: x\r\nContent-Length: 3001\r\nExpect: 100-continue\r\n\r\n",
      "413 Content Too Large"
    )
    check_refusal(
      port, "expect 100 unknown route",
      "POST /nowhere HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n",
      "404 Not Found"
    )
    check_refusal(
      port, "expect 100 wrong method",
      "DELETE /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n",
      "405 Method Not Allowed"
    )
    check_refusal(
      port, "expect unknown value",
      "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nExpect: bogus\r\n\r\n0\r\n\r\n",
      "417 Expectation Failed"
    )

    # Malformed / smuggling refusal table (whole AND 1 byte at a time + trailing SMUGGLED)
    refusals = [
      ["te + cl", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
       "400 Bad Request"],
      ["cl + te", "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
       "400 Bad Request"],
      ["repeated te", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
       "400 Bad Request"],
      ["repeated cl", "POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello", "400 Bad Request"],
      ["te gzip", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n0\r\n\r\n", "400 Bad Request"],
      ["te gzip, chunked", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n", "400 Bad Request"],
      ["te chunked, chunked", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked, chunked\r\n\r\n0\r\n\r\n", "400 Bad Request"],
      ["te identity", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: identity\r\n\r\n0\r\n\r\n", "400 Bad Request"],
      ["te empty", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: \r\n\r\n0\r\n\r\n", "400 Bad Request"],
      ["chunked on HTTP/1.0", "POST /echo HTTP/1.0\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n", "400 Bad Request"],
      ["space before colon", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding : chunked\r\n\r\n0\r\n\r\n", "400 Bad Request"],
      ["empty size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n\r\n0\r\n\r\n", "400 Bad Request"],
      ["plus size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n+5\r\nhello\r\n0\r\n\r\n", "400 Bad Request"],
      ["minus size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\nhello\r\n0\r\n\r\n", "400 Bad Request"],
      ["too long hex size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1000000000000000\r\n", "400 Bad Request"],
      ["0x hex size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0x5\r\nhello\r\n0\r\n\r\n", "400 Bad Request"],
      ["non-hex size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n1g\r\n", "400 Bad Request"],
      ["leading space size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n 5\r\nhello\r\n0\r\n\r\n", "400 Bad Request"],
      ["trailing space size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5 \r\nhello\r\n0\r\n\r\n", "400 Bad Request"],
      ["missing crlf after data", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello0\r\n\r\n", "400 Bad Request"],
      ["bare lf in headers", "POST /echo HTTP/1.1\r\nHost: x\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", "400 Bad Request"],
      ["bare lf on size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\nhello\r\n0\r\n\r\n", "400 Bad Request"],
      ["bare lf after data", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\n0\r\n\r\n", "400 Bad Request"],
      ["bare lf after last chunk", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\n", "400 Bad Request"],
      ["bare lf in trailer", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-A: 1\n\r\n", "400 Bad Request"],
      ["bare cr on size", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\rhello\r\n0\r\n\r\n", "400 Bad Request"],
      ["missing final crlf (smuggled trailer)", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n",
       "400 Bad Request"],
      ["trailers over MAX_HEAD", "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\nX-Pad: #{"a" * 8200}\r\n\r\n",
       "400 Bad Request"],
      ["chunked over default MAX_BODY",
       "POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n#{chunk_encode("a" * 1001, slice: 500)}", "413 Content Too Large"],
      ["chunked over route max_body",
       "POST /limited HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n#{chunk_encode("a" * 3001, slice: 1000)}", "413 Content Too Large"],
      ["chunked over limit before data", "POST /limited HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nbb9\r\n", "413 Content Too Large"]
    ]
    refusals.each { |label, raw, status| check_refusal(port, label, raw, status) }

    # Spooled chunked upload over SPOOL_AT (4096 bytes)
    big_data = Random.new(42).bytes(20_000)
    b_big, mp_big = multipart("spooled-note", "big.bin", big_data)
    raw_big = "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=#{b_big}\r\n" \
              "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n#{chunk_encode(mp_big, slice: 1300)}"
    puts "spooled multipart upload: #{summarize(exchange(port, raw_big))} expected_sum=#{byte_sum(big_data)}"

    # Spooled chunked body crossing SPOOL_AT then exceeding route max_body (65536)
    over_spool = "POST /big HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n" \
                 "2000\r\n#{"x" * 8192}\r\nf000\r\n"
    check_refusal(port, "spooled then over max_body", over_spool, "413 Content Too Large")

    # Spooled chunked upload where client disconnects mid-upload: must leave no temp files
    sock = TCPSocket.new("127.0.0.1", port)
    sock.write("POST /big HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n2000\r\n#{"y" * 8192}\r\n2000\r\n#{"y" * 100}")
    sock.close
    # Ping ensures the event loop has processed the disconnect and cleaned up.
    ping = summarize(exchange(port, "GET /ping HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"))
    raise "ping after disconnect failed: #{ping}" unless ping == "HTTP/1.1 200 OK pong"

    puts "smuggled count: #{summarize(exchange(port, "GET /smuggled-count HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"))}"
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end
  puts "temporary files left: #{Dir.children(tmp).size}"
end

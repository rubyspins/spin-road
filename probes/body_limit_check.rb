# Starts probes/body_limit.rb (CRuby, or its native binary) with MAX_BODY=1000 and a
# private TMPDIR, sends raw requests and prints the status line and body of each: the
# limit exactly, one byte over, another method or path (the default applies), multipart,
# a stated length larger than the limit with a short body, a chunked body, a spooled
# body. Then how many route runs there were and whether any temporary file was left.
require "socket"
require "timeout"
require "tmpdir"

def request(port, raw)
  sock = TCPSocket.new("127.0.0.1", port)
  sock.write(raw)
  sock.close_write
  response = Timeout.timeout(10) { sock.read }
  sock.close
  head, body = response.split("\r\n\r\n", 2)
  "#{head.lines.first.chomp} #{body}"
rescue Errno::ECONNRESET, Errno::EPIPE
  "connection reset"
end

def post(path, body, type = "application/octet-stream", length: body.bytesize)
  "POST #{path} HTTP/1.1\r\nHost: x\r\nContent-Type: #{type}\r\nContent-Length: #{length}\r\nConnection: close\r\n\r\n#{body}"
end

def multipart(bytes)
  b = "XyZ"
  "--#{b}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.bin\"\r\n" \
    "Content-Type: application/octet-stream\r\n\r\n#{"x" * bytes}\r\n--#{b}--\r\n"
end

Dir.mktmpdir do |tmp|
  port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
  env = { "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1", "MAX_BODY" => "1000", "TMPDIR" => tmp }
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
    form = multipart(2800)
    cases = [
      ["route limit, exactly", post("/upload", "a" * 3000)],
      ["route limit, one byte over", post("/upload", "a" * 3001)],
      ["multipart within the limit (#{form.bytesize} bytes)", post("/upload", form, "multipart/form-data; boundary=XyZ")],
      ["multipart over it", post("/upload", multipart(2990), "multipart/form-data; boundary=XyZ")],
      ["stated length over the limit, short body", post("/upload", "a" * 10, length: 5000)],
      ["default, exactly MAX_BODY", post("/other", "a" * 1000)],
      ["default, one byte over", post("/other", "a" * 1001)],
      ["no such route, over MAX_BODY", post("/nowhere", "a" * 1001)],
      ["GET on the limited path, body over MAX_BODY",
       "GET /upload HTTP/1.1\r\nHost: x\r\nContent-Length: 1001\r\nConnection: close\r\n\r\n#{"a" * 1001}"],
      ["spooled, 1.5 MiB", post("/big", "a" * (1_536 * 1024))],
      # Decided from the head: the server answers before the 2 MiB would arrive.
      ["spooled route, stated 2 MiB + 1", post("/big", "a" * 10, length: 2 * 1024 * 1024 + 1)],
      ["chunked", "POST /upload HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n0\r\n\r\n"],
      ["chunked over route limit",
       "POST /upload HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nbb9\r\n#{"a" * 3001}\r\n0\r\n\r\n"]
    ]
    ["invalid", "1x", "0\r\nContent-Length: 1"].each do |length|
      result = request(port, post("/upload", "a", length:))
      raise "invalid length accepted: #{result}" unless result.start_with?("HTTP/1.1 400 ")
    end
    cases.each { |label, raw| puts "#{label}: #{request(port, raw)}" }
    puts "route runs: #{request(port, "GET /runs HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")}"
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end
  puts "temporary files left: #{Dir.children(tmp).size}"
end

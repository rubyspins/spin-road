# Drives probes/streaming.rb on CRuby or as a native binary.
require "json"
require "socket"
require "stringio"
require "timeout"

SLOW_RATE = 1_500_000.0 # bytes a second the slow client reads: 4 MB outlast WRITE_TIMEOUT six times

def free_port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }

def wait_for(port)
  Timeout.timeout(5) do
    loop do
      TCPSocket.new("127.0.0.1", port).close
      break
    rescue Errno::ECONNREFUSED
      sleep 0.025
    end
  end
end

def read_head(sock)
  raw = +""
  raw << sock.readpartial(1) until raw.end_with?("\r\n\r\n")
  lines = raw.split("\r\n")
  status = lines.shift
  headers = {}
  lines.each do |line|
    k, v = line.split(": ", 2)
    (headers[k.downcase] ||= []) << v
  end
  [status, headers]
end

def read_chunked(sock)
  body = +"".b
  loop do
    line = sock.gets("\r\n")
    return [body, false] if line.nil?

    size = line.strip.to_i(16)
    if size == 0
      crlf = sock.read(2)
      return [body, crlf == "\r\n"]
    end
    chunk = sock.read(size)
    return [body, false] if chunk.nil? || chunk.bytesize < size

    crlf = sock.read(2)
    return [body, false] if crlf != "\r\n"

    body << chunk
  end
end

def http_get(port, path, extra: "")
  s = TCPSocket.new("127.0.0.1", port)
  s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n#{extra}Connection: close\r\n\r\n")
  status, headers = read_head(s)
  body = if headers["transfer-encoding"]&.include?("chunked")
           read_chunked(s).first
         else
           s.read
         end
  [status, headers, body]
ensure
  s&.close
end

def wait_stat(port, key, expected)
  Timeout.timeout(5) do
    loop do
      _, _, body = http_get(port, "/stats")
      return JSON.parse(body) if JSON.parse(body)[key] == expected

      sleep 0.03
    end
  end
end

port = free_port
stderr_log = File.expand_path("build/streaming-stderr-#{Process.pid}.log")
trigger = File.expand_path("build/streaming-step-#{Process.pid}")
File.delete(stderr_log) if File.exist?(stderr_log)
File.delete(trigger) if File.exist?(trigger)

env = {
  "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1",
  "WRITE_TIMEOUT" => "0.4", "STEP_TRIGGER" => trigger
}
pid = Process.spawn(env, *ARGV, out: File::NULL, err: stderr_log)

begin
  wait_for(port)

  Timeout.timeout(30) do
    # 1. HTTP/1.1 chunked + session saved before first byte + after filter + keep-alive reuse
    sock = TCPSocket.new("127.0.0.1", port)
    sock.write("GET /export.csv HTTP/1.1\r\nHost: localhost\r\n\r\n")
    status, headers = read_head(sock)
    body, complete = read_chunked(sock)
    cookie = headers["set-cookie"]&.first&.split(";")&.first
    expected_body = ("id,name\n1,雪\n2," + ("a" * 5000) + "\n").b
    raise "chunked mismatch: #{status} #{headers}" unless status == "HTTP/1.1 200 OK" &&
                                                          headers["content-type"] == ["text/csv"] &&
                                                          headers["transfer-encoding"] == ["chunked"] &&
                                                          headers["content-length"].nil? &&
                                                          headers["x-accel-buffering"] == ["no"] &&
                                                          headers["x-after"] == ["ran"] &&
                                                          complete && body == expected_body && cookie&.start_with?("road.session=")

    puts "http11 chunked ok: bytes=#{body.bytesize} after=#{headers["x-after"].first} cookie_saved=true"

    # Reuse the exact same keep-alive socket and verify saved session cookie
    sock.write("GET /session-check HTTP/1.1\r\nHost: localhost\r\nCookie: #{cookie}\r\n\r\n")
    status2, headers2 = read_head(sock)
    body2 = sock.read(headers2["content-length"].first.to_i)
    raise "keep-alive session mismatch: #{status2} #{body2}" unless status2 == "HTTP/1.1 200 OK" &&
                                                                    JSON.parse(body2)["exported"] == "yes"

    puts "keep-alive after stream ok: exported=#{JSON.parse(body2)["exported"]}"

    # The block reads its own request after the headers went out, on both runtimes
    _, _, pbody = http_get(port, "/params?n=5", extra: "X-A: 1\r\n")
    raise "params in stream: #{pbody.inspect}" unless pbody == "n=5 a=1\n"

    puts "params in stream ok: #{pbody.chomp}"

    # 2. HEAD on streaming route: headers only, no TE/CL, block does not run, keep-alive stays intact
    before_runs = JSON.parse(http_get(port, "/stats")[2])["export_runs"]
    sock.write("HEAD /export.csv HTTP/1.1\r\nHost: localhost\r\n\r\n")
    h_status, h_headers = read_head(sock)
    raise "HEAD mismatch: #{h_status} #{h_headers}" unless h_status == "HTTP/1.1 200 OK" &&
                                                           h_headers["content-type"] == ["text/csv"] &&
                                                           h_headers["transfer-encoding"].nil? &&
                                                           h_headers["content-length"].nil? &&
                                                           h_headers["x-after"] == ["ran"]

    sock.write("GET /up HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    up_status, up_headers = read_head(sock)
    up_body = sock.read(up_headers["content-length"].first.to_i)
    sock.close
    after_runs = JSON.parse(http_get(port, "/stats")[2])["export_runs"]
    raise "HEAD ran block" unless after_runs == before_runs && up_status == "HTTP/1.1 200 OK" && up_body == '{"ok":true}'

    puts "HEAD ok: block_ran=false keep_alive=true"

    # 3. HTTP/1.0 streaming: no transfer-encoding, connection: close, raw body until EOF
    s10 = TCPSocket.new("127.0.0.1", port)
    s10.write("GET /export.csv HTTP/1.0\r\nHost: localhost\r\n\r\n")
    st10, hd10 = read_head(s10)
    b10 = s10.read
    s10.close
    raise "HTTP/1.0 mismatch: #{st10} #{hd10}" unless st10 == "HTTP/1.1 200 OK" &&
                                                      hd10["transfer-encoding"].nil? &&
                                                      hd10["content-length"].nil? &&
                                                      hd10["connection"] == ["close"] &&
                                                      b10 == expected_body

    puts "http10 raw stream ok: bytes=#{b10.bytesize} connection=close"

    # 4. Incremental delivery: first chunk arrives before trigger lets second chunk be produced
    sinc = TCPSocket.new("127.0.0.1", port)
    sinc.write("GET /incremental HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    read_head(sinc)
    len1 = sinc.gets("\r\n").strip.to_i(16)
    first_chunk = sinc.read(len1)
    sinc.read(2)
    raise "incremental first chunk wrong: #{first_chunk.inspect}" unless first_chunk == "first\n"

    File.write(trigger, "go")
    len2 = sinc.gets("\r\n").strip.to_i(16)
    second_chunk = sinc.read(len2)
    sinc.read(2)
    eof_line = sinc.gets("\r\n")
    sinc.close
    raise "incremental end wrong" unless second_chunk == "second\n" && eof_line == "0\r\n"

    puts "incremental delivery ok: first=#{first_chunk.chomp} second=#{second_chunk.chomp}"

    # 5. ETag + streaming: 200 miss runs block, 304 hit skips block
    st_miss, hd_miss, b_miss = http_get(port, "/etag.csv")
    st_hit, hd_hit, b_hit = http_get(port, "/etag.csv", extra: "If-None-Match: \"csv-v1\"\r\n")
    etag_runs = JSON.parse(http_get(port, "/stats")[2])["etag_runs"]
    raise "etag mismatch: #{st_miss} #{st_hit} #{etag_runs}" unless st_miss == "HTTP/1.1 200 OK" &&
                                                                    hd_miss["etag"] == ['"csv-v1"'] && b_miss == "a,b\n1,2\n" &&
                                                                    st_hit == "HTTP/1.1 304 Not Modified" && hd_hit["etag"] == ['"csv-v1"'] &&
                                                                    hd_hit["transfer-encoding"].nil? && b_hit == "" && etag_runs == 1

    puts "etag ok: miss=200 hit=304 runs=#{etag_runs}"

    # 6. Error before streaming vs error halfway through stream
    st_err, = http_get(port, "/boom-before")
    raise "boom-before not 500" unless st_err == "HTTP/1.1 500 Internal Server Error"

    smid = TCPSocket.new("127.0.0.1", port)
    smid.write("GET /boom-mid HTTP/1.1\r\nHost: localhost\r\n\r\n")
    st_mid, = read_head(smid)
    mid_body, mid_complete = read_chunked(smid)
    smid.close
    err_stats = wait_stat(port, "error_ensures", 1)
    logged = File.read(stderr_log).include?("stream: boom halfway (RuntimeError)")
    raise "mid-stream error mismatch" unless st_mid == "HTTP/1.1 200 OK" &&
                                             mid_body == "part1\n" && !mid_complete && err_stats["error_ensures"] == 1 && logged

    puts "mid-stream error ok: complete=#{mid_complete} ensure=#{err_stats["error_ensures"]} logged=#{logged}"

    # 7. Vanished client stops producer and runs ensure (bypassing rescue => e)
    sv = TCPSocket.new("127.0.0.1", port)
    sv.write("GET /vanish HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_head(sv)
    sv.readpartial(16)
    sv.close
    v_stats = wait_stat(port, "vanished_ensures", 1)
    puts "vanished client ok: ensure=#{v_stats["vanished_ensures"]}"

    # 8. Slow client (stops reading) hits WRITE_TIMEOUT, stops producer and runs ensure
    ss = TCPSocket.new("127.0.0.1", port)
    begin
      ss.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 4096)
    rescue StandardError
      nil
    end
    ss.write("GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_head(ss)
    # Stop reading until server aborts write after WRITE_TIMEOUT=0.4s
    s_stats = wait_stat(port, "slow_ensures", 1)
    ss.close
    puts "slow client ok: ensure=#{s_stats["slow_ensures"]}"

    # 9. Binary bodies arrive byte for byte, also to a client that reads slowly, so that the
    # server's writes are partial. Clients that leave halfway leak no descriptor, and the next
    # client, which gets the descriptor of the one before, gets only its own bytes.
    all_bytes = (0..255).to_a.pack("C*")
    binary = [1, 2, 4094, 4095, 4096, 4097, 65_536, 4_000_000].map { |size| "\0#{(all_bytes * ((size / 256) + 1)).byteslice(0, size)}\0".b }.join.b
    request = "GET /binary HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    same = -> { http_get(port, "/binary")[2] == binary }
    raise "binary mismatch" unless same.call

    # The slow client never stops reading, but Linux may not call the server's socket writable
    # for longer than WRITE_TIMEOUT (it waits for about a third of the send buffer). Road must
    # not close it, in a stream or in a response the event loop sends. The client keeps to a
    # rate, not to a nap per read: where a timer is coarse, a nap of 1 ms takes 15.
    read_slowly = lambda do |path|
      slow = Socket.new(:INET, :STREAM)
      slow.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 4096)
      slow.connect(Socket.sockaddr_in(port, "127.0.0.1"))
      slow.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      raw = +"".b
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      loop do
        raw << slow.readpartial(8192)
        early = started + (raw.bytesize / SLOW_RATE) - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        sleep early if early > 0
      rescue EOFError
        break
      end
      raw.split("\r\n\r\n", 2).last
    ensure
      slow&.close
    end
    slow_body, slow_complete = read_chunked(StringIO.new(read_slowly.call("/binary")))
    raise "slow binary mismatch" unless slow_complete && slow_body == binary
    raise "slow whole binary mismatch" unless read_slowly.call("/binary-whole") == binary

    descriptors = -> { JSON.parse(http_get(port, "/descriptors")[2])["open"] }
    before = descriptors.call
    30.times do
      gone = TCPSocket.new("127.0.0.1", port)
      gone.write(request)
      gone.readpartial(200)
      gone.close
      raise "binary after a disconnect" unless same.call
    end
    after = descriptors.call
    raise "descriptors: #{before} then #{after}" unless after == before

    puts "binary ok: bytes=#{binary.bytesize} slow_reader=true slow_whole=true after_disconnects=30 descriptors_stable=true"
  end
ensure
  begin
    Process.kill("TERM", pid)
  rescue StandardError
    nil
  end
  begin
    Process.wait(pid)
  rescue StandardError
    nil
  end
  File.delete(stderr_log) if File.exist?(stderr_log)
  File.delete(trigger) if File.exist?(trigger)
end

# 10. Shutdown: short in-flight stream finishes cleanly before SHUTDOWN_TIMEOUT
port2 = free_port
pid2 = Process.spawn({ "PORT" => port2.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1", "SHUTDOWN_TIMEOUT" => "1.5" },
  *ARGV, out: File::NULL, err: File::NULL)
begin
  wait_for(port2)
  Timeout.timeout(10) do
    s = TCPSocket.new("127.0.0.1", port2)
    s.write("GET /shutdown-short HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_head(s)
    len1 = s.gets("\r\n").strip.to_i(16)
    part1 = s.read(len1)
    s.read(2)
    Process.kill("TERM", pid2)
    rest, complete = read_chunked(s)
    s.close
    _, st = Process.wait2(pid2)
    raise "shutdown short mismatch: #{part1} #{rest} #{complete}" unless part1 == "begin\n" && rest == "end\n" && complete && st.exitstatus == 0

    puts "shutdown short stream ok: complete=#{complete} exit=#{st.exitstatus}"
  end
ensure
  begin
    Process.kill("KILL", pid2)
  rescue StandardError
    nil
  end
  begin
    Process.wait(pid2)
  rescue StandardError
    nil
  end
end

# 11. Shutdown: long in-flight stream stops at SHUTDOWN_TIMEOUT without final chunk and runs ensure
port3 = free_port
stop_marker = File.expand_path("build/streaming-stop-#{Process.pid}")
File.delete(stop_marker) if File.exist?(stop_marker)
pid3 = Process.spawn({ "PORT" => port3.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1",
                       "SHUTDOWN_TIMEOUT" => "0.4", "STOP_MARKER" => stop_marker },
  *ARGV, out: File::NULL, err: File::NULL)
begin
  wait_for(port3)
  Timeout.timeout(10) do
    s = TCPSocket.new("127.0.0.1", port3)
    s.write("GET /shutdown-long HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_head(s)
    len1 = s.gets("\r\n").strip.to_i(16)
    s.read(len1)
    s.read(2)
    Process.kill("TERM", pid3)
    _, complete = read_chunked(s)
    s.close
    _, st = Process.wait2(pid3)
    ensured = File.exist?(stop_marker) && File.read(stop_marker) == "ensured"
    raise "shutdown long mismatch: complete=#{complete} ensured=#{ensured}" unless !complete && ensured && st.exitstatus == 0

    puts "shutdown long stream ok: complete=#{complete} ensure=#{ensured} exit=#{st.exitstatus}"
  end
ensure
  begin
    Process.kill("KILL", pid3)
  rescue StandardError
    nil
  end
  begin
    Process.wait(pid3)
  rescue StandardError
    nil
  end
  File.delete(stop_marker) if File.exist?(stop_marker)
end

# 12. Shutdown in the middle of one large write to a slow client keeps to SHUTDOWN_TIMEOUT
port4 = free_port
pid4 = Process.spawn({ "PORT" => port4.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1", "SHUTDOWN_TIMEOUT" => "0.4" },
  *ARGV, out: File::NULL, err: File::NULL)
begin
  wait_for(port4)
  s = Socket.new(:INET, :STREAM)
  s.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 4096)
  s.connect(Socket.sockaddr_in(port4, "127.0.0.1"))
  s.write("GET /binary HTTP/1.1\r\nHost: localhost\r\n\r\n")
  reader = Thread.new do
    loop do
      s.readpartial(16_384)
      sleep 0.05
    end
  rescue SystemCallError, IOError
    nil
  end
  sleep 0.3
  Process.kill("TERM", pid4)
  # Without the deadline the write takes ten seconds or more.
  _, st = Timeout.timeout(3) { Process.wait2(pid4) }
  reader.kill
  s.close
  puts "shutdown large write ok: exit=#{st.exitstatus}"
ensure
  begin
    Process.kill("KILL", pid4)
  rescue StandardError
    nil
  end
  begin
    Process.wait(pid4)
  rescue StandardError
    nil
  end
end

# Drives probes/events.rb on CRuby or as a native binary.
require "json"
require "socket"
require "timeout"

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

def read_one_chunk(sock)
  line = sock.gets("\r\n")
  return [:eof, nil] if line.nil?

  size = line.strip.to_i(16)
  if size == 0
    crlf = sock.read(2)
    return [crlf == "\r\n" ? :end : :eof, ""]
  end
  chunk = sock.read(size)
  return [:eof, nil] if chunk.nil? || chunk.bytesize < size

  crlf = sock.read(2)
  return [:eof, nil] if crlf != "\r\n"

  [:data, chunk]
end

def http_req(port, line, extra: "")
  s = TCPSocket.new("127.0.0.1", port)
  s.write("#{line} HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n#{extra}Connection: close\r\n\r\n")
  status, headers = read_head(s)
  body = s.read
  [status, headers, body]
ensure
  s&.close
end

# Part 1: Multi-worker (WORKERS=2 + jobs process) broadcasts, EventSource framing,
# Last-Event-ID reconnect, non-blocking workers, keep-alive past IDLE_TIMEOUT, ticks, shutdown.
port = free_port
trigger = File.expand_path("build/events-trigger-#{Process.pid}")
close_log = File.expand_path("build/events-close-#{Process.pid}.log")
File.delete(trigger) if File.exist?(trigger)
File.delete(close_log) if File.exist?(close_log)

pid = Process.spawn(
  { "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "2",
    "IDLE_TIMEOUT" => "0.4", "TRIGGER" => trigger, "CLOSE_LOG" => close_log },
  *ARGV, out: File::NULL, err: File::NULL
)
sockets = []

begin
  wait_for(port)

  Timeout.timeout(20) do
    # Open 6 SSE connections across 2 workers
    first_cookie = nil
    6.times do |i|
      s = TCPSocket.new("127.0.0.1", port)
      s.write("GET /orders HTTP/1.1\r\nHost: localhost\r\n\r\n")
      status, headers = read_head(s)
      if i == 0
        first_cookie = headers["set-cookie"]&.first&.split(";")&.first
        raise "sse headers wrong: #{status} #{headers}" unless status == "HTTP/1.1 200 OK" &&
                                                               headers["content-type"] == ["text/event-stream"] &&
                                                               headers["cache-control"] == ["no-cache"] &&
                                                               headers["x-accel-buffering"] == ["no"] &&
                                                               headers["transfer-encoding"] == ["chunked"] &&
                                                               headers["content-length"].nil? &&
                                                               headers["x-after"] == ["sse"] &&
                                                               first_cookie&.start_with?("road.session=")
      end
      _, c1 = read_one_chunk(s)
      _, c2 = read_one_chunk(s)
      _, c3 = read_one_chunk(s)
      raise "initial frames wrong: #{[c1, c2, c3].inspect}" unless c1 == "retry: 2500\n\n" &&
                                                                   c2 == ": hello\n\n" &&
                                                                   c3 == "id: 1\nevent: ready\ndata: line1\ndata: line2\n\n"

      sockets << s
    end
    puts "#{sockets.size} sse streams open"

    # Session cookie saved before first byte works on subsequent request
    _, _, sess_body = http_req(port, "GET /session-check", extra: "Cookie: #{first_cookie}\r\n")
    raise "session not saved: #{sess_body}" unless JSON.parse(sess_body)["seen"] == "1"

    puts "session saved before first byte: seen=1"

    # Workers are NOT held by open SSE connections
    up_st, _, up_body = http_req(port, "GET /up")
    raise "worker blocked" unless up_st == "HTTP/1.1 200 OK" && up_body == '{"ok":true}'

    puts "worker responsive with open sse streams: ok"

    # Broadcast from HTTP request reaches every SSE stream across both workers
    http_req(port, "POST /broadcast?event=order&id=42&data=created")
    want = "id: 42\nevent: order\ndata: created\n\n"
    heard = sockets.count { |s| read_one_chunk(s) == [:data, want] }
    puts "worker broadcast: #{heard == sockets.size ? "every" : "only #{heard}"} stream heard it"

    # Broadcast from jobs process reaches every SSE stream across both workers
    File.write(trigger, "")
    want_job = "id: 43\nevent: job\ndata: from-job\n\n"
    heard_job = sockets.count { |s| read_one_chunk(s) == [:data, want_job] }
    puts "jobs broadcast: #{heard_job == sockets.size ? "every" : "only #{heard_job}"} stream heard it"

    # Reconnect with Last-Event-ID
    srec = TCPSocket.new("127.0.0.1", port)
    srec.write("GET /orders HTTP/1.1\r\nHost: localhost\r\nLast-Event-ID: 42\r\n\r\n")
    read_head(srec)
    read_one_chunk(srec) # retry
    read_one_chunk(srec) # comment
    _, replay = read_one_chunk(srec)
    srec.close
    raise "replay wrong: #{replay.inspect}" unless replay == "id: 43\nevent: replay\ndata: replayed\n\n"

    puts "last-event-id replay ok"

    # HTTP/1.0 SSE: raw bytes, connection: close, no transfer-encoding
    s10 = TCPSocket.new("127.0.0.1", port)
    s10.write("GET /once HTTP/1.0\r\nHost: localhost\r\n\r\n")
    st10, hd10 = read_head(s10)
    b10 = s10.read
    s10.close
    raise "http10 sse wrong: #{st10} #{hd10} #{b10.inspect}" unless st10 == "HTTP/1.1 200 OK" &&
                                                                    hd10["transfer-encoding"].nil? && hd10["connection"] == ["close"] &&
                                                                    b10 == "id: 9\nevent: done\ndata: one-shot\n\n"

    puts "http10 sse ok"

    # Keep-alive comment arrives and connection survives past IDLE_TIMEOUT=0.4s
    ska = TCPSocket.new("127.0.0.1", port)
    ska.write("GET /keepalive HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_head(ska)
    _, ka_first = read_one_chunk(ska)
    raise "ka initial wrong" unless ka_first == "data: connected\n\n"

    sleep 0.55 # past IDLE_TIMEOUT=0.4s
    comments = 0
    while IO.select([ska], nil, nil, 0.05)
      kind, chunk = read_one_chunk(ska)
      raise "ka closed prematurely" unless kind == :data

      comments += 1 if chunk == ": keep-alive\n\n"
    end
    ska.close
    raise "no keep-alive comments" unless comments >= 2

    puts "keep-alive survived idle timeout: comments>=2"

    # Periodic ticks + clean close (0\r\n\r\n)
    st = TCPSocket.new("127.0.0.1", port)
    st.write("GET /ticks HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_head(st)
    3.times do |k|
      kind, chunk = read_one_chunk(st)
      raise "tick #{k + 1} wrong: #{chunk.inspect}" unless kind == :data && chunk == "id: #{k + 1}\nevent: tick\ndata: tick #{k + 1}\n\n"
    end
    end_kind, = read_one_chunk(st)
    st.close
    raise "ticks did not end cleanly: #{end_kind}" unless end_kind == :end

    puts "ticks and clean close ok"

    # Validation checks
    _, _, val_body = http_req(port, "GET /validate")
    puts "validation: #{val_body}"

    # SIGTERM closes open SSE streams cleanly (0\r\n\r\n) and runs on_close
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Process.kill("TERM", pid)
    clean_ends = sockets.count { |s| read_one_chunk(s).first == :end }
    sockets.each(&:close)
    sockets.clear
    _, status = Process.wait2(pid)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    closed_lines = File.exist?(close_log) ? File.read(close_log).lines.size : 0
    unless clean_ends == 6 && closed_lines >= 6 && status.exitstatus == 0 && elapsed < 2.0
      raise "shutdown sse mismatch: clean=#{clean_ends} closed=#{closed_lines} elapsed=#{elapsed} status=#{status.exitstatus}"
    end

    puts "shutdown sse ok: clean_ends=#{clean_ends} on_close_ran=true exit=#{status.exitstatus}"
  end
ensure
  sockets.each do |s|
    s.close
  rescue StandardError
    nil
  end
  begin
    Process.kill("KILL", pid)
  rescue StandardError
    nil
  end
  begin
    Process.wait(pid)
  rescue StandardError
    nil
  end
  File.delete(trigger) if File.exist?(trigger)
  File.delete(close_log) if File.exist?(close_log)
end

# Part 2: Single worker tests for HEAD, ETag 304, mid-open error, and vanished client cleanup
port2 = free_port
stderr_log = File.expand_path("build/events-stderr-#{Process.pid}.log")
File.delete(stderr_log) if File.exist?(stderr_log)
pid2 = Process.spawn({ "PORT" => port2.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1" },
  *ARGV, out: File::NULL, err: stderr_log)
begin
  wait_for(port2)

  Timeout.timeout(10) do
    # HEAD on SSE route: headers only, no TE/CL, block does not open
    st_h, hd_h, b_h = http_req(port2, "HEAD /etag")
    raise "HEAD sse wrong: #{st_h} #{hd_h}" unless st_h == "HTTP/1.1 200 OK" &&
                                                   hd_h["content-type"] == ["text/event-stream"] &&
                                                   hd_h["transfer-encoding"].nil? && hd_h["content-length"].nil? && b_h == ""

    # ETag 304 skips SSE open
    st_304, hd_304, b_304 = http_req(port2, "GET /etag", extra: "If-None-Match: \"ev-1\"\r\n")
    raise "304 sse wrong" unless st_304 == "HTTP/1.1 304 Not Modified" && hd_304["transfer-encoding"].nil? && b_304 == ""

    stats_before = JSON.parse(http_req(port2, "GET /stats")[2])
    raise "HEAD or 304 ran events block" unless stats_before["etag_opens"] == 0

    # ETag miss opens SSE and sends fresh event
    se = TCPSocket.new("127.0.0.1", port2)
    se.write("GET /etag HTTP/1.1\r\nHost: localhost\r\n\r\n")
    st_200, hd_200 = read_head(se)
    k1, c1 = read_one_chunk(se)
    k2, = read_one_chunk(se)
    se.close
    stats_after = JSON.parse(http_req(port2, "GET /stats")[2])
    raise "etag miss wrong" unless st_200 == "HTTP/1.1 200 OK" && hd_200["etag"] == ['"ev-1"'] &&
                                   k1 == :data && c1 == "data: fresh\n\n" && k2 == :end && stats_after["etag_opens"] == 1

    puts "head and etag ok: head=200 hit=304 miss=200 opens=#{stats_after["etag_opens"]}"

    # Error inside events block: sends partial event, closes WITHOUT 0\r\n\r\n, logs error, runs on_close
    sb = TCPSocket.new("127.0.0.1", port2)
    sb.write("GET /boom HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_head(sb)
    bk1, bc1 = read_one_chunk(sb)
    bk2, = read_one_chunk(sb)
    sb.close
    err_stats = JSON.parse(http_req(port2, "GET /stats")[2])
    logged = File.read(stderr_log).include?("events: RuntimeError: sse boom")
    raise "boom sse wrong: #{bk1} #{bc1} #{bk2} #{err_stats} #{logged}" unless bk1 == :data &&
                                                                               bc1 == "data: before-boom\n\n" && bk2 == :eof && err_stats["error_closes"] == 1 && logged

    puts "events error ok: clean_end=false on_close=#{err_stats["error_closes"]} logged=#{logged}"

    # Client disconnect unsubscribes from Road.broadcast and runs on_close
    str = TCPSocket.new("127.0.0.1", port2)
    str.write("GET /tracked HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_head(str)
    read_one_chunk(str) # ready
    r1 = JSON.parse(http_req(port2, "POST /ping-tracked")[2])["reached"]
    read_one_chunk(str) # ping
    str.close
    Timeout.timeout(5) do
      loop do
        s = JSON.parse(http_req(port2, "GET /stats")[2])
        break if s["tracked_closes"] == 1

        sleep 0.02
      end
    end
    r2 = JSON.parse(http_req(port2, "POST /ping-tracked")[2])["reached"]
    raise "disconnect cleanup failed: r1=#{r1} r2=#{r2}" unless r1 == 1 && r2 == 0

    puts "client disconnect cleanup ok: before=#{r1} after=#{r2}"
  end
ensure
  begin
    Process.kill("TERM", pid2)
  rescue StandardError
    nil
  end
  begin
    Process.wait(pid2)
  rescue StandardError
    nil
  end
  File.delete(stderr_log) if File.exist?(stderr_log)
end

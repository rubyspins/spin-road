# Parity check for Road::Server with road/threads (THREADS=4, QUEUE_LIMIT=2, WORKERS=1).
# Runs against CRuby and the native binary; outputs must match byte for byte.
require "fileutils"
require "socket"
require "timeout"

PORT = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
TMP_DIR = File.expand_path("../build/concurrency-tmp", __dir__)
SAVE_DIR = File.expand_path("../build/concurrency-saved", __dir__)
MARK_DIR = File.expand_path("../build/concurrency-marks", __dir__)
SPAWNED = []
at_exit do
  SPAWNED.each do |pid|
    Process.kill("KILL", -pid)
  rescue StandardError
    nil
  end
end

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def check(label, value) = puts("#{label}: #{value}")

def wait_until(timeout)
  deadline = now + timeout
  until yield
    return false if now > deadline

    sleep 0.01
  end
  true
end

def start(command, env = {})
  base = {
    "BIND" => "127.0.0.1",
    "PORT" => PORT.to_s,
    "WORKERS" => "1",
    "THREADS" => "4",
    "QUEUE_LIMIT" => "2",
    "IDLE_TIMEOUT" => "2",
    "SPOOL_AT" => "4096",
    "MAX_BODY" => (8 * 1024 * 1024).to_s,
    "SHUTDOWN_TIMEOUT" => "2",
    "TMPDIR" => TMP_DIR,
    "SAVE_DIR" => SAVE_DIR,
    "MARK_DIR" => MARK_DIR
  }.merge(env)
  pid = Process.spawn(base, *command, out: File::NULL, err: File::NULL, pgroup: true)
  SPAWNED << pid
  ok = wait_until(10) do
    abort "server exited at start" if Process.wait(pid, Process::WNOHANG)
    TCPSocket.new("127.0.0.1", PORT).close
    true
  rescue Errno::ECONNREFUSED, Errno::ECONNRESET
    false
  end
  abort "server did not start" unless ok
  pid
end

def stop(pid, label)
  Process.kill("TERM", pid)
  status = nil
  wait_until(5) { status = Process.wait2(pid, Process::WNOHANG)&.last }
  if status.nil?
    Process.kill("KILL", pid)
    Process.wait(pid)
  end
  check label, status ? "exit=#{status.exitstatus.inspect} signaled=#{status.signaled?}" : "timeout"
end

def exchange(raw, timeout: 5)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write(raw)
  out = +"".b
  deadline = now + timeout
  while (left = deadline - now) > 0 && IO.select([sock], nil, nil, left)
    chunk = begin
      sock.readpartial(65_536)
    rescue StandardError
      break
    end
    out << chunk
  end
  out
ensure
  sock&.close
end

# Sends data, closes the sending side and only then reads slowly: the bytes of each 200 body.
def half_closed(data)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write(data)
  sock.close_write
  sleep 0.3
  out = Timeout.timeout(10) { sock.read }
  "answers=#{out.scan("HTTP/1.1 200").size} bytes=#{out.gsub(%r{HTTP/1\.1 200.*?\r\n\r\n}m, "").bytesize}"
rescue Timeout::Error
  "no end"
ensure
  sock&.close
end

def get(path) = exchange("GET #{path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
def status_line(out) = out[%r{\AHTTP/1\.1 \d{3}[^\r]*}] || "none"
def body_of(out) = out.split("\r\n\r\n", 2)[1].to_s

def ws_text(sock)
  opcode, length = sock.read(2).unpack("CC")
  length = sock.read(2).unpack1("n") if length == 126
  payload = sock.read(length)
  opcode == 129 ? payload : ws_text(sock)
end

# Text frames and the close code a server sends until it hangs up.
def ws_until_close(sock)
  texts = []
  code = nil
  while (head = sock.read(2)) && head.bytesize == 2
    opcode, length = head.unpack("CC")
    length = sock.read(2).unpack1("n") if length == 126
    payload = sock.read(length).to_s
    texts << payload if opcode == 129
    code = payload.unpack1("n") if opcode == 136
  end
  [texts, code]
end

def read_chunk(sock)
  line = sock.gets("\r\n")
  return [:eof, nil] if line.nil?

  size = line.strip.to_i(16)
  if size == 0
    crlf = sock.read(2)
    return [crlf == "\r\n" ? :end : :eof, ""]
  end
  data = sock.read(size)
  crlf = sock.read(2)
  return [:eof, nil] if data.nil? || data.bytesize < size || crlf != "\r\n"

  [:data, data]
end

[TMP_DIR, SAVE_DIR, MARK_DIR].each { |dir| FileUtils.rm_rf(dir) && FileUtils.mkdir_p(dir) }
File.binwrite(File.join(SAVE_DIR, "big.bin"), Random.new(42).bytes(3 * 1024 * 1024))

File.write(File.join(SAVE_DIR, "test.css"), "x{}" * 100)
pid = start(ARGV)
warm = get("/assets/test.css")
check "cache miss", body_of(warm) == "x{}" * 100
def hit(extra = "") = exchange("GET /fast/hit HTTP/1.1\r\nHost: x\r\nCookie: x_access=no; access=yes\r\n#{extra}Connection: close\r\n\r\n")
one = hit
check "cached policy", one.include?("x-policy: kept") && one[/x-request-id: (.+)/, 1] != hit[/x-request-id: (.+)/, 1]
check "pool fallbacks", [get("/fast/hit"), get("/fast/error"), hit("Range: bytes=1-2\r\n"), hit("If-None-Match: *\r\n")].map { |r|
  body_of(r)
}.join(", ")

# 1. One slow request (800 ms) does not block fast requests.
slow1 = Thread.new { get("/slow/800?mark=s1") }
wait_until(3) { File.exist?(File.join(MARK_DIR, "s1")) }
t0 = now
fast1 = 10.times.count { body_of(get("/fast/one")) == "fast one" }
elapsed1 = now - t0
check "1 slow request: fast route unaffected", "ok=#{fast1}/10 fast=#{elapsed1 < 0.4} slow=#{body_of(slow1.value)}"

# 2. N-1 (3 of 4) slow requests do not block fast requests.
slow3 = (1..3).map { |i| Thread.new { get("/slow/800?mark=s3_#{i}") } }
wait_until(3) { (1..3).all? { |i| File.exist?(File.join(MARK_DIR, "s3_#{i}")) } }
t0 = now
fast3 = 10.times.count { body_of(get("/fast/three")) == "fast three" }
elapsed3 = now - t0
slow3_ok = slow3.count { |t| body_of(t.value) == "slow 800" }
check "N-1 slow requests: fast route unaffected", "ok=#{fast3}/10 fast=#{elapsed3 < 0.4} slow=#{slow3_ok}/3"

# 3. Bounded queue (THREADS=4, QUEUE_LIMIT=2): 4 active + 2 queued -> 7th gets 503 immediately.
fill_active = (1..4).map { |i| Thread.new { get("/slow/700?mark=q_#{i}") } }
wait_until(3) { (1..4).all? { |i| File.exist?(File.join(MARK_DIR, "q_#{i}")) } }
fill_queued = (1..2).map do
  s = TCPSocket.new("127.0.0.1", PORT)
  s.write("GET /slow/300 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  s
end
sleep 0.1 # ensure both queued requests are accepted and enqueued
overflow = get("/fast/overflow")
check "full queue answers 503", status_line(overflow)
check "cache with full pool", body_of(hit)
css = exchange("GET /assets/test.css?v=1 HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n")
check "static with full pool",
  css.include?("content-encoding: gzip") && css.include?("vary: accept-encoding") && body_of(css).b.start_with?("\x1f\x8b".b)
check "miss with full pool", status_line(get("/fast/hit"))
fill_active.each(&:join)
fill_queued.each do |s|
  s.read
  s.close
end
check "recovers after queue drains", "#{status_line(get("/fast/after"))} | #{body_of(get("/fast/after"))}"

# 4. Pipelined response order: slow first, then two fast on one keep-alive connection.
pipelined = "GET /slow/150 HTTP/1.1\r\nHost: x\r\n\r\n" \
            "GET /fast/second HTTP/1.1\r\nHost: x\r\n\r\n" \
            "GET /fast/third HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
pipe_out = exchange(pipelined)
bodies = pipe_out.scan(/(?:slow 150|fast second|fast third)/)
check "pipelined response order", bodies.join(", ")

# 4b. Unread pipelined flood over MAX_PIPELINE_BUF closes the socket without hurting others.
flood = TCPSocket.new("127.0.0.1", PORT)
flood.write("GET /slow/400?mark=pipe_cap HTTP/1.1\r\nHost: x\r\n\r\n")
wait_until(3) { File.exist?(File.join(MARK_DIR, "pipe_cap")) }
junk = "GET /fast/x HTTP/1.1\r\nHost: x\r\n\r\n" * 40_000 # ~1.3 MiB, over 1 MiB cap
begin
  flood.write(junk)
rescue SystemCallError, IOError
end
flood_out = +"".b
while IO.select([flood], nil, nil, 1.5)
  chunk = begin
    flood.readpartial(4096)
  rescue StandardError
    break
  end
  flood_out << chunk
end
flood.close
check "pipelined flood closed", "closed=#{flood_out.empty?} healthy=#{body_of(get("/fast/after_flood")) == "fast after_flood"}"

# 5. Slow reader downloading 3 MB does not delay others.
slow_r = TCPSocket.new("127.0.0.1", PORT)
slow_r.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 16_384)
slow_r.write("GET /files/big.bin HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
slow_r.readpartial(4096)
t0 = now
sr_fast = 20.times.count { body_of(get("/fast/sr")) == "fast sr" }
sr_elapsed = now - t0
slow_r.close
check "slow reader with pool", "ok=#{sr_fast}/20 fast=#{sr_elapsed < 0.5}"

# 6. Overlapping HTTP sessions, headers, and cookies never cross.
names = %w[ada grace linus alan]
iso_threads = names.map do |name|
  Thread.new do
    raw = get("/session/#{name}?ms=150&q=q#{name}")
    head, body = raw.split("\r\n\r\n", 2)
    x_user = head[/^x-user:\s*(\S+)/i, 1]
    seen_cookie = head[/^set-cookie:\s*seen=([^;\r\n]+)/i, 1]
    has_session = head.match?(/^set-cookie:\s*conc\.session=/i)
    [name, body, x_user, seen_cookie, has_session]
  end
end
iso_ok = iso_threads.map(&:value).all? do |name, body, x_user, seen_cookie, has_session|
  body == "user=#{name} q=q#{name} session=#{name}" && x_user == name && seen_cookie == name && has_session
end
check "http session and cookie isolation", iso_ok

# 7. WebSocket receives Road.broadcast triggered from a pool thread.
ws = TCPSocket.new("127.0.0.1", PORT)
ws.write("GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
         "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
Timeout.timeout(5) do
  nil while (line = ws.gets) && line != "\r\n"
  ready_msg = ws_text(ws)
  pub = exchange("POST /say?msg=from-pool HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  heard = ws_text(ws)
  check "websocket broadcast from pool", "ready=#{ready_msg} pub=#{body_of(pub)} heard=#{heard}"
end
ws.close

# 7a. Sockets that a pool thread closes still get the frames it sent first.
said_bye = 0
closed_1000 = 0
3.times do |round|
  # One at a time: upgrades wait in the bounded queue like any request.
  socks = Array.new(20) do
    sock = TCPSocket.new("127.0.0.1", PORT)
    sock.write("GET /ws_kick HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
               "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
    Timeout.timeout(5) do
      nil while (line = sock.gets) && line != "\r\n"
      ws_text(sock)
    end
    sock
  end
  exchange("POST /kick?msg=r#{round} HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  socks.each do |sock|
    texts, code = Timeout.timeout(5) { ws_until_close(sock) }
    said_bye += 1 if texts == ["bye r#{round}"]
    closed_1000 += 1 if code == 1000
    sock.close
  end
end
check "websocket closed from pool", "bye=#{said_bye}/60 close=#{closed_1000}/60"

# 7b. SSE receives Road.broadcast (with event/id) from a pool thread and cleans up on close.
sse = TCPSocket.new("127.0.0.1", PORT)
sse.write("GET /sse HTTP/1.1\r\nHost: x\r\n\r\n")
Timeout.timeout(5) do
  nil while (line = sse.gets) && line != "\r\n"
  _, init_ev = read_chunk(sse)
  pub = exchange("POST /say_sse?msg=from-pool HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  _, pushed = read_chunk(sse)
  sse.close
  wait_until(3) do
    body_of(exchange("POST /say_sse?msg=after HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")) == "broadcast=0"
  end
  after_pub = body_of(exchange("POST /say_sse?msg=after HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
  check "sse broadcast from pool",
    "init=#{init_ev == "id: 0\ndata: ready\n\n"} pub=#{body_of(pub)} heard=#{pushed == "id: 7\nevent: note\ndata: from-pool\n\n"} after=#{after_pub}"
end

# 7c. Slow stream runs on a pool thread without blocking fast requests; keep-alive works after.
st_sock = TCPSocket.new("127.0.0.1", PORT)
st_sock.write("GET /stream_slow HTTP/1.1\r\nHost: x\r\n\r\n")
Timeout.timeout(5) do
  nil while (line = st_sock.gets) && line != "\r\n"
  _, p1 = read_chunk(st_sock)
  t0 = now
  fast_s = 10.times.count { body_of(get("/fast/stream")) == "fast stream" }
  elapsed_s = now - t0
  _, p2 = read_chunk(st_sock)
  _, p3 = read_chunk(st_sock)
  end_k, = read_chunk(st_sock)
  st_sock.write("GET /fast/after_stream HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  ka_out = st_sock.read
  st_sock.close
  check "slow stream with pool: fast route unaffected",
    "ok=#{fast_s}/10 fast=#{elapsed_s < 0.4} parts=#{[p1, p2, p3].join.tr("\n",
      ",")} end=#{end_k == :end} ka=#{body_of(ka_out) == "fast after_stream"}"
end

# 8. Spooled upload alongside a slow request leaves zero temp files.
data = Random.new(99).bytes(50_000)
sum = 0
data.each_byte { |b| sum = (sum + b) % 4_294_967_296 }
boundary = "ConcBoundary"
mp_body = "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"up.bin\"\r\n" \
          "Content-Type: application/octet-stream\r\n\r\n".b + data + "\r\n--#{boundary}--\r\n".b
mp_req = "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=#{boundary}\r\n" \
         "Content-Length: #{mp_body.bytesize}\r\nConnection: close\r\n\r\n".b + mp_body
slow_bg = Thread.new { get("/slow/250") }
up_out = exchange(mp_req)
slow_bg.join
check "spooled upload under overlap", "#{status_line(up_out)} | #{body_of(up_out)} | expected sum=#{sum}"

# 8b. Chunked bodies and Expect: 100-continue under THREADS=4.
chunked_mp = +"".b
off = 0
while off < mp_body.bytesize
  part = mp_body.byteslice(off, 1300)
  chunked_mp << part.bytesize.to_s(16) << "\r\n" << part << "\r\n"
  off += part.bytesize
end
chunked_mp << "0\r\n\r\n"
chunk_up_req = "POST /upload HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=#{boundary}\r\n" \
               "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n".b + chunked_mp
chunk_up_out = exchange(chunk_up_req)
check "threaded chunked spooled upload", "#{status_line(chunk_up_out)} | #{body_of(chunk_up_out)} | expected sum=#{sum}"

# Interactive Expect: 100-continue with chunked body while a slow request runs.
slow_100 = Thread.new { get("/slow/250") }
s100 = TCPSocket.new("127.0.0.1", PORT)
s100.write("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n")
interim = +""
Timeout.timeout(5) { interim << s100.readpartial(1024) until interim.include?("\r\n\r\n") }
s100.write("5\r\nhello\r\n0\r\n\r\n")
s100.close_write
final_100 = Timeout.timeout(5) { s100.read }
s100.close
slow_100.join
check "threaded interactive 100-continue", "interim=#{interim.chomp.strip} final=#{status_line(final_100)} body=#{body_of(final_100)}"

# All-at-once Expect: 100-continue, early 404 rejection with connection: close, and 413 over max_body.
all_100 = exchange("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n5\r\nworld\r\n0\r\n\r\n")
parts_100 = all_100.split("\r\n\r\n", 3)
early_404 = exchange("POST /nowhere HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n")
early_404_head = early_404.split("\r\n\r\n", 2).first.to_s
over_413 = exchange("POST /echo HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n401\r\n")
check "threaded 100-continue all-at-once and refusals",
  "all=#{parts_100[0]}|#{parts_100[1].lines.first.chomp}|#{parts_100[2]} " \
  "miss=#{status_line(early_404)}(close=#{early_404_head.match?(/^connection:[ \t]*close[ \t]*$/i)}) " \
  "over=#{status_line(over_413)}"

check "temp files left", Dir.children(TMP_DIR).size

# 9. Responses larger than any buffer, and clients that closed their sending side.
check "9 MB text response", "#{status_line(big = get("/big/9"))} | #{body_of(big).bytesize} bytes"
check "client that closed its sending side", half_closed("GET /slow/200 HTTP/1.1\r\n\r\n")
check "the same with two requests", half_closed("GET /big/3 HTTP/1.1\r\n\r\nGET /slow/200 HTTP/1.1\r\n\r\n")

# 10. More failures than threads (4) leave every thread working.
failed = 6.times.count { status_line(get("/not_implemented")).include?(" 500 ") }
check "errors that are not StandardError", "500s=#{failed} after=#{body_of(get("/fast/after"))}"

# 11. Graceful SIGTERM waits for an in-flight pooled request.
in_flight = Thread.new { get("/slow/400?mark=term") }
wait_until(3) { File.exist?(File.join(MARK_DIR, "term")) }
stop(pid, "sigterm with in-flight pool request")
check "in-flight request completed before exit", "#{status_line(in_flight.value)} | #{body_of(in_flight.value)}"

# A stream cut off at SHUTDOWN_TIMEOUT runs its ensure block before the worker exits.
pid = start(ARGV, "SHUTDOWN_TIMEOUT" => "0.3")
cut = TCPSocket.new("127.0.0.1", PORT)
cut.write("GET /stream_forever HTTP/1.1\r\nHost: x\r\n\r\n")
cut.readpartial(4096)
stop(pid, "sigterm with an endless pool stream")
cut.close
check "its ensure block ran", File.exist?(File.join(MARK_DIR, "stream_ensure"))

# Parity check for pages answered from the event loop (probes/loop_cache.rb).
# Runs the same app twice, with a thread pool (THREADS=4) and without (THREADS=0), so
# cached_get must behave the same in both. Outputs must match CRuby and native, byte
# for byte.
require "socket"

# A port per server: the first one's socket can still be in TIME_WAIT when the second
# starts, which a Linux runner refuses to bind even though macOS allows it.
def free_port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
PORT = [0]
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

def start(command, threads)
  PORT[0] = free_port
  env = { "BIND" => "127.0.0.1", "PORT" => PORT[0].to_s, "WORKERS" => "1",
         "THREADS" => threads.to_s, "IDLE_TIMEOUT" => "5", "SHUTDOWN_TIMEOUT" => "2" }
  log = "build/loop_cache-#{threads}.log"
  pid = Process.spawn(env, *command, out: log, err: %i[child out], pgroup: true)
  SPAWNED << pid
  ok = wait_until(10) do
    if Process.wait(pid, Process::WNOHANG)
      puts "server exited at start (THREADS=#{threads}): #{File.read(log).lines.last(3).join(" ").strip}"
      abort
    end
    TCPSocket.new("127.0.0.1", PORT[0]).close
    true
  rescue Errno::ECONNREFUSED, Errno::ECONNRESET
    false
  end
  unless ok
    puts "server did not start (THREADS=#{threads}): #{File.read(log).lines.last(3).join(" ").strip}"
    abort
  end
  pid
end

def stop(pid)
  begin
    Process.kill("TERM", pid)
  rescue StandardError
    nil
  end
  reaped = wait_until(10) { Process.wait2(pid, Process::WNOHANG) }
  return if reaped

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
end

def exchange(raw, timeout: 5)
  sock = TCPSocket.new("127.0.0.1", PORT[0])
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

# One request, keep-alive off so the whole answer arrives and the socket closes.
def get(path, head = "")
  out = exchange("GET #{path} HTTP/1.1\r\nHost: x\r\n#{head}Connection: close\r\n\r\n")
  parse(out)
end

def head_request(path, head = "") = parse(exchange("HEAD #{path} HTTP/1.1\r\nHost: x\r\n#{head}Connection: close\r\n\r\n"))

def parse(out)
  sep = out.index("\r\n\r\n")
  return [0, {}, ""] if sep.nil?

  lines = out[0, sep].split("\r\n")
  headers = {}
  lines.drop(1).each do |line|
    name, value = line.split(": ", 2)
    headers[name.downcase] = value if value
  end
  [lines[0].split(" ")[1].to_i, headers, out.byteslice(sep + 4, out.bytesize - sep - 4)]
end

# Keep-alive requests down one connection: proves a loop reply does not break a pipeline.
def pipelined(paths, head = "")
  raw = paths.map { |p| "GET #{p} HTTP/1.1\r\nHost: x\r\n#{head}\r\n" }.join
  raw += "GET /loop-hits HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
  out = exchange(raw)
  out.scan(%r{HTTP/1\.1 (\d{3})}).flatten.join(",")
end

ALICE = "Cookie: who=alice\r\n"
BOB = "Cookie: who=bob\r\n"
GZIP = "Accept-Encoding: gzip\r\n"

[4, 0].each do |threads|
  pid = start(ARGV, threads)
  label = threads > 0 ? "pool" : "loop"
  puts "== THREADS=#{threads}"

  # The first request renders and keeps the page; the loop cannot have served it.
  status, headers, body = get("/rooms/1", ALICE + GZIP)
  check "#{label} first request", "#{status} encoding=#{headers["content-encoding"]} bytes=#{body.bytesize}"
  first_body = body
  tag = headers["etag"]
  check "#{label} loop hits after a miss", get("/loop-hits", ALICE)[2]

  # The second is answered from the loop, byte for byte the same.
  status, headers, body = get("/rooms/1", ALICE + GZIP)
  check "#{label} second request", "#{status} same=#{body == first_body} etag=#{headers["etag"] == tag}"
  check "#{label} loop hits after a hit", get("/loop-hits", ALICE)[2]

  # Conditional GET and HEAD answer as the pool would.
  status, headers, body = get("/rooms/1", ALICE + GZIP + "If-None-Match: #{tag}\r\n")
  check "#{label} if-none-match", "#{status} body=#{body.bytesize} length=#{headers["content-length"].inspect}"
  status, headers, body = head_request("/rooms/1", ALICE + GZIP)
  check "#{label} HEAD", "#{status} body=#{body.bytesize} length=#{headers["content-length"]}"
  status, = get("/rooms/1", ALICE + GZIP + "If-None-Match: \"nope\"\r\n")
  check "#{label} stale if-none-match", status

  # The identity page is a different key: the loop must not hand out gzip bytes.
  status, headers, body = get("/rooms/1", ALICE)
  check "#{label} identity", "#{status} encoding=#{headers["content-encoding"].inspect} html=#{body.start_with?("<!doctype html>")}"
  check "#{label} identity hit", get("/rooms/1", ALICE)[0]

  # vary: turbo-frame is part of the key.
  check "#{label} vary miss", get("/rooms/1", ALICE + GZIP + "Turbo-Frame: list\r\n")[0]
  check "#{label} vary hit", get("/rooms/1", ALICE + GZIP + "Turbo-Frame: list\r\n")[0]

  # Access: bob is not in room 2, and the warm page for alice must not leak to him.
  check "#{label} bob refused", get("/rooms/2", BOB + GZIP)[0]
  check "#{label} alice room 2", get("/rooms/2", ALICE + GZIP)[0]
  check "#{label} bob refused again", get("/rooms/2", BOB + GZIP)[0]
  check "#{label} no cookie", get("/rooms/1", GZIP)[0]

  # Revoked on the very next request, with the page warm in the cache.
  get("/rooms/1", ALICE + GZIP)
  get("/remove/alice/1", ALICE)
  check "#{label} removed from the room", get("/rooms/1", ALICE + GZIP)[0]

  # Signed out on the very next request, with the page warm.
  get("/rooms/1", BOB + GZIP)
  get("/rooms/1", BOB + GZIP)
  get("/sign-out/bob", BOB)
  check "#{label} signed out", get("/rooms/1", BOB + GZIP)[0]

  # Overlapping prefixes: the wider one answers its own path, and declining it lets the
  # narrower lookup below still serve a room page.
  status, _, body = get("/rooms/wide", ALICE + GZIP)
  check "#{label} wider prefix", "#{status} #{body}"
  get("/rooms/2", ALICE + GZIP)
  before = get("/loop-hits", ALICE)[2].to_i
  status = get("/rooms/2", ALICE + GZIP)[0]
  check "#{label} narrower still served", "#{status} from the loop=#{get("/loop-hits", ALICE)[2].to_i > before}"

  # A page kept without an ETag is still loop-served, but a conditional request for it
  # leaves the loop: without a validator the normal dispatch decides, as it always did.
  status, headers, = get("/sidebar", ALICE + GZIP)
  check "#{label} sidebar miss", "#{status} etag=#{headers["etag"].inspect}"
  check "#{label} sidebar hit", get("/sidebar", ALICE + GZIP)[0]
  check "#{label} sidebar conditional", get("/sidebar", ALICE + GZIP + "If-None-Match: *\r\n")[0]
  check "#{label} sidebar no cookie", get("/sidebar", GZIP)[0]

  # A page that sets a cookie is never kept, so the loop never serves it.
  2.times { get("/rooms/2/visit", ALICE + GZIP) }
  status, headers, = get("/rooms/2/visit", ALICE + GZIP)
  check "#{label} cookie page", "#{status} set-cookie=#{headers.key?("set-cookie")}"

  # A flash is shown once: the page must not be kept or loop-served.
  alert = get("/alert", "")[1]["set-cookie"].to_s.split(";").first
  2.times { get("/flash", "Cookie: #{alert}\r\n") }
  check "#{label} flash page", get("/flash", "Cookie: #{alert}\r\n")[0]

  # A loop reply must close the connection when the client asked it to, as the normal
  # path does: otherwise every such client waits out its own timeout. Timed, because the
  # bytes are right either way and only the wait gives it away.
  get("/rooms/2", ALICE + GZIP)
  began = now
  closed = get("/rooms/2", ALICE + GZIP)
  check "#{label} closes when asked", "#{closed[0]} under a second=#{now - began < 1.0}"

  # A loop reply inside a pipeline keeps the order and lets the rest through. With a
  # pool only a standalone request finishes inline, so the counts below differ by mode.
  check "#{label} pipeline", pipelined(["/rooms/2", "/rooms/2", "/rooms/2"], ALICE + GZIP)

  # A lookup that raises leaves the answer to the route, and the server says so once.
  answers = Array.new(3) { get("/broken", ALICE)[2] }.uniq
  said = File.readlines("build/loop_cache-#{threads}.log").grep(/cached_get lookup/)
  check "#{label} broken lookup", "#{answers.join(",")} | #{said.length} time(s): #{said.first.to_s.strip}"

  check "#{label} total loop hits", get("/loop-hits", ALICE)[2]
  stop(pid)
end

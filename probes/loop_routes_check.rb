# Parity check for on: :loop routes (probes/loop_routes.rb). Outputs must match on
# CRuby and native, byte for byte.
require "socket"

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

def free_port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
PORT = [0]
PROBE_FILE = File.expand_path("../build/loop-routes-file.txt", __dir__)

def wait_until(timeout)
  deadline = now + timeout
  until yield
    return false if now > deadline

    sleep 0.01
  end
  true
end

def start(command, workers = "1")
  PORT[0] = free_port
  log = "build/loop_routes-server.log"
  env = { "BIND" => "127.0.0.1", "PORT" => PORT[0].to_s, "WORKERS" => workers, "THREADS" => "4",
         "IDLE_TIMEOUT" => "5", "SHUTDOWN_TIMEOUT" => "2", "PROBE_FILE" => PROBE_FILE,
         "SPOOL_AT" => "4096" }
  pid = Process.spawn(env, *command, out: log, err: %i[child out], pgroup: true)
  SPAWNED << pid
  ok = wait_until(10) do
    if Process.wait(pid, Process::WNOHANG)
      puts "server exited at start: #{File.read(log).lines.last(3).join(" ").strip}"
      abort
    end
    TCPSocket.new("127.0.0.1", PORT[0]).close
    true
  rescue Errno::ECONNREFUSED, Errno::ECONNRESET
    false
  end
  unless ok
    puts "server did not start: #{File.read(log).lines.last(3).join(" ").strip}"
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
  return if wait_until(10) { Process.wait2(pid, Process::WNOHANG) }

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

def get(path, head = "") = parse(exchange("GET #{path} HTTP/1.1\r\nHost: x\r\n#{head}Connection: close\r\n\r\n"))

def post(path, body, head = "", type = "application/x-www-form-urlencoded")
  parse(exchange("POST #{path} HTTP/1.1\r\nHost: x\r\ncontent-type: #{type}\r\n" \
                 "content-length: #{body.bytesize}\r\n#{head}Connection: close\r\n\r\n#{body}"))
end

def verb(method, path) = parse(exchange("#{method} #{path} HTTP/1.1\r\nHost: x\r\ncontent-length: 0\r\nConnection: close\r\n\r\n"))

Dir.mkdir("build") unless File.directory?("build")
File.write(PROBE_FILE, "from a file\n")
pid = start(ARGV)

# Where each route ran. This is the whole point of the option.
status, headers, body = get("/loop")
check "loop route", "#{status} #{body} before=#{headers["x-before"]} after=#{headers["x-after"]}"
check "pool route", get("/pool")[2]
check "default route", get("/default")[2]

# Params, typed params and the query reach a loop route as they do a pool one.
check "params", get("/loop/42/ada")[2]
check "query", get("/loop/query?a=yes")[2]

# The session round-trips.
status, headers, body = get("/loop/session")
cookie = headers["set-cookie"].to_s.split(";").first
check "session first", "#{status} #{body}"
check "session second", get("/loop/session", "Cookie: #{cookie}\r\n")[2]
# The same route in the pool, to say whether any difference is the loop's doing.
status, headers, body = get("/pool/session")
pcookie = headers["set-cookie"].to_s.split(";").first
check "pool session first", "#{status} #{body}"
check "pool session second", get("/pool/session", "Cookie: #{pcookie}\r\n")[2]

# Errors and halts answer as the pool does, and the loop keeps serving after.
check "error", get("/loop/boom")[0]
status, _, body = get("/loop/halt")
check "halt", "#{status} #{body}"
check "alive after an error", get("/loop")[2]

check "error past the router", get("/loop/fatal")[0]
check "alive after it", get("/loop")[2]

# The pool finishes a reply the loop cannot, and the route still runs only once.
# Chunked, so the body arrives as size-prefixed pieces.
status, headers, body = get("/loop/stream")
check "stream", "#{status} chunked=#{headers["transfer-encoding"]} #{body.scan(/\r\n(\w)\r\n/).flatten.join}"
status, _, body = post("/loop/file", "a=1")
check "file", "#{status} #{body.strip}"
check "each ran once", get("/runs")[2]

# A body on a loop route.
check "post", post("/loop/echo", "a=hello")[2]

# A spooled body on a loop route, and no temp file left behind.
before = Dir["#{ENV["TMPDIR"] || "/tmp"}/road*"].length
check "spooled body", post("/loop/big", "a" * 20_000, "", "text/plain")[2]
check "spooled body in the pool", post("/pool/big", "a" * 20_000, "", "text/plain")[2]
check "no temp file left", Dir["#{ENV["TMPDIR"] || "/tmp"}/road*"].length == before

# update registers both, and on: applies to both.
check "patch", verb("PATCH", "/loop/both")[2]
check "put", verb("PUT", "/loop/both")[2]

# A missing path is still the router's 404, from the pool.
check "unknown path", get("/loop/nope")[0]

# A slow pool route must not hold up a loop route: start the slow one, then time a
# loop request while it runs.
slow = Thread.new { get("/slow") }
sleep 0.05
began = now
quick = get("/loop")
elapsed = now - began
check "loop route during a slow pool route", "#{quick[2]} under 200ms=#{elapsed < 0.2}"
check "slow route finished", slow.value[2]

# A slow loop route is called out once, however many times it runs.
# Earlier requests can also exceed the budget on a busy runner.
log = "build/loop_routes-server.log"
offset = File.size(log)
3.times { get("/loop/slow") }
warned = File.read(log, nil, offset).lines.grep(/on: :loop route/)
check "slow loop route warned", "#{warned.length} time(s)"
check "warning names the route", warned.first.to_s.include?("GET /loop/slow")

stop(pid)

# A stalled loop route holds up its own worker only: the others accept and answer.
pid = start(ARGV, "3")
stalled = Thread.new { get("/loop/stall")[2] }
sleep 0.1
times = Array.new(12) do
  began = now
  get("/loop")
  now - began
end
check "other workers answer during a stall", times.count { |t| t < 0.3 } == 12
check "stalled route", stalled.value
stop(pid)

# With no pool at all, on: :loop changes nothing: every route already runs there.
ENV["THREADS"] = "0"
def start_no_threads(command)
  PORT[0] = free_port
  log = "build/loop_routes-server0.log"
  env = { "BIND" => "127.0.0.1", "PORT" => PORT[0].to_s, "WORKERS" => "1", "THREADS" => "0",
         "IDLE_TIMEOUT" => "5", "SHUTDOWN_TIMEOUT" => "2", "PROBE_FILE" => PROBE_FILE }
  pid = Process.spawn(env, *command, out: log, err: %i[child out], pgroup: true)
  SPAWNED << pid
  ok = wait_until(10) do
    abort "server exited at start (no threads)" if Process.wait(pid, Process::WNOHANG)
    TCPSocket.new("127.0.0.1", PORT[0]).close
    true
  rescue Errno::ECONNREFUSED, Errno::ECONNRESET
    false
  end
  abort "server did not start (no threads)" unless ok
  pid
end

pid = start_no_threads(ARGV)
check "no pool: loop route", get("/loop")[2]
check "no pool: pool route", get("/pool")[2]
check "no pool: stream", get("/loop/stream")[2].scan(/\r\n(\w)\r\n/).flatten.join
stop(pid)

# Shutdown and restart checks for Road::Server, run against the CRuby app or its native
# build. Prints one line per check; the two runtimes must print the same lines. Timings
# vary, so they go to build/lifecycle-timings-RUNTIME.txt instead, one line per stop.
#
#   ruby probes/lifecycle/check.rb ruby probes/lifecycle/app.rb
#   ruby probes/lifecycle/check.rb build/lifecycle-app
#
# Every wait is bounded and every step waits for a mark the server writes, never a sleep
# guessed long enough. SHUTDOWN_TIMEOUT is 2 s here.
require "digest"
require "fileutils"
require "socket"

ROOT = File.expand_path("../..", __dir__)
# A port no one listens on: the kernel picks it. A fixed or random one can belong to
# another process, and then the checks would talk to that instead.
PORT = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
SPAWNED = []
# Whatever happens to the checks, no server they started outlives them: each runs in a
# process group of its own, workers included.
at_exit do
  SPAWNED.each do |pid|
    Process.kill("KILL", -pid)
  rescue StandardError
    nil
  end
end
DEADLINE = 2.0
MARKS = File.join(ROOT, "build/lifecycle-marks")
TMP_DIR = File.join(ROOT, "build/lifecycle-tmp")
RUNTIME = File.basename(ARGV[0].to_s).start_with?("ruby") ? "ruby" : "native"
TIMINGS = File.join(ROOT, "build/lifecycle-timings-#{RUNTIME}.txt")
BASE_ENV = { "PORT" => PORT.to_s, "IDLE_TIMEOUT" => "5", "SPOOL_AT" => "4096", "MAX_BODY" => (64 * 1024 * 1024).to_s,
            "SHUTDOWN_TIMEOUT" => DEADLINE.to_s, "TMPDIR" => TMP_DIR, "MARK_DIR" => MARKS }.freeze
BIG = 24 * 1024 * 1024
WRITE_STALL = 5.0 # Road::Server waits this long for a reader that stopped reading

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
def check(label, value) = puts("#{label}: #{value}")
def timing(line) = File.open(TIMINGS, "a") { |f| f.puts line }

def wait_until(timeout)
  deadline = now + timeout
  until (result = yield)
    return nil if now > deadline

    sleep 0.01
  end
  result
end

def marks(prefix) = Dir.children(MARKS).select { |n| n.start_with?(prefix) }.sort
def temp_files = Dir.children(TMP_DIR).size

# [pid, ppid] for every process: /proc on Linux (slim images have no ps), ps elsewhere.
def process_table
  return `ps -A -o pid= -o ppid=`.lines.map { |l| l.split.map(&:to_i) } unless File.directory?("/proc/self")

  Dir.children("/proc").grep(/\A\d+\z/).filter_map do |p|
    stat = begin
      File.read("/proc/#{p}/stat")
    rescue StandardError
      next
    end
    [p.to_i, stat[stat.rindex(")") + 2..].split[1].to_i]
  end
end

def descriptors(pid)
  return Dir.children("/proc/#{pid}/fd").size if File.directory?("/proc/self")

  `lsof -p #{pid} 2>/dev/null`.lines.size - 1
end

# The descriptors of pids together, once the count holds for 0.2 s: right after a response
# the server may still be closing its connection. A leaked one stays in the count.
def settled_descriptors(pids)
  count = since = nil
  wait_until(5) do
    seen = pids.sum { |p| descriptors(p) }
    if seen != count
      count = seen
      since = now
    end
    now - since >= 0.2
  end
  count
end

# All processes below pid, read from the process table.
def descendants(pid)
  table = process_table
  found = []
  frontier = [pid]
  until frontier.empty?
    parent = frontier.shift
    table.each { |child, ppid| (found << child) && (frontier << child) if ppid == parent }
  end
  found
end

def alive?(pid)
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
end

def start(command, workers, env = {})
  pid = Process.spawn(BASE_ENV.merge("WORKERS" => workers.to_s).merge(env), *command, out: File::NULL, err: File::NULL,
    pgroup: true)
  SPAWNED << pid
  ok = wait_until(10) do
    abort "server exited at start" if Process.wait(pid, Process::WNOHANG)
    TCPSocket.new("127.0.0.1", PORT).close
    true
  rescue Errno::ECONNREFUSED, Errno::ECONNRESET
    false
  end
  abort "server did not start" unless ok
  wait_until(5) do
    descendants(pid).size >= (if workers > 1 || env["JOBS"] == "1"
                                workers + (env["JOBS"] == "1" ? 1 : 0)
                              else
                                0
                              end)
  end
  pid
end

# Sends TERM and waits (bounded) for the exit. Returns a line about the exit and records
# its timing; children of the server must be gone too.
# limit: the bound on the exit, from SIGTERM.
def stop(pid, label, limit = DEADLINE + 1.5)
  children = descendants(pid)
  t0 = now
  Process.kill("TERM", pid)
  status = nil
  wait_until(DEADLINE + 6) { status = Process.wait2(pid, Process::WNOHANG)&.last }
  took = now - t0
  if status.nil?
    Process.kill("KILL", pid)
    Process.wait(pid)
  end
  left = wait_until(1) { children.none? { |c| alive?(c) } } ? 0 : children.count { |c| alive?(c) }
  timing format("%-6s %-34s exit after %.3f s", RUNTIME, label, took)
  bounded = !status.nil? && took <= limit
  status ? "exit=#{status.exitstatus.inspect} bounded=#{bounded} orphans=#{left}" : "still running after #{DEADLINE + 6} s, orphans=#{left}"
end

# Reads whatever the socket gives until EOF or timeout.
def read_all(sock, timeout)
  out = "".b
  deadline = now + timeout
  while (left = deadline - now) > 0 && IO.select([sock], nil, nil, left)
    chunk = begin
      sock.readpartial(1 << 20)
    rescue EOFError, Errno::ECONNRESET
      break
    end
    out << chunk
  end
  out
end

def read_until(sock, needle, timeout)
  out = "".b
  deadline = now + timeout
  until out.include?(needle) || (left = deadline - now) <= 0 || !IO.select([sock], nil, nil, left)
    out << begin
      sock.readpartial(4096)
    rescue StandardError
      break
    end
  end
  out
end

def status_line(out) = out[%r{\AHTTP/1\.1 \d{3}[^\r]*}] || "none"
def body_of(out) = out.split("\r\n\r\n".b, 2)[1].to_s

def get(path, close: true)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write("GET #{path} HTTP/1.1\r\nHost: x\r\n#{"Connection: close\r\n" if close}\r\n")
  close ? read_all(sock, 5) : sock
ensure
  sock&.close if close
end

def ok_count(n) = n.times.count { status_line(get("/hello/A")).include?("200") }

def multipart(size)
  data = Random.new(size).bytes(size)
  boundary = "LifecycleProbe"
  body = "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"up.bin\"\r\n" \
         "Content-Type: application/octet-stream\r\n\r\n".b + data + "\r\n--#{boundary}--\r\n".b
  "POST /upload HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=#{boundary}\r\n" \
  "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n".b + body
end

def reset_dirs
  [MARKS, TMP_DIR].each { |dir| FileUtils.rm_rf(dir) && FileUtils.mkdir_p(dir) }
  File.binwrite(File.join(MARKS, "big.bin"), Random.new(7).bytes(BIG))
end

# One stop while each kind of connection is open, with one worker and then two.
def shutdown_checks(command, workers)
  w = "workers=#{workers}"
  reset_dirs

  # An idle keep-alive connection is closed, and the server exits at once.
  pid = start(command, workers)
  sock = get("/hello/keep", close: false)
  first = begin
    sock.readpartial(4096)
  rescue StandardError
    ""
  end
  line = stop(pid, "#{w} idle keep-alive")
  rest = read_all(sock, 1)
  sock.close
  check "#{w} idle keep-alive", "#{status_line(first)} | then closed=#{rest.empty?} | #{line}"
  check "#{w} restart at once", "ok=#{ok_count_after_start(command, workers)}"

  # A handler still running at SIGTERM finishes, and its client gets the whole response.
  pid = start(command, workers)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write("GET /slow/800 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  started = wait_until(5) { !marks("slow-started").empty? }
  line = stop(pid, "#{w} handler running")
  out = read_all(sock, 1)
  sock.close
  check "#{w} handler running at SIGTERM", "started=#{!started.nil?} | #{status_line(out)} | #{body_of(out)} | #{line}"

  # systemd's default KillMode sends SIGTERM to every process of the unit at once, and the
  # parent passes on another: the handler still finishes.
  FileUtils.rm_f(Dir[File.join(MARKS, "slow-started-*")])
  pid = start(command, workers)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write("GET /slow/800 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  started = wait_until(5) { !marks("slow-started").empty? }
  descendants(pid).each { |child| Process.kill("TERM", child) }
  line = stop(pid, "#{w} SIGTERM to every process")
  out = read_all(sock, 1)
  sock.close
  check "#{w} SIGTERM to every process", "started=#{!started.nil?} | #{status_line(out)} | #{line}"

  # An upload still arriving at SIGTERM completes if the rest comes before the deadline.
  pid = start(command, workers)
  request = multipart(300_000)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write(request.byteslice(0, 150_000))
  spooled = wait_until(5) { temp_files > 0 }
  Process.kill("TERM", pid)
  sleep 0.3 # the rest arrives well inside the deadline
  begin
    sock.write(request.byteslice(150_000, request.bytesize))
  rescue StandardError
    nil
  end
  out = read_all(sock, DEADLINE + 2)
  sock.close
  line = stop_after_term(pid, "#{w} upload finished in time")
  check "#{w} upload finished during shutdown",
    "spooled=#{!spooled.nil?} | #{status_line(out)} | #{body_of(out)} | temp files=#{temp_files} | #{line}"

  # One that stalls is cancelled at the deadline: no response, no handler, no temp file.
  FileUtils.rm_f(Dir[File.join(MARKS, "upload-handled-*")])
  pid = start(command, workers)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write(request.byteslice(0, 150_000))
  spooled = wait_until(5) { temp_files > 0 }
  line = stop(pid, "#{w} upload stalled")
  out = read_all(sock, 1)
  sock.close
  check "#{w} upload stalled at SIGTERM",
    "spooled=#{!spooled.nil?} | response=#{status_line(out)} | handled=#{!marks("upload-handled").empty?} | temp files=#{temp_files} | #{line}"

  # A download being read completes; Content-Length tells a cut one from a whole one.
  pid = start(command, workers)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write("GET /files/big.bin HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  first = sock.readpartial(65_536)
  Process.kill("TERM", pid)
  out = first + read_all(sock, DEADLINE + 3)
  sock.close
  line = stop_after_term(pid, "#{w} download being read")
  length = out[/content-length: (\d+)/i, 1].to_i
  check "#{w} download read during shutdown", "#{status_line(out)} | complete=#{body_of(out).bytesize == length && length == BIG} | #{line}"

  # A client that stops reading holds the download past the deadline: the server gives up,
  # and the client sees fewer bytes than Content-Length.
  pid = start(command, workers)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 65_536)
  sock.write("GET /files/big.bin HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  first = sock.readpartial(65_536)
  # With one worker there is no parent to kill it: a write already waiting for the reader
  # when SIGTERM comes waits up to its 5 s stall limit.
  line = stop(pid, "#{w} download stalled", workers == 1 ? WRITE_STALL + 1.5 : DEADLINE + 1.5)
  out = first + read_all(sock, 3)
  sock.close
  length = out[/content-length: (\d+)/i, 1].to_i
  check "#{w} download stalled at SIGTERM", "#{status_line(out)} | cut short=#{body_of(out).bytesize < length} | #{line}"

  # A WebSocket gets a close frame with 1001 (going away), and its handler hears of it.
  pid = start(command, workers)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write("GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
  hello = read_until(sock, "opened", 5)
  line = stop(pid, "#{w} websocket open")
  out = read_all(sock, 1)
  sock.close
  code = out.bytesize >= 4 && (out.getbyte(0) & 0x0f) == 8 ? out.byteslice(2, 2).unpack1("n") : "none"
  check "#{w} websocket at SIGTERM", "#{status_line(hello.to_s)} | close frame=#{code} | handler closed=#{!marks("ws-closed").empty?} | #{line}"
  check "#{w} temp files left", temp_files
end

def stop_after_term(pid, label)
  t0 = now
  status = nil
  wait_until(DEADLINE + 6) { status = Process.wait2(pid, Process::WNOHANG)&.last }
  took = now - t0
  timing format("%-6s %-34s exit after %.3f s (from end of client wait)", RUNTIME, label, took)
  status ? "exit=#{status.exitstatus.inspect}" : "still running"
end

def ok_count_after_start(command, workers)
  pid = start(command, workers)
  ok = ok_count(5)
  stop(pid, "restart")
  ok
end

# A worker killed mid-request: its client gets no response, the parent starts another
# worker, and the remaining one keeps serving.
def killed_worker(command)
  reset_dirs
  pid = start(command, 2)
  sock = TCPSocket.new("127.0.0.1", PORT)
  sock.write("GET /slow/3000 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  name = wait_until(5) { marks("slow-started").first }
  victim = name.to_s.split("-").last.to_i
  t0 = now
  Process.kill("KILL", victim)
  out = read_all(sock, 2)
  sock.close
  served = ok_count(10)
  replaced = wait_until(5) { (kids = descendants(pid)).size == 2 && !kids.include?(victim) }
  timing format("%-6s %-34s replaced after %.3f s", RUNTIME, "killed worker", now - t0)
  check "worker killed mid-request", "response=#{status_line(out)} bytes=#{out.bytesize} | others served=#{served}/10 | replaced=#{!replaced.nil?}"
  check "stop after a replaced worker", stop(pid, "after replaced worker")
end

# The parent killed outright (SIGKILL, an OOM kill): its workers and jobs process notice
# they are orphans and stop as at SIGTERM, so nothing keeps serving on the port.
def killed_parent(command)
  reset_dirs
  pid = start(command, 2, "JOBS" => "1", "JOB_EVERY" => "0.25", "JOB_MS" => "0")
  children = descendants(pid)
  t0 = now
  Process.kill("KILL", pid)
  Process.wait(pid)
  gone = wait_until(DEADLINE + 3) { children.none? { |c| alive?(c) } }
  timing format("%-6s %-34s children gone after %.3f s", RUNTIME, "parent killed", now - t0)
  refused = begin
    TCPSocket.new("127.0.0.1", PORT).close
    false
  rescue Errno::ECONNREFUSED
    true
  end
  check "parent killed", "children=#{children.size} all stopped=#{!gone.nil?} port released=#{refused}"
end

# The job runs in one scheduler process however many workers there are; at SIGTERM a run
# in progress finishes and no new one starts.
def jobs(command)
  reset_dirs
  pid = start(command, 3, "JOBS" => "1", "JOB_EVERY" => "0.25", "JOB_MS" => "0")
  wait_until(5) { marks("job-end").size >= 4 }
  pids = marks("job-start").map { |n| n.split("-")[2] }.uniq
  check "job scheduler", "runs=#{marks("job-start").size >= 4} processes=#{pids.size} workers=3"
  check "stop with idle jobs", stop(pid, "jobs idle")

  reset_dirs
  pid = start(command, 2, "JOBS" => "1", "JOB_EVERY" => "0.2", "JOB_MS" => "900")
  running = wait_until(5) { marks("job-start").size > marks("job-end").size }
  line = stop(pid, "job running")
  started = marks("job-start").size
  ended = marks("job-end").size
  sleep 0.5
  check "job running at SIGTERM",
    "running=#{!running.nil?} | finished=#{started == ended} | new runs after=#{marks("job-start").size - started} | #{line}"
end

# Repeated start/stop cycles: the same number of processes and descriptors each time,
# and no temporary files left.
def cycles(command)
  reset_dirs
  counts = Array.new(4) do
    pid = start(command, 2)
    ok_count(20)
    kids = descendants(pid)
    fds = settled_descriptors([pid] + kids)
    stop(pid, "cycle")
    [kids.size, fds]
  end
  timing "#{RUNTIME} cycles processes,descriptors: #{counts.map { |k, f| "#{k},#{f}" }.join(" ")}"
  check "4 start/stop cycles",
    "same processes=#{counts.map(&:first).uniq.size == 1} same descriptors=#{counts.map(&:last).uniq.size == 1} temp files=#{temp_files}"
end

abort "usage: check.rb COMMAND..." if ARGV.empty?
FileUtils.mkdir_p(File.dirname(TIMINGS))
File.write(TIMINGS, "")
shutdown_checks(ARGV, 1)
shutdown_checks(ARGV, 2)
killed_worker(ARGV)
killed_parent(ARGV)
jobs(ARGV)
cycles(ARGV)

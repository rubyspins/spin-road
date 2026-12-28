# Transport checks for Road::Server, run against the CRuby app or its native build.
# Prints one line per check; the two runtimes must print the same lines.
#
#   ruby probes/server/check.rb ruby probes/server/app.rb
#   ruby probes/server/check.rb build/server-app
require "digest"
require "fileutils"
require "socket"
require "timeout"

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
# Uploads spool to TMP_DIR past 4 KiB and are saved in SAVE_DIR; both are emptied first.
TMP_DIR = File.expand_path("../../build/server-tmp", __dir__)
SAVE_DIR = File.expand_path("../../build/server-saved", __dir__)
ENV_VARS = { "PORT" => PORT.to_s, "IDLE_TIMEOUT" => "1", "SPOOL_AT" => "4096",
            "TMPDIR" => TMP_DIR, "SAVE_DIR" => SAVE_DIR }.freeze

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def start(command, workers, env = {})
  pid = Process.spawn(ENV_VARS.merge("WORKERS" => workers.to_s).merge(env), *command, out: File::NULL, err: File::NULL,
    pgroup: true)
  SPAWNED << pid
  deadline = now + 10
  begin
    abort "server exited at start" if Process.wait(pid, Process::WNOHANG)
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    abort "server did not start" if now > deadline
    sleep 0.05
    retry
  end
  pid
end

# Sends data and returns everything read until EOF or timeout, plus seconds waited.
def exchange(data, timeout: 3, chunks: 1)
  sock = TCPSocket.new("127.0.0.1", PORT)
  t0 = now
  slice = (data.bytesize + chunks - 1) / [chunks, 1].max
  unless data.empty?
    data.bytes.each_slice([slice, 1].max) do |part|
      sock.write(part.pack("C*"))
    rescue StandardError
      break
    end
  end
  out = +""
  while (ready = IO.select([sock], nil, nil, timeout - (now - t0))) && ready
    chunk = begin
      sock.readpartial(65_536)
    rescue StandardError
      break
    end
    out << chunk
  end
  [out, now - t0]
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

def status_lines(out) = out.scan(%r{HTTP/1\.1 \d{3}[^\r]*}).join(", ")

def check(label, value) = puts("#{label}: #{value}")

def run_checks(command)
  [TMP_DIR, SAVE_DIR].each { |dir| FileUtils.rm_rf(dir) && FileUtils.mkdir_p(dir) }
  pid = start(command, 1)
  get = "GET /hello/Ada HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
  out, = exchange(get)
  check "get", "#{status_lines(out)} | #{out.split("\r\n\r\n", 2)[1]}"
  out, = exchange("GET /hello/A HTTP/1.1\r\nHost: x\r\n\r\n" + get)
  check "pipelined", status_lines(out)
  out, = exchange("GET /hello/A HTTP/1.1\r\nX-Pad: #{"a" * 9000}\r\n\r\n", chunks: 4)
  check "head over 8 KiB", status_lines(out)
  out, = exchange("GET /hello/A HTTP/1.1\r\nX-Pad: #{"a" * 9000}", chunks: 4)
  check "unterminated head over 8 KiB", status_lines(out)
  out, = exchange("POST /echo HTTP/1.1\r\nContent-Length: 65537\r\n\r\n")
  check "body over 64 KiB", status_lines(out)
  out, = exchange("POST /echo HTTP/1.1\r\nContent-Length: 65536\r\nConnection: close\r\n\r\n" + "b" * 65_536, chunks: 8)
  check "body at 64 KiB", "#{status_lines(out)} | #{out.split("\r\n\r\n", 2)[1]}"
  out, waited = exchange("", timeout: 4)
  check "idle socket", "closed=#{waited < 3.5} within_2.5s=#{waited <= 2.5} bytes=#{out.bytesize}"
  out, waited = exchange("GET /hello/A HTTP/1.1\r\nHost:", timeout: 4)
  check "half-sent head", "closed=#{waited < 3.5} bytes=#{out.bytesize}"
  check "burst of 200 connections", burst(200)
  stop(pid, "sigterm")
  pid = start(command, 2)
  check "killed worker", replaced_worker(pid)
  stop(pid, "sigterm with 2 workers")
  big_files(command)
  jobs(command)
  threads_requires_opt_in(command)
  request_ids(command)
end

# The native server learns the client's address from its transport. trust_proxy by
# address must see 127.0.0.1 there, as Rack sees REMOTE_ADDR.
def request_ids(command)
  %w[private list].each do |mode|
    pid = start(command, 1, "REQUEST_IDS" => mode)
    out, = exchange("GET /id HTTP/1.1\r\nX-Request-Id: edge-42\r\nConnection: close\r\n\r\n")
    body = out.split("\r\n\r\n", 2)[1].to_s
    header = out[/^x-request-id: ([^\r]*)/i, 1]
    check "request id, trust_proxy #{mode}", "#{status_lines(out)} inbound_used=#{body == "edge-42"} header_matches_body=#{header == body}"
    stop(pid, "sigterm request ids #{mode}")
  end
end

# Setting THREADS > 0 without requiring road/threads fails at boot with a clear message.
def threads_requires_opt_in(command)
  err_log = File.join(SAVE_DIR, "threads-err.log")
  pid = Process.spawn(ENV_VARS.merge("WORKERS" => "1", "THREADS" => "4"), *command, out: File::NULL, err: err_log, pgroup: true)
  _, status = Process.wait2(pid)
  err = File.read(err_log)
  check "threads without road/threads fails at boot", "failed=#{!status.success?} mentions_require=#{err.include?('require "road/threads"')}"
end

# Jobs run in one process of their own: again after an error, beside requests, and in a
# new process when that one is killed.
def jobs(command)
  log = File.join(SAVE_DIR, "jobs.log")
  File.delete(log) if File.exist?(log)
  runs = -> { File.exist?(log) ? File.readlines(log, chomp: true) : [] }
  wait_for = lambda do |timeout, &done|
    deadline = now + timeout
    sleep 0.05 until done.call || now > deadline
    done.call
  end
  pid = start(command, 2, "JOB_LOG" => log)
  check "job ran three times", wait_for.call(6) { runs.call.size >= 3 }
  check "in one process", runs.call.uniq.size
  slowest = Array.new(20) do
    started = now
    exchange("GET /hello/A HTTP/1.1\r\nConnection: close\r\n\r\n")
    sleep 0.03
    now - started
  end.max
  check "requests do not wait for a job", slowest < 0.4
  victim = runs.call.last.to_i
  Process.kill("KILL", victim)
  check "killed jobs process is replaced", wait_for.call(6) { runs.call.last.to_i != victim }
  stop(pid, "sigterm with jobs")
  left = runs.call.size
  sleep 1
  check "no job after sigterm", runs.call.size == left
end

# A multipart upload: one note field and one file of size pseudo-random bytes.
def multipart(name, size)
  data = Random.new(size).bytes(size)
  boundary = "RoadProbe#{size}"
  body = "--#{boundary}\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nbig one\r\n" \
         "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"#{name}\"\r\n" \
         "Content-Type: application/octet-stream\r\n\r\n".b + data + "\r\n--#{boundary}--\r\n".b
  head = "POST /upload HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=#{boundary}\r\n" \
         "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n"
  [head.b + body, data]
end

def response_body(out) = out.split("\r\n\r\n".b, 2)[1].to_s

# Bodies over SPOOL_AT go to a temporary file as they arrive, multipart files to their
# own, and send_file streams from disk; no temporary file outlives its request.
def big_files(command)
  pid = start(command, 1, "MAX_BODY" => (8 * 1024 * 1024).to_s)
  [["small.bin", 1000], ["spooled.bin", 40_000], ["three-mb.bin", 3 * 1024 * 1024]].each do |name, size|
    request, data = multipart(name, size)
    out, = exchange(request, timeout: 20, chunks: 64)
    sum = 0
    data.each_byte { |b| sum = (sum + b) % 4_294_967_296 }
    check "upload #{name}", "#{status_lines(out)} | #{response_body(out)} | expected sum=#{sum}"
    out, = exchange("GET /files/#{name} HTTP/1.1\r\nConnection: close\r\n\r\n", timeout: 20)
    got = response_body(out)
    check "download #{name}", "#{status_lines(out)} | #{got.bytesize} bytes same=#{Digest::SHA256.digest(got) == Digest::SHA256.digest(data)}"
  end
  out, = exchange("HEAD /files/three-mb.bin HTTP/1.1\r\nConnection: close\r\n\r\n")
  check "head of a streamed file", "#{status_lines(out)} | #{out[/content-length: \d+/]} | body=#{response_body(out).bytesize}"
  three_mb = Random.new(3 * 1024 * 1024).bytes(3 * 1024 * 1024)
  out, = exchange("GET /files/three-mb.bin HTTP/1.1\r\nRange: bytes=1000000-1199999\r\nConnection: close\r\n\r\n", timeout: 20)
  got = response_body(out)
  check "range slice of streamed file",
    "#{status_lines(out)} | #{out[/content-range: [^\r]+/]} | #{got.bytesize} bytes same=#{got == three_mb.byteslice(1_000_000, 200_000)}"
  out, = exchange("GET /files/three-mb.bin HTTP/1.1\r\nRange: bytes=-1000\r\nConnection: close\r\n\r\n", timeout: 20)
  got = response_body(out)
  check "suffix range of streamed file",
    "#{status_lines(out)} | #{out[/content-range: [^\r]+/]} | #{got.bytesize} bytes same=#{got == three_mb.byteslice(three_mb.bytesize - 1000, 1000)}"
  out, = exchange("GET /files/three-mb.bin HTTP/1.1\r\nRange: bytes=99999999-\r\nConnection: close\r\n\r\n")
  check "unsatisfiable range", "#{status_lines(out)} | #{out[/content-range: [^\r]+/]} | body=#{response_body(out).bytesize}"
  out, = exchange("HEAD /files/three-mb.bin HTTP/1.1\r\nRange: bytes=0-99\r\nConnection: close\r\n\r\n")
  check "head with range",
    "#{status_lines(out)} | #{out[/content-range: [^\r]+/]} | #{out[/content-length: \d+/]} | body=#{response_body(out).bytesize}"
  slow = TCPSocket.new("127.0.0.1", PORT)
  slow.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 16_384)
  slow.write("GET /files/three-mb.bin HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  slow.readpartial(4096) # response started; now stop reading so the send buffer fills
  t0 = now
  fast_ok = 20.times.count { exchange("GET /hello/fast HTTP/1.1\r\nConnection: close\r\n\r\n").first.start_with?("HTTP/1.1 200") }
  fast_elapsed = now - t0
  slow.close
  check "slow reader does not block others", "ok=#{fast_ok}/20 fast=#{fast_elapsed < 0.5}"
  out, = exchange("GET /big/9 HTTP/1.1\r\nConnection: close\r\n\r\n", timeout: 10)
  check "9 MB text response", "#{status_lines(out)} | #{response_body(out).bytesize} bytes"
  get_big = "GET /big/3 HTTP/1.1\r\n\r\n"
  check "client that closed its sending side", half_closed(get_big)
  check "the same with two requests", half_closed(get_big * 2)
  request, = multipart("cut.bin", 200_000)
  exchange(request.byteslice(0, 100_000), timeout: 1)
  sleep 1.5 # the idle sweep closes the half-sent upload
  pipelined = "GET /files/small.bin HTTP/1.1\r\n\r\nGET /hello/after HTTP/1.1\r\nConnection: close\r\n\r\n"
  out, = exchange(pipelined)
  check "file then pipelined request", "#{status_lines(out)} | ends=#{out.end_with?("Hello, after!")}"
  check "temporary files left", Dir.children(TMP_DIR).size
  stop(pid, "sigterm after big files")
end

# The child pids of parent: /proc on Linux (slim images have no pgrep), pgrep elsewhere.
def child_pids(parent)
  return `pgrep -P #{parent}`.split.map(&:to_i) unless File.directory?("/proc/self")

  Dir.children("/proc").grep(/\A\d+\z/).filter_map do |p|
    stat = begin
      File.read("/proc/#{p}/stat")
    rescue StandardError
      next
    end
    p.to_i if stat[stat.rindex(")") + 2..].split[1].to_i == parent
  end.sort
end

# Kills one of the parent's two workers and checks that the parent starts another.
def replaced_worker(parent)
  deadline = now + 5
  until (initial = child_pids(parent)).size == 2
    return "expected two workers at startup" if now > deadline

    sleep 0.05
  end
  victim = initial.first
  Process.kill("KILL", victim)
  deadline = now + 5
  # The parent can reap the victim between two /proc reads. Require both
  # conditions in one snapshot, including a PID absent before the kill.
  loop do
    workers = child_pids(parent)
    break if workers.size == 2 && !workers.include?(victim) && !(workers - initial).empty?
    return "replacement timed out" if now > deadline

    sleep 0.1
  end
  ok = 20.times.count { exchange("GET /hello/A HTTP/1.1\r\nConnection: close\r\n\r\n").first.start_with?("HTTP/1.1 200") }
  workers = child_pids(parent)
  "replaced=#{!workers.include?(victim)} workers=#{workers.size} ok=#{ok}/20"
end

# Opens count connections at once (beyond macOS's 128 backlog), then sends one request
# on each and counts the 200 responses.
def burst(count)
  socks = []
  connected = 0
  count.times do
    sock = Socket.new(:INET, :STREAM)
    begin
      sock.connect_nonblock(Socket.sockaddr_in(PORT, "127.0.0.1"))
    rescue IO::WaitWritable, Errno::EINPROGRESS
    end
    socks << sock
  end
  ok = 0
  socks.each do |sock|
    next unless IO.select(nil, [sock], nil, 3)

    begin
      sock.connect_nonblock(Socket.sockaddr_in(PORT, "127.0.0.1"))
    rescue Errno::EISCONN
    rescue SystemCallError
      next
    end
    connected += 1
    sock.write("GET /hello/b HTTP/1.1\r\nConnection: close\r\n\r\n")
  end
  socks.each do |sock|
    out = +""
    while IO.select([sock], nil, nil, 5)
      chunk = begin
        sock.readpartial(4096)
      rescue StandardError
        break
      end
      out << chunk
    end
    ok += 1 if out.start_with?("HTTP/1.1 200")
  end
  "connected=#{connected} ok=#{ok}"
ensure
  socks&.each do |s|
    s.close
  rescue StandardError
    nil
  end
end

def stop(pid, label)
  Process.kill("TERM", pid)
  deadline = now + 3
  status = nil
  until status || now > deadline
    status = Process.wait2(pid, Process::WNOHANG)&.last
    sleep 0.02 unless status
  end
  if status.nil?
    Process.kill("KILL", pid)
    Process.wait(pid)
  end
  check label, status ? "exit=#{status.exitstatus.inspect} signaled=#{status.signaled?}" : "still running after 3 s"
end

abort "usage: check.rb COMMAND..." if ARGV.empty?
run_checks(ARGV)

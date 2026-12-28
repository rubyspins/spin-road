# Parity check for probes/rate_limit_http.rb on CRuby and native Spinel:
# 1. Single-threaded server (without request_ids) resolves peer lazily for client_ip.
# 2. WORKERS=2: each worker keeps its own in-memory count (2 workers allow 2 each).
# 3. THREADS=4: concurrent requests on one worker enforce the exact limit safely,
#    and threads that make the first requests at once share one limiter.
require "socket"

SPAWNED = []
at_exit do
  SPAWNED.each do |pid|
    Process.kill("KILL", -pid)
  rescue StandardError
    nil
  end
end

def free_port = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1] }

def start_server(command, workers:, threads:)
  port = free_port
  log = "build/rate_limit_http_w#{workers}_t#{threads}.log"
  env = {
    "BIND" => "127.0.0.1",
    "PORT" => port.to_s,
    "WORKERS" => workers.to_s,
    "THREADS" => threads.to_s,
    "IDLE_TIMEOUT" => "15",
    "SHUTDOWN_TIMEOUT" => "1"
  }
  pid = Process.spawn(env, *command, out: log, err: %i[child out], pgroup: true)
  SPAWNED << pid
  200.times do
    TCPSocket.new("127.0.0.1", port).close
    return [pid, port]
  rescue SystemCallError
    sleep 0.05
  end
  abort "server did not start: #{File.read(log).lines.last(5).join}"
end

def stop_server(pid)
  begin
    Process.kill("TERM", -pid)
  rescue StandardError
    nil
  end
  begin
    Process.wait(pid)
  rescue StandardError
    nil
  end
end

def http_request(port, method, path, headers = {})
  sock = TCPSocket.new("127.0.0.1", port)
  req = "#{method} #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n"
  headers.each { |k, v| req << "#{k}: #{v}\r\n" }
  req << "\r\n"
  sock.write(req)
  raw = sock.read
  sock.close
  head, body = raw.split("\r\n\r\n", 2)
  lines = head.to_s.split("\r\n")
  status = lines.shift.to_s.split(" ", 3)[1].to_i
  hdrs = {}
  lines.each do |l|
    k, v = l.split(":", 2)
    hdrs[k.downcase] = v.to_s.strip if k
  end
  [status, hdrs, body.to_s]
end

Dir.mkdir("build") unless File.directory?("build")

# 1. Single-threaded server: lazy peer resolution + direct loopback vs proxy XFF + 429 Retry-After
pid, port = start_server(ARGV, workers: 1, threads: 0)
begin
  s1, _h1, b1 = http_request(port, "GET", "/who")
  s2, _h2, b2 = http_request(port, "GET", "/who", "X-Forwarded-For" => "203.0.113.9")
  puts "single direct: #{s1} #{b1.sub(/ pid=\d+/, "")}"
  puts "single xff: #{s2} #{b2.sub(/ pid=\d+/, "")}"

  hits = 3.times.map { http_request(port, "POST", "/hit") }
  puts "single hits: #{hits.map { |s, _, _| s }.join(",")} retry_after_positive=#{hits[2][1]["retry-after"].to_i >= 1}"
ensure
  stop_server(pid)
end

# 2. WORKERS=2: each worker counts independently (keep-alive connections pinned to distinct workers)
pid, port = start_server(ARGV, workers: 2, threads: 0)
begin
  sleep 0.25 # let both workers listen
  # Open keep-alive connections via GET /who until we hold one per distinct worker PID
  by_pid = {}
  socks = []
  30.times do
    sock = TCPSocket.new("127.0.0.1", port)
    socks << sock
    sock.write("GET /who HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    raw = +""
    raw << sock.readpartial(4096) until raw.include?("\r\n\r\n")
    head, rest = raw.split("\r\n\r\n", 2)
    cl = head[/content-length:\s*(\d+)/i, 1].to_i
    rest << sock.readpartial(4096) while rest.bytesize < cl
    worker_pid = rest[/pid=(\d+)/, 1]
    by_pid[worker_pid] = sock if worker_pid && !by_pid.key?(worker_pid)
    break if by_pid.size == 2
  end
  raise "expected 2 workers, saw #{by_pid.size}" unless by_pid.size == 2

  # Send 3 POST /hit requests on each worker's pinned connection -> each worker allows 2 then blocks 3rd (429)
  per_worker = by_pid.values.map do |sock|
    3.times.map do
      sock.write("POST /hit HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Forwarded-For: 198.51.100.77\r\n\r\n")
      raw = +""
      raw << sock.readpartial(4096) until raw.include?("\r\n\r\n")
      head, rest = raw.split("\r\n\r\n", 2)
      cl = head[/content-length:\s*(\d+)/i, 1].to_i
      rest << sock.readpartial(4096) while rest.bytesize < cl
      head.lines.first.split(" ", 3)[1].to_i
    end.join(",")
  end
  socks.each do |s|
    s.close
  rescue StandardError
    nil
  end
  puts "two workers: #{per_worker.sort.join(" | ")}"
ensure
  stop_server(pid)
end

# 3. THREADS=4: 20 concurrent requests share one limit=5 bucket -> exactly 5 succeed and 15 get 429
pid, port = start_server(ARGV, workers: 1, threads: 4)
begin
  s_who, _h_who, b_who = http_request(port, "GET", "/who")
  puts "threaded who: #{s_who} #{b_who.sub(/ pid=\d+/, "")}"
  results = Array.new(20) do
    Thread.new { http_request(port, "POST", "/concurrent")[0] }
  end.map(&:value)
  puts "threaded 20 reqs (limit 5): ok=#{results.count(200)} limited=#{results.count(429)}"
  puts "first use by 4 threads, 500 times: #{http_request(port, "GET", "/first_use")[2]}"
ensure
  stop_server(pid)
end

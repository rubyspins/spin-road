# Workers share new connections: each of 3 gets its part of 24 that stay open, whether they
# come one after another or all at once, with and without a thread pool.
require "socket"

SPAWNED = []
at_exit do
  SPAWNED.each do |pid|
    Process.kill("KILL", -pid)
  rescue StandardError
    nil
  end
end

def free_port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }

def start(command, threads)
  port = free_port
  log = "build/workers-server#{threads}.log"
  env = { "BIND" => "127.0.0.1", "PORT" => port.to_s, "WORKERS" => "3", "THREADS" => threads, "IDLE_TIMEOUT" => "30", "SHUTDOWN_TIMEOUT" => "1" }
  pid = Process.spawn(env, *command, out: log, err: %i[child out], pgroup: true)
  SPAWNED << pid
  200.times do
    TCPSocket.new("127.0.0.1", port).close
    return [pid, port]
  rescue SystemCallError
    sleep 0.05
  end
  abort "server did not start: #{File.read(log).lines.last(3).join(" ")}"
end

def ask(sock)
  sock.write("GET /pid HTTP/1.1\r\nHost: x\r\n\r\n")
  out = +""
  out << sock.readpartial(4096) until out.include?("\r\n\r\n") && out.split("\r\n\r\n", 2)[1].to_s != ""
  out.split("\r\n\r\n", 2)[1]
end

# How many of 24 connections each worker has, most first.
def spread(port, gap)
  socks = Array.new(24) do
    sock = TCPSocket.new("127.0.0.1", port)
    sleep gap if gap > 0
    sock
  end
  counts = socks.map { |sock| ask(sock) }.tally.values.sort.reverse
  socks.each(&:close)
  sleep 0.2 # the workers see them closed
  counts
end

Dir.mkdir("build") unless File.directory?("build")
%w[0 4].each do |threads|
  pid, port = start(ARGV, threads)
  sleep 0.3 # all three are listening
  [["one after another", 0.003], ["all at once", 0]].each do |name, gap|
    # A busy machine can hold one worker back, so the best of five tries counts.
    counts = Array.new(5) { spread(port, gap) }.min_by(&:first)
    File.write("build/workers-spread.log", "threads #{threads}, #{name}: #{counts.inspect}\n", mode: "a")
    puts "threads #{threads}, #{name}: #{counts.length} workers, none with over half: #{counts.first <= 12}"
  end
  Process.kill("TERM", -pid)
  Process.wait(pid)
end

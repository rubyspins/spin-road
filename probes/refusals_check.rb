# Starts probes/refusals.rb (CRuby, or its native binary) and uploads far more than it takes,
# as a browser does: without asking first (Expect), and without reading until all is sent. The
# client has to get the whole 413 and a clean end, not a reset. Meanwhile others are served,
# and a refused client that says nothing more is let go.
require "socket"
require "timeout"

SIZE = 8_000_000

def upload(port, chunked: false)
  sock = TCPSocket.new("127.0.0.1", port)
  length = chunked ? "Transfer-Encoding: chunked" : "Content-Length: #{SIZE}"
  sock.write("POST /upload HTTP/1.1\r\nHost: x\r\n#{length}\r\n\r\n")
  piece = chunked ? "2000\r\n#{"x" * 8192}\r\n" : "x" * 8192
  (SIZE / 8192).times { sock.write(piece) }
  yield if block_given?
  "#{sock.read.lines.first.chomp}, all sent"
rescue SystemCallError => e
  e.class.name
ensure
  sock&.close
end

def get(port)
  TCPSocket.open("127.0.0.1", port) do |sock|
    sock.write("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    sock.read.split("\r\n\r\n", 2).last
  end
end

%w[0 2].each do |threads|
  port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
  env = { "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1", "THREADS" => threads, "IDLE_TIMEOUT" => "1" }
  pid = Process.spawn(env, *ARGV, out: File::NULL)
  Timeout.timeout(20) do
    begin
      get(port)
    rescue Errno::ECONNREFUSED
      sleep 0.025
      retry
    end
    puts "#{threads} threads: #{upload(port)}"
    puts "  chunked: #{upload(port, chunked: true)}"
    puts "  others meanwhile: #{upload(port) { puts "  #{get(port)}" }}"

    quiet = TCPSocket.new("127.0.0.1", port)
    quiet.write("POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: #{SIZE}\r\n\r\nsome of it")
    quiet.readpartial(1000)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    quiet.write("more")
    sleep 0.1
    kept = begin
      quiet.write("more")
    rescue StandardError
      0
    end == 4
    # Once the server has closed, what is sent is answered with a reset.
    begin
      loop do
        quiet.write("x")
        sleep 0.05
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) - started > 0.5
      end
      sleep 2.2
      3.times do
        quiet.write("x")
        sleep 0.05
      end
      puts "  a silent client: kept open"
    rescue SystemCallError
      puts "  a silent client: kept a moment #{kept}, then let go"
    end
    puts "  still serving: #{get(port)}"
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
end

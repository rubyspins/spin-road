# Starts probes/open_files.rb (CRuby, or its native binary) with room for 60 open files and
# opens 150 connections. The server has to stay up without spinning, keep answering the
# connections it has, say why once, and take new ones when the others have left.
require "socket"
require "tempfile"
require "timeout"

def ask(sock, seconds = 5)
  sock.write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
  sock.wait_readable(seconds) ? sock.readpartial(500)[/\d{3}/] : "no answer"
rescue SystemCallError, EOFError => e
  e.class.name
end

def cpu_seconds(pid)
  minutes, seconds = `ps -o time= -p #{pid}`.strip.split(":").last(2)
  minutes.to_i * 60 + seconds.to_f
end

[{ "THREADS" => "0" }, { "THREADS" => "2" }, { "THREADS" => "0", "ROAD_TRANSPORT" => "select" }].each do |settings|
  port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
  log = Tempfile.new("open-files")
  env = { "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1", "IDLE_TIMEOUT" => "30" }.merge(settings)
  pid = Process.spawn(env, *ARGV, out: File::NULL, err: log.path, rlimit_nofile: 60)
  first = Timeout.timeout(10) do
    TCPSocket.new("127.0.0.1", port)
  rescue Errno::ECONNREFUSED
    sleep 0.025
    retry
  end
  puts "#{settings.values.join(" ")}: before #{ask(first)}"
  others = Array.new(150) { TCPSocket.new("127.0.0.1", port) }
  sleep 0.3
  used = cpu_seconds(pid)
  sleep 1.5
  puts "  at the limit: #{ask(first)}, spinning #{cpu_seconds(pid) - used > 0.7}"
  others.each(&:close)
  # macOS drops a connection that accept has no file for, so one made before the server has
  # seen the others leave can be lost there. Linux keeps it waiting.
  answer = nil
  20.times do
    answer = ask(TCPSocket.new("127.0.0.1", port))
    break if answer == "200"

    sleep 0.1
  end
  puts "  after they left: #{answer}"
  puts "  said #{File.read(log.path).scan("no open files left").length} time"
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

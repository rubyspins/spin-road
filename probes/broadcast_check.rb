# Runs probes/broadcast.rb with two workers and a jobs process. One HTTP request
# broadcasts and every socket hears it; then the jobs process (always another process)
# broadcasts and every socket hears that too. Which worker accepts a socket is up to the
# kernel, so the check does not depend on it. A ticking socket counts to three and stops.
require "socket"
require "timeout"

port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
trigger = File.expand_path("build/broadcast-trigger-#{Process.pid}")
File.delete(trigger) if File.exist?(trigger)
pid = Process.spawn({ "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "2", "TRIGGER" => trigger },
                    *ARGV, out: File::NULL)
sockets = []

def connect(port)
  Timeout.timeout(5) do
    loop do
      begin
        break TCPSocket.new("127.0.0.1", port)
      rescue Errno::ECONNREFUSED
        sleep 0.025
      end
    end
  end
end

def upgrade(sock, path)
  sock.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" \
             "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" \
             "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
  status = sock.gets
  nil while (line = sock.gets) && line != "\r\n"
  raise "no upgrade: #{status.inspect}" unless status.start_with?("HTTP/1.1 101")
end

def text(sock)
  opcode, length = sock.read(2).unpack("CC")
  length = sock.read(2).unpack1("n") if length == 126
  length = sock.read(8).unpack1("Q>") if length == 127
  payload = sock.read(length)
  opcode == 129 ? payload : text(sock)
end

def send_text(sock, payload)
  mask = "road"
  bytes = payload.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i & 3) }
  sock.write([129, 128 | payload.bytesize].pack("CC") + mask + bytes.pack("C*"))
end

def http(port, line)
  s = TCPSocket.new("127.0.0.1", port)
  s.write("#{line} HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  s.read.split("\r\n\r\n", 2).last
ensure
  s&.close
end

begin
  Timeout.timeout(20) do
    8.times do
      sock = connect(port)
      upgrade(sock, "/room")
      text(sock) # "worker <pid>"
      sockets << sock
    end
    puts "#{sockets.size} sockets open"
    reached = http(port, "POST /say?text=hello")
    puts "broadcast answered #{reached =~ /"reached_here":\d+/ ? "with a count" : reached}"
    heard = sockets.count { |sock| text(sock) == "hello" }
    puts "#{heard == sockets.size ? "every" : "only #{heard} of"} socket heard it"
    File.write(trigger, "")
    heard = sockets.count { |sock| text(sock) == "from the jobs process" }
    puts "from the jobs process: #{heard == sockets.size ? "every" : "only #{heard} of"} socket heard it"
    large = ("jobs:" + "雪x" * 5000).b
    heard = sockets.count { |sock| text(sock) == large }
    puts "20 KB from the jobs process: #{heard == sockets.size ? "every" : "only #{heard} of"} socket heard it whole"
    [2400, 60_000].each do |size|
      http(port, "POST /say_large?size=#{size}")
      heard = sockets.count { |sock| 2.times.all? { |i| text(sock) == "#{i}:#{"雪x" * (size / 4)}".b } }
      puts "two of #{size} bytes: #{heard == sockets.size ? "every" : "only #{heard} of"} socket heard both, whole and in order"
    end
    puts http(port, "GET /too_big")

    hook = connect(port)
    upgrade(hook, "/hook")
    raise "no hook ready" unless text(hook) == "hook-ready"
    http(port, "POST /say_hook?text=boom")
    m1 = text(hook)
    m2 = text(hook)
    raise "unexpected hook frames: #{m1.inspect} / #{m2[0, 12].inspect} (#{m2.bytesize})" unless m1 == "a:boom" && m2.start_with?("b:boom:") && m2.bytesize > 2100
    send_text(hook, "drop-a")
    raise "no drop ack" unless text(hook) == "dropped-a"
    http(port, "POST /say_hook?text=next")
    m3 = text(hook)
    raise "unexpected after drop-a: #{m3[0, 12].inspect}" unless m3.start_with?("b:next:") && m3.bytesize > 2100
    puts "broadcast hook delivered large rendered frame, survived error, and dropped one handle"
    hook.close

    ticker = connect(port)
    upgrade(ticker, "/ticks")
    3.times { puts text(ticker) }
    quiet = IO.select([ticker], nil, nil, 0.5).nil?
    puts quiet ? "ticks stopped" : "ticks kept going"
    ticker.close
  end
ensure
  sockets.each(&:close)
  Process.kill("TERM", pid)
  Process.wait(pid)
end

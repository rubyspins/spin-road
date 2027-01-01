# Drives probes/closed_connections.rb on CRuby or as a native binary: a connection closed
# by the app must be hung up at once, after its last frames, whichever thread closed it.
#
# The once-a-second idle sweep also finds closed connections, half a second late on
# average. So each case runs ROUNDS times and the hang-ups must take far less in total.
require "socket"
require "timeout"

ROUNDS = 6
PROMPT = ROUNDS * 0.25
PORT = [0]
KINDS = %w[ws sse].freeze

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def connect(receive_buffer = nil)
  Timeout.timeout(15) do
    sock = Socket.new(:INET, :STREAM)
    sock.setsockopt(:SOCKET, :RCVBUF, receive_buffer) if receive_buffer # before the handshake, which offers it
    sock.connect(Addrinfo.tcp("127.0.0.1", PORT[0]))
    sock
  rescue Errno::ECONNREFUSED
    sleep 0.025
    retry
  end
end

def head(sock)
  lines = []
  while (line = sock.gets("\r\n")) && line != "\r\n"
    lines << line.chomp
  end
  lines
end

def get(path)
  sock = connect
  sock.write("GET #{path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  head(sock)
  sock.read
ensure
  sock&.close
end

def receive_frame(sock)
  start = sock.read(2)
  return nil if start.nil?

  opcode, length = start.unpack("CC")
  length = sock.read(2).unpack1("n") if length == 126
  length = sock.read(8).unpack1("Q>") if length == 127
  [opcode & 15, sock.read(length)]
end

def send_text(sock, text)
  mask = "road"
  bytes = text.bytes.each_with_index.map { |byte, i| byte ^ mask.getbyte(i & 3) }
  sock.write([129, 128 | text.bytesize].pack("CC") + mask + bytes.pack("C*"))
end

def open_ws(name, receive_buffer = nil)
  sock = connect(receive_buffer)
  sock.write("GET /ws/#{name} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
             "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
  raise "no upgrade" unless head(sock).first.include?("101")
  raise "not ready" unless receive_frame(sock) == [1, "ready"]

  sock
end

def open_sse(name)
  sock = connect
  sock.write("GET /sse/#{name} HTTP/1.1\r\nHost: x\r\n\r\n")
  raise "no stream" unless head(sock).first.include?("200")
  raise "not ready" unless receive_event(sock) == "ready"

  sock
end

# An event's data, "" for the final chunk or nil at the end of the connection.
def receive_event(sock)
  line = sock.gets("\r\n")
  return nil if line.nil?

  data = sock.read(line.to_i(16) + 2)
  data.bytesize == 2 ? "" : data[/\Adata: (.*)\n\n\r\n\z/m, 1]
end

def open_stream(kind, name) = kind == "sse" ? open_sse(name) : open_ws(name)

# The next frame or event as text, long ones by their size, or nil once the server hangs up.
def receive_text(sock, kind)
  if kind == "sse"
    data = receive_event(sock)
    return "close" if data == ""
  else
    opcode, data = receive_frame(sock)
    return "close" if opcode == 8
  end
  data && data.bytesize > 100 ? "#{data.bytesize} bytes" : data
end

# What arrives until the server hangs up.
def rest(sock, kind)
  got = []
  while (text = receive_text(sock, kind))
    got << text
  end
  got.empty? ? "nothing" : got.join(", ")
rescue Errno::ECONNRESET
  (got + ["reset"]).join(", ")
end

# closed ran exactly once: it follows the hang-up, so give it a moment to be counted.
def closed_count(name)
  40.times do
    return get("/closed/#{name}") unless get("/closed/#{name}") == "0"

    sleep 0.025
  end
  "0"
end

# Opens a connection, has it closed by the block, and reports what came before the hang-up.
def closes(label, name, kind = "ws")
  took = 0.0
  seen = Array.new(ROUNDS) do |round|
    id = "#{name}#{round}"
    sock = open_stream(kind, id)
    yield id, sock
    began = now
    got = rest(sock, kind)
    took += now - began
    sock.close
    "#{got}; closed #{closed_count(id)}"
  end
  slow = took > PROMPT ? " LATE (#{took.round(2)} s)" : ""
  puts "  #{label}: #{seen.uniq.join(" | ")}#{slow}"
end

# Road is done with the connection, and its system still has most of the message to send. What
# the client says then must not answer it with a reset, which would drop the rest.
def still_talking
  sock = open_ws("medium", 4096)
  get("/close_ws_medium/medium")
  3.times do
    send_text(sock, "more")
    sleep 0.1
  end
  puts "  ws to a client that still talks: #{rest(sock, "ws")}; closed #{closed_count("medium")}"
  sock.close
rescue Errno::EPIPE, Errno::ECONNRESET
  puts "  ws to a client that still talks: reset while it talked"
end

# The descriptor of a connection that left goes to the next one. A late close of the old
# connection must leave the new one alone.
def reused(kind)
  old = open_stream(kind, "old_#{kind}")
  old.close
  closed_count("old_#{kind}")
  fresh = open_ws("new_#{kind}")
  get("/close_#{kind}/old_#{kind}")
  sleep 0.1
  send_text(fresh, "still here")
  frame = fresh.wait_readable(3) ? receive_frame(fresh) : "no answer"
  puts "  #{kind} descriptor reused: #{frame.inspect}, closed #{get("/closed/old_#{kind}")} and #{get("/closed/new_#{kind}")}"
  fresh.close
end

[0, 4].each do |threads|
  PORT[0] = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
  env = { "PORT" => PORT[0].to_s, "BIND" => "127.0.0.1", "WORKERS" => "1", "THREADS" => threads.to_s, "IDLE_TIMEOUT" => "30" }
  pid = Process.spawn(env, *ARGV, out: File::NULL, err: File::NULL)
  begin
    Timeout.timeout(50) do
      puts "THREADS=#{threads}"
      bystander = open_ws("bystander")
      closes("ws by the client's message", "msg_") { |_, sock| send_text(sock, "close") }
      closes("ws while opening", "open_") { |_, _| nil }
      closes("ws in a tick", "tick_") { |_, _| nil }
      closes("ws by a request", "req_") { |id, _| get("/close_ws/#{id}") }
      closes("ws twice", "twice_") { |id, _| get("/close_ws_twice/#{id}") }
      closes("sse while opening", "open_s", "sse") { |_, _| nil }
      closes("sse failing to open", "raise_s", "sse") { |_, _| nil }
      closes("sse failing in a tick", "tick_s", "sse") { |_, _| nil }
      closes("sse by a request", "req_s", "sse") { |id, _| get("/close_sse/#{id}") }
      closes("sse twice", "twice_s", "sse") { |id, _| get("/close_sse_twice/#{id}") }
      if threads > 0
        closes("ws by the app's thread", "later_") { |id, _| get("/close_ws_later/#{id}") }
        closes("sse by the app's thread", "later_s", "sse") { |id, _| get("/close_sse_later/#{id}") }
        closes("ws by many threads", "race_") { |id, _| get("/close_ws_race/#{id}") }
        closes("sse by many threads", "race_s", "sse") { |id, _| get("/close_sse_race/#{id}") }
      end
      still_talking
      reused("ws")
      reused("sse")
      send_text(bystander, "hello")
      puts "  bystander: #{receive_frame(bystander).inspect}, closed #{get("/closed/bystander")}"
      # Read only after the sweep has passed: it must not cut off what is still queued.
      big = KINDS.map do |kind|
        sock = open_stream(kind, "big_#{kind}")
        get("/close_#{kind}_big/big_#{kind}")
        [kind, sock]
      end
      send_text(big[0][1], "more") # nor may what the client still says
      sleep 2.2
      big.each do |kind, sock|
        puts "  #{kind} with frames queued: #{rest(sock, kind)}; closed #{closed_count("big_#{kind}")}"
      end
    end
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end
end

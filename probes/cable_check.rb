# Runs probes/cable.rb on CRuby or natively and checks Action Cable protocol parity.
require "json"
require "socket"
require "timeout"

port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
pid = Process.spawn({ "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1" }, *ARGV, out: File::NULL)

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

def handshake(port, path, origin: nil, protocol: "actioncable-v1-json, actioncable-unsupported")
  sock = connect(port)
  req = +"GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" \
         "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" \
         "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
  req << "Origin: #{origin}\r\n" if origin
  req << "Sec-WebSocket-Protocol: #{protocol}\r\n" if protocol
  sock.write(req + "\r\n")
  headers = []
  while (line = sock.gets) && line != "\r\n"
    headers << line.chomp
  end
  [sock, headers]
end

def read_frame(sock)
  head = sock.read(2)
  return nil if head.nil? || head.bytesize < 2

  opcode, length = head.unpack("CC")
  length = sock.read(2).unpack1("n") if length == 126
  [opcode & 15, sock.read(length)]
end

def next_json(sock, skip_ping: true)
  loop do
    frame = read_frame(sock)
    raise "unexpected eof" if frame.nil?

    opcode, payload = frame
    return [:close, payload.unpack1("n")] if opcode == 8
    next unless opcode == 1

    msg = JSON.parse(payload)
    next if skip_ping && msg["type"] == "ping"

    return [:text, msg]
  end
end

def send_text(sock, payload)
  mask = "road"
  len = payload.bytesize
  header = len < 126 ? [129, 128 | len].pack("CC") : [129, 254, len].pack("CCn")
  bytes = payload.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i & 3) }
  sock.write(header + mask + bytes.pack("C*"))
end

def send_close(sock, code = 1000)
  mask = "road"
  payload = [code].pack("n")
  bytes = payload.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i & 3) }
  sock.write([136, 128 | 2].pack("CC") + mask + bytes.pack("C*"))
end

def http(port, line)
  s = TCPSocket.new("127.0.0.1", port)
  s.write("#{line} HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
  s.read.split("\r\n\r\n", 2).last
ensure
  s&.close
end

begin
  Timeout.timeout(15) do
    # 1. Origin enforcement (String and Array) and protocol negotiation.
    s, hdrs = handshake(port, "/cable?token=t1", origin: "http://evil.example")
    puts "bad origin: #{hdrs.first}"
    s.close

    s, hdrs = handshake(port, "/cable-multi", origin: "http://evil.example")
    puts "bad array origin: #{hdrs.first}"
    s.close

    s, hdrs = handshake(port, "/cable-multi", origin: "http://b.example")
    proto = hdrs.find { |h| h.start_with?("sec-websocket-protocol:") }
    puts "array origin ok: #{hdrs.first} #{proto}"
    raise "expected welcome" unless next_json(s) == [:text, { "type" => "welcome" }]
    hb = JSON.generate({ "channel" => "HeartbeatChannel" })
    send_text(s, JSON.generate({ "command" => "subscribe", "identifier" => hb }))
    puts "default cable confirm: #{next_json(s).last["type"]}"
    send_close(s)
    read_frame(s)
    s.close

    # 2. Welcome, ping, subscribe, duplicate confirm, reject, perform, deliver, deliver_json.
    s, hdrs = handshake(port, "/cable?token=t1", origin: "http://good.example")
    proto = hdrs.find { |h| h.start_with?("sec-websocket-protocol:") }
    puts "good origin: #{hdrs.first} #{proto}"
    puts "welcome: #{next_json(s, skip_ping: false).last["type"]}"

    kind, ping = next_json(s, skip_ping: false)
    puts "ping: #{kind == :text && ping["type"] == "ping" && ping["message"].is_a?(Integer)}"

    room_id = JSON.generate({ "channel" => "RoomChannel", "room_id" => 7 })
    send_text(s, JSON.generate({ "command" => "subscribe", "identifier" => room_id }))
    puts "room sub: #{next_json(s).last["type"]}"

    # Repeated subscribe confirms again without duplicating delivery.
    send_text(s, JSON.generate({ "command" => "subscribe", "identifier" => room_id }))
    puts "repeat sub: #{next_json(s).last["type"]}"

    # Perform actions: echo (uses subscription.identifier + deliver) and say (broadcast).
    send_text(s, JSON.generate({ "command" => "message", "identifier" => room_id, "data" => JSON.generate({ "action" => "echo", "text" => "hi" }) }))
    puts "echo: #{JSON.generate(next_json(s).last["message"])}"

    send_text(s, JSON.generate({ "command" => "message", "identifier" => room_id, "data" => JSON.generate({ "action" => "say", "text" => "hello" }) }))
    puts "broadcast: #{next_json(s).last["message"].inspect}"

    # Unknown identifier / non-Hash data / unknown command keep socket alive.
    send_text(s, JSON.generate({ "command" => "message", "identifier" => "unknown", "data" => "{}" }))
    send_text(s, JSON.generate({ "command" => "message", "identifier" => room_id, "data" => "[]" }))
    send_text(s, JSON.generate({ "command" => 4, "identifier" => nil }))

    # JsonChannel uses deliver_json.
    json_id = JSON.generate({ "channel" => "JsonChannel" })
    send_text(s, JSON.generate({ "command" => "subscribe", "identifier" => json_id }))
    puts "json sub: #{next_json(s).last["type"]}"
    http(port, "POST /broadcast?ch=json&msg=%7B%22n%22%3A42%7D")
    puts "deliver_json: #{JSON.generate(next_json(s).last["message"])}"

    # Listeners with one identifier share a frame, one with another identifier doesn't, and an
    # app that changes a String it sent before sends what is in it now.
    twin, = handshake(port, "/cable?token=t1", origin: "http://good.example")
    other, = handshake(port, "/cable?token=t1", origin: "http://good.example")
    other_id = JSON.generate({ "channel" => "JsonChannel", "tab" => 2 })
    { twin => json_id, other => other_id }.each do |sock, id|
      next_json(sock)
      send_text(sock, JSON.generate({ "command" => "subscribe", "identifier" => id }))
      raise "expected confirm" unless next_json(sock).last["type"] == "confirm_subscription"
    end
    http(port, "POST /broadcast?ch=json&msg=7")
    got = [s, twin, other].map { |sock| Array.new(3) { next_json(sock).last } }
    puts "shared frames: #{got.map { |frames| frames.map { |frame| frame["message"] } }.inspect}"
    puts "own identifiers: #{got.map { |frames| frames.map { |frame| frame["identifier"] }.uniq } == [[json_id], [json_id], [other_id]]}"
    [twin, other].each(&:close)

    # Bad identifiers are rejected without closing the socket.
    ["[]", "7", "{}", '{"channel":"NoChannel"}', '{"channel":"RoomChannel","room_id":0}'].each do |bad|
      send_text(s, JSON.generate({ "command" => "subscribe", "identifier" => bad }))
      res = next_json(s).last
      raise "expected reject for #{bad}: #{res.inspect}" unless res["type"] == "reject_subscription" && res["identifier"] == bad
    end
    puts "bad identifiers rejected"

    # Server-side reject drops subscription and notifies client while keeping socket open.
    http(port, "POST /broadcast?ch=control&msg=kick:7")
    res = next_json(s).last
    puts "kicked: #{res["type"]} #{res["identifier"] == room_id}"

    # Unsubscribe drops JsonChannel.
    send_text(s, JSON.generate({ "command" => "unsubscribe", "identifier" => json_id }))

    # Subscribe to HeartbeatChannel to prove socket is still open, then close to trigger unsubscribed.
    send_text(s, JSON.generate({ "command" => "subscribe", "identifier" => hb }))
    puts "still open: #{next_json(s).last["type"]}"
    send_close(s)
    read_frame(s)
    s.close

    # Wait briefly for closed callback to run.
    sleep 0.05
    puts "unsubscribed: #{http(port, "GET /left")}"

    # 3. Subscription cap of 32.
    s, = handshake(port, "/cable-open")
    raise "expected welcome" unless next_json(s) == [:text, { "type" => "welcome" }]
    32.times do |i|
      id = JSON.generate({ "channel" => "HeartbeatChannel", "i" => i })
      send_text(s, JSON.generate({ "command" => "subscribe", "identifier" => id }))
      raise "expected confirm #{i}" unless next_json(s).last["type"] == "confirm_subscription"
    end
    over = JSON.generate({ "channel" => "HeartbeatChannel", "i" => 32 })
    send_text(s, JSON.generate({ "command" => "subscribe", "identifier" => over }))
    puts "over 32: #{next_json(s).last["type"]}"
    send_close(s)
    read_frame(s)
    s.close

    # 4. Damaged commands close with 1003 or 1009.
    [["nonsense", 1003], ["[1]", 1003], ["x" * 17_000, 1009]].each do |bad, code|
      s, = handshake(port, "/cable-open")
      raise "expected welcome" unless next_json(s) == [:text, { "type" => "welcome" }]
      send_text(s, bad)
      got = next_json(s)
      raise "expected close #{code}, got #{got.inspect}" unless got == [:close, code]
      s.close
    end
    puts "damaged commands closed with 1003/1009"

    # 5. Disconnect: remote (reconnect: true) and unauthorized via tick (reconnect: false).
    s, = handshake(port, "/cable?token=t2")
    raise "expected welcome" unless next_json(s) == [:text, { "type" => "welcome" }]
    http(port, "POST /broadcast?ch=control&msg=reset:t2")
    frame = next_json(s).last
    close = next_json(s)
    puts "remote disconnect: #{frame["type"]} reason=#{frame["reason"]} reconnect=#{frame["reconnect"]} code=#{close.last}"
    s.close

    s, = handshake(port, "/cable?token=t3")
    raise "expected welcome" unless next_json(s) == [:text, { "type" => "welcome" }]
    http(port, "POST /broadcast?ch=control&msg=revoke:t3")
    frame = next_json(s).last
    close = next_json(s)
    puts "tick disconnect: #{frame["type"]} reason=#{frame["reason"]} reconnect=#{frame["reconnect"]} code=#{close.last}"
    s.close
  end
ensure
  Process.kill("TERM", pid)
  Process.wait(pid)
end

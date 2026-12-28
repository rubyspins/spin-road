# CRuby only: websocket(handler) under Rack. With rack.hijack (as Puma offers) Road takes
# the socket, writes the 101 and runs the connection on a thread: frames, ping, ticks and
# Road.broadcast work as under Road::Server, within this process. Without rack.hijack the
# route answers 501 instead of a 101 that leads nowhere. The "client" here is the other
# end of a socketpair. Run: ruby probes/rack/websocket.rb
require "socket"
require "timeout"
require_relative "../../lib/road"
require_relative "../../lib/road/websocket"

CLOSED = Queue.new # the handler runs on the connection's thread

class Echo
  def opened(socket)
    socket.subscribe("news")
    socket.send_text("opened")
  end

  def received(socket, data) = socket.send_text("echo #{data}")
  def closed(_socket) = CLOSED << true
  def tick(_socket) = nil
end

class Ticker
  def initialize = @n = 0
  def opened(socket) = socket.every(0.1)
  def received(_socket, _data) = nil
  def closed(_socket) = nil

  def tick(socket)
    @n += 1
    socket.send_text("tick #{@n}")
    socket.every(0) if @n == 2
  end
end

class ProtoEcho
  def opened(socket) = socket.send_text("proto=#{socket.protocol || "none"}")
  def received(_socket, _data) = nil
  def closed(_socket) = nil
  def tick(_socket) = nil
end

class HookEcho
  def opened(socket)
    @first = socket.subscribe("custom") { |m| socket.send_text("one:#{m}") }
    socket.subscribe("custom") { |m| raise "rack hook boom #{m}" if m == "boom" }
    socket.subscribe("custom") { |m| socket.send_text("two:#{m}") }
    socket.send_text("hook-opened")
  end

  def received(socket, data)
    return unless data == "drop-one" && @first

    socket.unsubscribe(@first)
    @first = nil
    socket.send_text("dropped-one")
  end

  def closed(_socket) = nil
  def tick(_socket) = nil
end

class RackSockets < Road
  get "/echo" do
    set_cookie "channel", "news"
    set_cookie "view", "live"
    websocket(Echo.new)
  end
  get("/ticks") { websocket(Ticker.new) }
  get("/cable") { websocket(ProtoEcho.new, protocols: ["actioncable-v1-json"]) }
  get("/hook") { websocket(HookEcho.new) }
end

def env_for(path, hijack, protocol = nil)
  env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "QUERY_STRING" => "",
         "HTTP_UPGRADE" => "websocket", "HTTP_CONNECTION" => "Upgrade",
         "HTTP_SEC_WEBSOCKET_VERSION" => "13", "HTTP_SEC_WEBSOCKET_KEY" => "dGhlIHNhbXBsZSBub25jZQ==" }
  env["HTTP_SEC_WEBSOCKET_PROTOCOL"] = protocol if protocol
  env["rack.hijack"] = hijack if hijack
  env
end

def frame(opcode, payload)
  mask = "road"
  bytes = payload.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i & 3) }
  [128 | opcode, 128 | payload.bytesize].pack("CC") + mask + bytes.pack("C*")
end

def read_frame(io)
  opcode, length = io.read(2).unpack("CC")
  [opcode & 15, io.read(length)]
end

def upgrade(path, protocol = nil)
  client, server = UNIXSocket.pair
  status, = RackSockets.call(env_for(path, -> { server }, protocol))
  head = +""
  head << client.readpartial(1) until head.end_with?("\r\n\r\n")
  raise "upgrade cookies missing" if (path == "/echo") && !(head.scan(/^set-cookie: (\w+=\w+);/).flatten == %w[channel=news view=live])

  proto_hdr = head.lines.find { |l| l.start_with?("sec-websocket-protocol:") }&.strip
  [client, status, head.lines.first.strip, head.include?("sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="), proto_hdr]
end

Timeout.timeout(10) do
  status, headers, body = RackSockets.call(env_for("/echo", nil))
  puts "no rack.hijack: #{status} #{headers["content-type"]} #{body.join.strip[0, 40]}..."

  client, status, line, accept = upgrade("/echo")
  puts "rack status #{status}; client sees #{line}, accept header #{accept}"
  puts "first frame: #{read_frame(client).inspect}"
  client.write(frame(1, "hi"))
  puts "echo: #{read_frame(client).inspect}"
  client.write(frame(9, "p"))
  puts "ping answered: #{read_frame(client).inspect}"
  puts "broadcast reached #{Road.broadcast("news", "extra")} socket(s)"
  puts "broadcast frame: #{read_frame(client).inspect}"
  client.write(frame(8, [1000].pack("n")))
  puts "close echoed: #{read_frame(client).inspect}"
  puts "handler closed: #{CLOSED.pop}"
  puts "after close, broadcast reaches #{Road.broadcast("news", "gone")}"

  ticker, = upgrade("/ticks")
  2.times { puts "ticker: #{read_frame(ticker).inspect}" }
  puts IO.select([ticker], nil, nil, 0.4).nil? ? "ticks stopped" : "ticks kept going"

  [
    ["both", "actioncable-v1-json, actioncable-unsupported"],
    ["unsupported", "actioncable-unsupported"],
    ["none", nil]
  ].each do |label, offered|
    sock, _, line, _, proto_hdr = upgrade("/cable", offered)
    frame_out = read_frame(sock)
    sock.write(frame(8, [1000].pack("n")))
    read_frame(sock)
    sock.close
    puts "subprotocol #{label}: #{line} hdr=#{proto_hdr || "none"} frame=#{frame_out.inspect}"
  end

  hook, = upgrade("/hook")
  puts "hook open: #{read_frame(hook).inspect}"
  Road.broadcast("custom", "boom")
  puts "hook frames: #{read_frame(hook).inspect} #{read_frame(hook).inspect}"
  hook.write(frame(1, "drop-one"))
  puts "hook drop: #{read_frame(hook).inspect}"
  Road.broadcast("custom", "after")
  puts "hook after drop: #{read_frame(hook).inspect}"
  hook.write(frame(8, [1000].pack("n")))
  read_frame(hook)
  hook.close
  sleep 0.05
  puts "hook after close reaches #{Road.broadcast("custom", "gone")}"
end

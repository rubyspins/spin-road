# CRuby only: road/cable over Rack (rack.hijack). Run: ruby probes/rack/cable.rb
require "json"
require "socket"
require "timeout"
require_relative "../../lib/road"
require_relative "../../lib/road/cable"

class RackCable < Road::Cable::Connection
  def initialize
    super(ping_seconds: 0.1)
  end

  private

  def subscribed(identifier, params)
    return nil unless params["channel"] == "ChatChannel"

    handle = socket.subscribe("rack-chat") { |msg| deliver(identifier, msg) }
    Road::Cable::Subscription.new("ChatChannel", handle)
  end
end

class RackCableApp < Road
  get("/cable") { cable(RackCable.new, origin: "http://good.example") }
end

def env_for(origin: nil, hijack: nil)
  env = {
    "REQUEST_METHOD" => "GET", "PATH_INFO" => "/cable", "QUERY_STRING" => "",
    "HTTP_UPGRADE" => "websocket", "HTTP_CONNECTION" => "Upgrade",
    "HTTP_SEC_WEBSOCKET_VERSION" => "13", "HTTP_SEC_WEBSOCKET_KEY" => "dGhlIHNhbXBsZSBub25jZQ==",
    "HTTP_SEC_WEBSOCKET_PROTOCOL" => "actioncable-v1-json, actioncable-unsupported"
  }
  env["HTTP_ORIGIN"] = origin if origin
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
  length = io.read(2).unpack1("n") if length == 126
  [opcode & 15, io.read(length)]
end

def next_json(io)
  loop do
    opcode, payload = read_frame(io)
    next unless opcode == 1

    msg = JSON.parse(payload)
    next if msg["type"] == "ping"

    return msg
  end
end

Timeout.timeout(10) do
  status, = RackCableApp.call(env_for(origin: "http://evil.example"))
  puts "bad origin: #{status}"

  client, server = UNIXSocket.pair
  status, = RackCableApp.call(env_for(origin: "http://good.example", hijack: -> { server }))
  head = +""
  head << client.readpartial(1) until head.end_with?("\r\n\r\n")
  proto = head.lines.find { |l| l.start_with?("sec-websocket-protocol:") }&.strip
  puts "rack upgrade: #{status} #{head.lines.first.strip} #{proto}"
  puts "welcome: #{next_json(client)["type"]}"

  id = JSON.generate({ "channel" => "ChatChannel" })
  client.write(frame(1, JSON.generate({ "command" => "subscribe", "identifier" => id })))
  puts "confirm: #{next_json(client)["type"]}"

  Road.broadcast("rack-chat", "hello from rack")
  puts "message: #{next_json(client)["message"]}"

  client.write(frame(8, [1000].pack("n")))
  read_frame(client)
  client.close
  sleep 0.05
  puts "after close reaches #{Road.broadcast("rack-chat", "gone")}"
end

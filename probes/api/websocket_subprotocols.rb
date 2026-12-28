# Parity probe for WebSocket subprotocol negotiation: server preference order,
# whole case-sensitive token matching, RFC accept-without-header on no match,
# invalid HTTP token refusal, and Connection#protocol exposure.
require_relative "../../lib/road"
require_relative "../../lib/road/websocket"

class DummySocket
  def opened(_socket) = nil
  def received(_socket, _data) = nil
  def closed(_socket) = nil
end

class SubprotoApp < Road
  error do |e|
    status 500
    text "#{e.class}: #{e.message}"
  end

  get("/cable") { websocket(DummySocket.new, protocols: ["actioncable-v1-json"]) }
  get("/multi") { websocket(DummySocket.new, protocols: %w[v2 actioncable-v1-json]) }
  get("/bad-space") { websocket(DummySocket.new, protocols: ["bad proto"]) }
  get("/bad-comma") { websocket(DummySocket.new, protocols: ["a,b"]) }
  get("/bad-crlf") { websocket(DummySocket.new, protocols: ["a\r\nb"]) }
  get("/bad-empty") { websocket(DummySocket.new, protocols: [""]) }
  get("/bad-slash") { websocket(DummySocket.new, protocols: ["a/b"]) }
end

BASE_HEAD = "upgrade: websocket\r\nconnection: Upgrade\r\nsec-websocket-version: 13\r\n" \
            "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n"

def check_upgrade(label, path, offered = nil)
  head = offered ? "#{BASE_HEAD}sec-websocket-protocol: #{offered}\r\n" : BASE_HEAD
  raw = SubprotoApp.serve("GET", path, "", head, "", +"")
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  proto_hdr = lines.find { |l| l.start_with?("sec-websocket-protocol:") } || "none"
  chosen = SubprotoApp.handler.upgrade_protocol
  body = raw[sep + 4, raw.bytesize - sep - 4]
  puts "#{label}: #{lines[0]} | hdr=#{proto_hdr} | chosen=#{chosen.inspect}#{" | #{body}" unless body.empty?}"
end

# 1. Both offered, only unsupported, and none.
check_upgrade("both offered", "/cable", "actioncable-v1-json, actioncable-unsupported")
check_upgrade("unsupported only", "/cable", "actioncable-unsupported")
check_upgrade("none offered", "/cable", nil)

# 2. Server preference order wins over client order.
check_upgrade("server order wins", "/multi", "actioncable-v1-json, v2")
check_upgrade("second server proto", "/multi", "actioncable-v1-json, other")

# 3. Case-sensitive and whole-token matching.
check_upgrade("wrong case", "/cable", "ActionCable-V1-JSON")
check_upgrade("substring not token", "/cable", "actioncable-v1-json-v2, x-actioncable-v1-json")

# 4. Invalid HTTP tokens refused when the route runs.
check_upgrade("invalid space", "/bad-space")
check_upgrade("invalid comma", "/bad-comma")
check_upgrade("invalid crlf", "/bad-crlf")
check_upgrade("invalid empty", "/bad-empty")
check_upgrade("invalid slash", "/bad-slash")

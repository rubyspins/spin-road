require "socket"
require "timeout"

port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
pid = Process.spawn({ "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1" }, *ARGV, out: File::NULL)
begin
  sock = Timeout.timeout(5) do
    loop do
      break TCPSocket.new("127.0.0.1", port)
    rescue Errno::ECONNREFUSED
      sleep 0.025
    end
  end

  Timeout.timeout(4) do
    sock.write("GET /echo HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" \
               "Connection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\n" \
               "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
    response = []
    while (line = sock.gets) && line != "\r\n"
      response << line.chomp
    end
    raise response.inspect unless response.include?("HTTP/1.1 101 Switching Protocols") &&
                                  response.include?("sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") &&
                                  response.none? { |header| header.start_with?("content-length:") }

    def receive_frame(sock)
      opcode, length = sock.read(2).unpack("CC")
      length = sock.read(2).unpack1("n") if length == 126
      [opcode, sock.read(length)]
    end

    def send_frame(sock, opcode, payload)
      mask = "road"
      length = payload.bytesize
      header = length < 126 ? [opcode, 128 | length].pack("CC") : [opcode, 254, length].pack("CCn")
      bytes = payload.bytes.each_with_index.map { |byte, index| byte ^ mask.getbyte(index & 3) }
      sock.write(header + mask + bytes.pack("C*"))
    end

    raise "missing open callback" unless receive_frame(sock) == [129, "opened"]

    send_frame(sock, 2, "\0" * 127)
    send_frame(sock, 137, "ping")
    raise "no pong" unless receive_frame(sock) == [138, "ping"]

    send_frame(sock, 128, "\xFF".b)
    raise "fragmented echo did not preserve bytes" unless receive_frame(sock) == [130, "\0" * 127 + "\xFF".b]

    send_frame(sock, 136, [1000].pack("n"))
    raise "no close handshake" unless receive_frame(sock) == [136, [1000].pack("n")] && sock.read(1).nil?

    # Subprotocol negotiation: both offered, unsupported only, and none.
    [
      ["actioncable-v1-json, actioncable-unsupported", "sec-websocket-protocol: actioncable-v1-json", "proto=actioncable-v1-json"],
      ["actioncable-unsupported", nil, "proto=none"],
      [nil, nil, "proto=none"]
    ].each do |offered, expected_hdr, expected_frame|
      s2 = TCPSocket.new("127.0.0.1", port)
      begin
        req_lines = "GET /cable HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" \
                    "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" \
                    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        req_lines += "Sec-WebSocket-Protocol: #{offered}\r\n" if offered
        s2.write(req_lines + "\r\n")
        hdrs = []
        while (line = s2.gets) && line != "\r\n"
          hdrs << line.chomp
        end
        raise "expected 101: #{hdrs.inspect}" unless hdrs.include?("HTTP/1.1 101 Switching Protocols")

        if expected_hdr
          raise "missing #{expected_hdr}: #{hdrs.inspect}" unless hdrs.include?(expected_hdr)
        elsif hdrs.any? { |h| h.start_with?("sec-websocket-protocol:") }
          raise "unexpected protocol header: #{hdrs.inspect}"
        end
        got = receive_frame(s2)
        raise "expected #{expected_frame.inspect}, got #{got.inspect}" unless got == [129, expected_frame]

        send_frame(s2, 136, [1000].pack("n"))
        receive_frame(s2)
      ensure
        s2.close
      end
    end
  end
  puts "WebSocket upgrade, subprotocols, masked fragments, ping and close match"
ensure
  sock&.close
  Process.kill("TERM", pid)
  Process.wait(pid)
end

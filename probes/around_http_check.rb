# Starts probes/around_http.rb (CRuby, or its native binary), sends requests one after
# another on fresh connections and prints status, the headers that matter and the body.
require "socket"
require "timeout"

port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
pid = Process.spawn({ "PORT" => port.to_s, "BIND" => "127.0.0.1", "WORKERS" => "1" }, *ARGV, out: File::NULL)

def request(port, path, head = "")
  sock = TCPSocket.new("127.0.0.1", port)
  sock.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n#{head}Connection: close\r\n\r\n")
  raw = sock.read
  sock.close
  head_text, body = raw.split("\r\n\r\n", 2)
  lines = head_text.split("\r\n")
  kept = lines.drop(1).select { |l| l.match?(/\A(x-wrapped|x-user|content-type):/i) }.map(&:downcase).sort
  "#{path}: #{lines[0]} [#{kept.join(" | ")}] #{body}"
end

begin
  Timeout.timeout(5) do
    loop do
      TCPSocket.new("127.0.0.1", port).close
      break
    rescue Errno::ECONNREFUSED
      sleep 0.025
    end
  end
  Timeout.timeout(10) do
    puts request(port, "/api/count", "x-token: secret\r\n")
    puts request(port, "/api/count") # denied: the count must not move
    puts request(port, "/api/count", "x-token: secret\r\n") # 2, and x-user from this request only
    puts request(port, "/open") # no x-user left over
    puts request(port, "/missing")
  end
ensure
  Process.kill("TERM", pid)
  Process.wait(pid)
end

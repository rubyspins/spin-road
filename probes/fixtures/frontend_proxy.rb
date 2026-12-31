# A small development frontend fixture with the same BACKEND_URL contract.
require "net/http"
require "socket"
require "uri"
host = "127.0.0.1"
port = 5173
args = ARGV.dup
until args.empty?
  a = args.shift
  host = args.shift if a == "--host"
  port = args.shift.to_i if a == "--port"
end
File.write(ENV["MOCK_FE_PID_FILE"], Process.pid.to_s) if ENV["MOCK_FE_PID_FILE"]
exit 42 if ENV["MOCK_FE_FAIL"] == "1"
backend = URI(ENV.fetch("BACKEND_URL"))
server = TCPServer.new(host, port)
%w[TERM INT].each { |signal| Signal.trap(signal) { server.close unless server.closed? } }
loop do
  sock = begin
    server.accept
  rescue IOError, Errno::EBADF
    break
  end
  req_line = sock.gets
  if req_line
    _, path = req_line.split(" ", 3)
    req_headers = {}
    while (line = sock.gets) && line != "\r\n"
      k, v = line.split(":", 2)
      req_headers[k.strip.downcase] = v.strip if v
    end
    if path == "/__crash"
      sock.write("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbye!")
      exit 9
    elsif path.start_with?("/items")
      http = Net::HTTP.new(backend.host, backend.port)
      req = Net::HTTP::Get.new(path)
      req["Cookie"] = req_headers["cookie"] if req_headers["cookie"]
      begin
        res = http.request(req)
      rescue SystemCallError, IOError
        sock.write("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        next
      end
      head = "HTTP/1.1 #{res.code} #{res.message}\r\n"
      res.each_header { |k, v| head << "#{k}: #{v}\r\n" unless k == "transfer-encoding" }
      head << "connection: close\r\n\r\n"
      sock.write(head + res.body.to_s)
    else
      body = "<html>frontend pid=#{Process.pid}</html>"
      sock.write("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
    end
  end
ensure
  sock&.close
end

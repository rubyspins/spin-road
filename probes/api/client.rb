# host and ip: the Host header without its port, and the client address behind proxies
# the way Rack's request.ip finds it.
require_relative "../../lib/road"
require_relative "support"

class ClientApp < Road
  get "/who" do
    text "host=#{host} ip=#{ip.inspect}"
  end
end

show(ClientApp, "no headers", "GET", "/who")
show(ClientApp, "host with port", "GET", "/who", "Host: api.example.com:5004")
show(ClientApp, "ipv6 host", "GET", "/who", "Host: [::1]:8080")
show(ClientApp, "nginx hop", "GET", "/who", "Host: a.test\r\nX-Forwarded-For: 203.0.113.7")
show(ClientApp, "client, then proxies", "GET", "/who", "X-Forwarded-For: 198.51.100.2, 10.0.0.5, 127.0.0.1")
show(ClientApp, "spoofed left entry", "GET", "/who", "X-Forwarded-For: 6.6.6.6, 198.51.100.9, 172.20.0.3")
show(ClientApp, "only proxies", "GET", "/who", "X-Forwarded-For: 192.168.1.4, 172.16.0.1")
show(ClientApp, "172.32 is public", "GET", "/who", "X-Forwarded-For: 172.32.0.1, 172.31.0.1")
show(ClientApp, "x-real-ip", "GET", "/who", "X-Real-IP:  203.0.113.50 ")
show(ClientApp, "ipv6 client", "GET", "/who", "X-Forwarded-For: 2001:db8::1, ::1, fd00::2")
_status, _headers, parts = ClientApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/who", "QUERY_STRING" => "",
                                           "SERVER_NAME" => "rack.test", "REMOTE_ADDR" => "192.0.2.1" })
puts "rack remote addr: #{parts.join}"
_status, _headers, parts = ClientApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/who", "QUERY_STRING" => "",
                                           "HTTP_HOST" => "games.example.com", "REMOTE_ADDR" => "127.0.0.1",
                                           "HTTP_X_FORWARDED_FOR" => "198.51.100.77" })
puts "rack behind proxy: #{parts.join}"

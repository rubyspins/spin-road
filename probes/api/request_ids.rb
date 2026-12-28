# Parity probe for opt-in request_ids: default off, injectable generator, 200/404/405/halt/500
# and double-error paths, request + error logs, nested dispatch restoration, trusted proxy
# policies (false, true, :private, allowlist), malformed inbound rejection, custom header,
# default generator fork isolation, and HTTP/1.1 keep-alive over Road::Server.
require "socket"
require_relative "../../lib/road"
require_relative "../../lib/road/server"

$stdout.sync = true
$stderr.sync = true

TICKS = [0.0]
SEQ = [0]

def next_tick
  TICKS[0] += 0.0015
  TICKS[0]
end

def next_seq(prefix)
  SEQ[0] += 1
  "#{prefix}-#{SEQ[0]}"
end

def extract_header(raw, name)
  sep = raw.index("\r\n\r\n")
  lines = raw[0, sep].split("\r\n")
  target = "#{name.downcase}:"
  lines.each_with_index do |line, i|
    next if i == 0
    return line[target.length, line.length - target.length].strip if line.downcase.start_with?(target)
  end
  nil
end

def extract_status_body(raw)
  sep = raw.index("\r\n\r\n")
  status = raw[0, raw.index("\r\n")]
  body = raw[sep + 4, raw.bytesize - sep - 4]
  [status, body]
end

class OffApp < Road
  log_requests { next_tick }
  get("/ok") { text "rid=#{request_id.inspect},req=#{req.request_id.inspect}" }
end

class GenApp < Road
  log_requests { next_tick }
  request_ids { next_seq("req") }

  get "/ok" do
    text "rid=#{request_id} same=#{request_id == req.request_id}"
  end

  get "/nested" do
    outer_before = request_id
    inner_raw = GenApp.serve("GET", "/ok", "", "", "", +"")
    inner_hdr = extract_header(inner_raw, "x-request-id")
    outer_after = request_id
    text "outer=#{outer_before}:#{outer_after} inner=#{inner_hdr}"
  end

  post "/halt" do
    halt 422, "halted:#{request_id}"
  end

  get "/boom" do
    raise ArgumentError, "boom"
  end

  get "/double" do
    raise ArgumentError, "first"
  end

  not_found do
    text "missing:#{request_id}"
  end

  error do |e|
    raise "second" if e.message == "first"

    text "err:#{request_id}"
  end
end

class ProxyApp < Road
  request_ids(trust_proxy: true) { next_seq("gen") }
  get("/id") { text request_id }
end

class PrivateProxyApp < Road
  request_ids(trust_proxy: :private) { next_seq("priv") }
  get("/id") { text request_id }
end

class AllowlistProxyApp < Road
  request_ids(trust_proxy: ["10.0.0.2", "::1"]) { next_seq("allow") }
  get("/id") { text request_id }
end

class CustomHeaderApp < Road
  request_ids(header: "X-Correlation-Id", trust_proxy: true) { next_seq("corr") }
  get("/id") { text request_id }
end

class DefaultGenApp < Road
  request_ids
  get("/id") { text request_id }
end

class KeepAliveApp < Road
  KA_SEQ = [0]
  request_ids do
    KA_SEQ[0] += 1
    "ka-#{KA_SEQ[0]}"
  end
  get("/ok") { text "ok:#{request_id}" }
  get("/boom") { raise ArgumentError, "ka-boom" }
  error { |_e| text "ka-err:#{request_id}" }
  not_found { text "ka-404:#{request_id}" }
end

def call_app(app, label, method, path, head = "", remote_addr = nil, header_name = "x-request-id")
  raw = app.serve(method, path, "", head, "", +"", nil, "HTTP/1.1", remote_addr)
  status, body = extract_status_body(raw)
  hdr = extract_header(raw, header_name)
  puts "#{label}: #{status} #{header_name}=#{hdr.inspect} body=#{body}"
end

# 1. Off by default
call_app(OffApp, "off GET /ok", "GET", "/ok")

# 2. Deterministic generator on 200, 404, 405, halt, 500, double 500, spoofed inbound, nested
call_app(GenApp, "gen 200", "GET", "/ok")
call_app(GenApp, "gen 404", "GET", "/nope")
call_app(GenApp, "gen 405", "DELETE", "/ok")
call_app(GenApp, "gen halt", "POST", "/halt")
call_app(GenApp, "gen 500", "GET", "/boom")
call_app(GenApp, "gen double-500", "GET", "/double")
call_app(GenApp, "gen ignores inbound when trust_proxy=false", "GET", "/ok", "X-Request-Id: spoofed-999\r\n")
call_app(GenApp, "gen nested restores outer", "GET", "/nested")

# 3. Trusted proxy policies and bounded validation
call_app(ProxyApp, "proxy valid inbound", "GET", "/id", "X-Request-Id: edge-abc_123:45.6\r\n")
call_app(ProxyApp, "proxy empty inbound", "GET", "/id", "X-Request-Id: \r\n")
call_app(ProxyApp, "proxy space inbound", "GET", "/id", "X-Request-Id: bad id\r\n")
call_app(ProxyApp, "proxy comma inbound", "GET", "/id", "X-Request-Id: a, b\r\n")
call_app(ProxyApp, "proxy slash inbound", "GET", "/id", "X-Request-Id: bad/id\r\n")
call_app(ProxyApp, "proxy oversized inbound", "GET", "/id", "X-Request-Id: #{"a" * 129}\r\n")
call_app(ProxyApp, "proxy max-len 128 valid", "GET", "/id", "X-Request-Id: #{"a" * 128}\r\n")
call_app(ProxyApp, "proxy missing inbound", "GET", "/id")

call_app(PrivateProxyApp, "private loopback accepts", "GET", "/id", "X-Request-Id: hop-1\r\n", "127.0.0.1")
call_app(PrivateProxyApp, "private rfc1918 accepts", "GET", "/id", "X-Request-Id: hop-2\r\n", "10.1.2.3")
call_app(PrivateProxyApp, "private public rejects", "GET", "/id", "X-Request-Id: hop-3\r\n", "203.0.113.5")
call_app(PrivateProxyApp, "private nil peer rejects", "GET", "/id", "X-Request-Id: hop-4\r\n", nil)

call_app(AllowlistProxyApp, "allowlist listed accepts", "GET", "/id", "X-Request-Id: allow-1\r\n", "10.0.0.2")
call_app(AllowlistProxyApp, "allowlist unlisted rejects", "GET", "/id", "X-Request-Id: allow-2\r\n", "127.0.0.1")

call_app(CustomHeaderApp, "custom header accepts", "GET", "/id", "X-Correlation-Id: corr-in-1\r\n", nil, "x-correlation-id")
call_app(CustomHeaderApp, "custom header generates", "GET", "/id", "", nil, "x-correlation-id")

# 4. Configuration validation
bad_cfg = 0
begin
  DefaultGenApp.router.configure_request_ids(header: "Bad Header")
rescue ArgumentError
  bad_cfg += 1
end
begin
  DefaultGenApp.router.configure_request_ids(trust_proxy: :bogus)
rescue ArgumentError
  bad_cfg += 1
end
puts "invalid config rejected: #{bad_cfg == 2}"

# 5. Default generator: valid format, distinct sequential IDs, fork isolation
r1 = extract_header(DefaultGenApp.serve("GET", "/id", "", "", "", +""), "x-request-id")
r2 = extract_header(DefaultGenApp.serve("GET", "/id", "", "", "", +""), "x-request-id")
r_pipe, w_pipe = IO.pipe
pid = fork do
  r_pipe.close
  child_id = extract_header(DefaultGenApp.serve("GET", "/id", "", "", "", +""), "x-request-id")
  w_pipe.write(child_id.to_s)
  w_pipe.close
  exit!(0)
end
w_pipe.close
child_id = r_pipe.read
r_pipe.close
Process.wait(pid)
p_prefix = r1.split("-", 2)[0]
c_prefix = child_id.split("-", 2)[0]
puts "default generator: valid=#{Road.valid_request_id?(r1) && Road.valid_request_id?(r2) && Road.valid_request_id?(child_id)} distinct=#{r1 != r2} fork_isolated=#{p_prefix != c_prefix && p_prefix.length == 16 && c_prefix.length == 16}"

# 6. Keep-alive over Road::Server: 3 sequential requests on one TCP socket, zero leakage
probe_sock = TCPServer.new("127.0.0.1", 0)
ka_port = probe_sock.addr[1]
probe_sock.close

srv_pid = fork do
  $stdout.reopen("/dev/null", "w")
  $stderr.reopen("/dev/null", "w")
  Road::Server.new(KeepAliveApp.handler, "127.0.0.1", ka_port, 1, 5.0).run
  exit!(0)
end

sock = nil
50.times do
  sock = TCPSocket.new("127.0.0.1", ka_port)
  break
rescue SystemCallError
  sleep 0.02
end

def read_http_response(sock)
  buf = +""
  buf << sock.readpartial(4096) until buf.include?("\r\n\r\n")
  sep = buf.index("\r\n\r\n")
  head = buf[0, sep]
  rest = buf[sep + 4, buf.bytesize - sep - 4]
  cl = 0
  head.split("\r\n").each do |line|
    cl = line.split(":", 2)[1].strip.to_i if line.downcase.start_with?("content-length:")
  end
  rest << sock.readpartial(4096) while rest.bytesize < cl
  [head + "\r\n\r\n" + rest[0, cl], rest[cl, rest.bytesize - cl]]
end

ka_results = []
begin
  ["/ok", "/missing", "/boom"].each_with_index do |path, idx|
    conn = idx == 2 ? "close" : "keep-alive"
    sock.write("GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: #{conn}\r\n\r\n")
    raw, = read_http_response(sock)
    status, body = extract_status_body(raw)
    hdr = extract_header(raw, "x-request-id")
    ka_results << "#{status.split(" ")[1]}:#{hdr}:#{body}"
  end
ensure
  sock&.close
  begin
    Process.kill("TERM", srv_pid)
  rescue StandardError
    nil
  end
  begin
    Process.wait(srv_pid)
  rescue StandardError
    nil
  end
end
puts "keep-alive: #{ka_results.join(" | ")}"

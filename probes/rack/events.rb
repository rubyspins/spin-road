# CRuby only: events (SSE) under Rack with rack.hijack (Puma) and enumerable fallback.
require "socket"
require "timeout"
require_relative "../../lib/road"
require_relative "../../lib/road/events"
require_relative "../../lib/road/session"
require_relative "../../lib/road/conditional_get"
require_relative "../../lib/road/testing"

CLOSED = Queue.new

class RackEventsApp < Road
  sessions secret: "0123456789abcdef0123456789abcdef"

  STATS = { "opens" => 0 }

  after { set_header "x-after", "sse-rack" }

  get "/orders" do
    session["sse"] = "on"
    events(keep_alive: 0.12) do |socket|
      STATS["opens"] += 1
      socket.subscribe("orders") # before the first event: the client broadcasts once it has that
      socket.retry(1000)
      socket.send_event("hello:#{socket.last_event_id}", event: "init", id: "1")
      socket.on_close { |_s| CLOSED << true }
    end
  end

  get "/ticks" do
    events(keep_alive: 0) do |socket|
      n = 0
      socket.every(0.06) do |s|
        n += 1
        s.send_event("t#{n}", id: n.to_s)
        s.close if n == 2
      end
    end
  end

  get "/etag" do
    etag "ev-r1"
    events(keep_alive: 0) do |socket|
      STATS["opens"] += 1
      socket.send_event("fresh")
      socket.close
    end
  end
end

def env_for(method, path, hijack: nil, extra: {})
  env = { "REQUEST_METHOD" => method, "PATH_INFO" => path, "QUERY_STRING" => "" }.merge(extra)
  env["rack.hijack"] = hijack if hijack
  env
end

def read_chunk(io)
  line = io.gets("\r\n")
  return [:eof, nil] if line.nil?

  size = line.strip.to_i(16)
  if size == 0
    io.read(2)
    return [:end, ""]
  end
  data = io.read(size)
  io.read(2)
  [:data, data]
end

Timeout.timeout(10) do
  # 1. With rack.hijack (Puma): non-blocking request thread, chunked frames, broadcast, keep-alive, disconnect
  client, server = UNIXSocket.pair
  status, = RackEventsApp.call(env_for("GET", "/orders", hijack: -> { server },
    extra: { "HTTP_LAST_EVENT_ID" => "99" }))
  head = +""
  head << client.readpartial(1) until head.end_with?("\r\n\r\n")
  raise "hijack head wrong: #{head}" unless status == -1 &&
                                            head.start_with?("HTTP/1.1 200 OK\r\n") &&
                                            head.include?("content-type: text/event-stream\r\n") &&
                                            head.include?("transfer-encoding: chunked\r\n") &&
                                            head.include?("x-after: sse-rack\r\n") &&
                                            head.include?("set-cookie: road.session=")
  raise "retry wrong" unless read_chunk(client) == [:data, "retry: 1000\n\n"]
  raise "init wrong" unless read_chunk(client) == [:data, "id: 1\nevent: init\ndata: hello:99\n\n"]

  reached = Road.broadcast("orders", "payload", event: "order", id: "100")
  raise "broadcast count wrong: #{reached}" unless reached == 1
  raise "broadcast frame wrong" unless read_chunk(client) == [:data, "id: 100\nevent: order\ndata: payload\n\n"]

  # Wait for keep-alive comment
  raise "keep-alive wrong" unless read_chunk(client) == [:data, ": keep-alive\n\n"]

  # Close client socket -> on_close runs and unsubscribes
  client.close
  raise "on_close did not fire" unless CLOSED.pop == true
  raise "still subscribed" unless Road.broadcast("orders", "gone") == 0

  puts "rack hijack sse ok: broadcast=1 keep_alive=true closed=true"

  # 2. Without rack.hijack: enumerable RackBody fallback
  st, hd, body = RackEventsApp.call(env_for("GET", "/ticks"))
  raise "fallback headers wrong: #{st} #{hd}" unless st == 200 &&
                                                     hd["content-type"] == "text/event-stream" &&
                                                     hd["content-length"].nil? && hd["transfer-encoding"].nil?

  frames = []
  body.each { |f| frames << f }
  raise "fallback frames wrong: #{frames.inspect}" unless frames == ["id: 1\ndata: t1\n\n", "id: 2\ndata: t2\n\n"]

  puts "rack fallback sse ok: frames=#{frames.size}"

  # 3. HEAD and ETag 304 skip events open
  before = RackEventsApp::STATS["opens"]
  st_h, hd_h, b_h = RackEventsApp.call(env_for("HEAD", "/etag"))
  st_304, _, b_304 = RackEventsApp.call(env_for("GET", "/etag", extra: { "HTTP_IF_NONE_MATCH" => '"ev-r1"' }))
  raise "HEAD/304 opened sse" unless st_h == 200 && hd_h["content-type"] == "text/event-stream" &&
                                     b_h == [] && st_304 == 304 && b_304 == [] && RackEventsApp::STATS["opens"] == before

  puts "rack sse HEAD and etag 304 ok"

  # 4. Road::Testing::Client refuses events cleanly
  tclient = Road::Testing::Client.new(RackEventsApp)
  begin
    tclient.get("/ticks")
    raise "expected UnsupportedResponse"
  rescue Road::Testing::UnsupportedResponse => e
    raise "wrong message: #{e.message}" unless e.message.include?("event")
  end
  raise "stale events state" unless tclient.get("/missing").status == 404

  puts "testing client sse refusal ok"
end

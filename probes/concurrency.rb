# Server under test for probes/concurrency_check.rb: Road::Server with opt-in road/threads.
# Exercises slow routes alongside fast routes, bounded queue 503, pipelined response order,
# slow readers, overlapping HTTP sessions, uploads, WebSocket broadcasts and closes from pool threads,
# and graceful SIGTERM shutdown.
require_relative "../lib/road"
require_relative "../lib/road/session"
require_relative "../lib/road/server"
require_relative "../lib/road/threads"
require_relative "../lib/road/static_cache"

SECRET = "0123456789abcdef0123456789abcdef-concurrency-probe"

class ConcurrencySocket
  def opened(socket)
    socket.subscribe("room")
    socket.send_text("ready")
  end

  def received(socket, data) = socket.send_text(data)
  def closed(_socket) = nil
end

# Says goodbye and closes when a pool thread broadcasts "kick". It waits a moment first,
# as a handler that asks the database would, so the event loop runs while it works.
class KickSocket
  def opened(socket)
    socket.subscribe("kick") do |message|
      sleep 0.05
      socket.send_text("bye #{message}")
      socket.close(1000)
    end
    socket.send_text("ready")
  end

  def received(_socket, _data) = nil
  def closed(_socket) = nil
end

class ConcurrencyApp < Road
  ASSETS = cached_static "/assets", ENV.fetch("SAVE_DIR")
  default_headers "x-policy" => "kept"
  request_ids
  sessions secret: SECRET, cookie: "conc.session"

  get "/fast/:tag" do |tag|
    text "fast #{tag}"
  end

  get "/slow/:ms" do |ms|
    mark = query["mark"]
    File.write("#{ENV.fetch("MARK_DIR", "build")}/#{mark}", "1\n") if mark && !mark.empty?
    sleep ms.to_i / 1000.0
    text "slow #{ms}"
  end

  # Not a StandardError: the thread must survive it.
  get "/not_implemented" do
    raise NotImplementedError, "later"
  end

  get "/big/:mb" do |mb|
    text "x" * (mb.to_i * 1024 * 1024)
  end

  get "/session/:name" do |name|
    set_header "x-user", name
    session["user"] = name
    set_cookie "seen", name
    ms = query["ms"].to_i
    sleep ms / 1000.0 if ms > 0
    text "user=#{name} q=#{query["q"]} session=#{session["user"]}"
  end

  post "/echo", max_body: 1024 do
    text "#{body.bytesize}:#{body}"
  end

  post "/upload" do
    file = upload("file")
    halt 400, "no file" unless file
    held = file.path ? "" : file.data
    source = Road::Chunks.new(held, file.path)
    sum = 0
    while (chunk = source.read)
      chunk.each_byte { |b| sum = (sum + b) % 4_294_967_296 }
    end
    text "#{file.filename} #{file.size} bytes sum=#{sum} spooled=#{!file.path.nil?}"
  end

  get "/files/:name" do |name|
    send_file(ENV.fetch("SAVE_DIR", "build"), name, nil)
  end

  get "/ws" do
    websocket(ConcurrencySocket.new)
  end

  get "/ws_kick" do
    websocket(KickSocket.new)
  end

  post "/kick" do
    n = Road.broadcast("kick", query["msg"].to_s)
    text "kicked=#{n}"
  end

  post "/say" do
    n = Road.broadcast("room", query["msg"].to_s)
    text "broadcast=#{n}"
  end

  get "/sse" do
    events(keep_alive: 0) do |socket|
      socket.subscribe("sse_room")
      socket.send_event("ready", id: "0")
    end
  end

  post "/say_sse" do
    n = Road.broadcast("sse_room", query["msg"].to_s, event: "note", id: "7")
    text "broadcast=#{n}"
  end

  # Its ensure block takes a while, so a worker that does not wait for it exits first.
  get "/stream_forever" do
    stream("text/plain") do |out|
      loop do
        out << "tick\n"
        sleep 0.02
      end
    ensure
      sleep 0.1
      File.write("#{ENV.fetch("MARK_DIR", "build")}/stream_ensure", "ran")
    end
  end

  get "/stream_slow" do
    stream("text/plain") do |out|
      out << "part1\n"
      sleep 0.25
      out << "part2\n"
      sleep 0.25
      out << "part3\n"
    end
  end
end

server = Road::Server.from_env(ConcurrencyApp.handler)
server.cached_get("/assets/") do |req, res|
  ConcurrencyApp::ASSETS.serve_cached(req.path.delete_prefix("/assets/"), req, res)
end
server.cached_get("/fast/") do |req, res|
  raise "failed lookup" if req.path == "/fast/error"
  next false unless req.path == "/fast/hit" && req.cookie("access") == "yes"

  res.text "hit"
  true
end
server.run

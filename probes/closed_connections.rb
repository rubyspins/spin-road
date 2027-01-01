# Server under test for probes/closed_connections_check.rb: every way a WebSocket or SSE
# connection becomes closed, with THREADS=0 and with a pool.
require_relative "../lib/road"
require_relative "../lib/road/server"
require_relative "../lib/road/threads"

# Open connections by name, and how often each one's closed callback ran.
class Peers
  LOCK = Road::Lock.new
  SOCKETS = {}
  STREAMS = {}
  CLOSED = {}

  def self.keep_socket(name, socket) = LOCK.synchronize { SOCKETS[name] = socket }
  def self.keep_stream(name, stream) = LOCK.synchronize { STREAMS[name] = stream }
  def self.socket(name) = LOCK.synchronize { SOCKETS[name] }
  def self.stream(name) = LOCK.synchronize { STREAMS[name] }
  def self.closed(name) = LOCK.synchronize { CLOSED[name] = (CLOSED[name] || 0) + 1 }
  def self.closed_count(name) = LOCK.synchronize { CLOSED[name] || 0 }
end

class NamedSocket
  def initialize(name) = @name = name

  def opened(socket)
    Peers.keep_socket(@name, socket)
    socket.send_text("ready")
    socket.close(1000) if @name.start_with?("open_")
    socket.every(0.05) if @name.start_with?("tick_")
  end

  def received(socket, data)
    return socket.close(1000) if data == "close"

    socket.send_text(data)
  end

  def tick(socket)
    socket.send_text("tick")
    socket.close(1000)
  end

  def closed(_socket) = Peers.closed(@name)
end

BIG = "x" * 3_000_000
# Fits the server's send buffer, but not the receive buffer of a client that asks for a small one.
MEDIUM = "x" * 200_000

class ClosedApp < Road
  get "/ws/:name" do |name|
    websocket(NamedSocket.new(name))
  end

  get "/sse/:name" do |name|
    events(keep_alive: 0) do |stream|
      Peers.keep_stream(name, stream)
      stream.on_close { |_| Peers.closed(name) }
      stream.send_event("ready")
      stream.close if name.start_with?("open_")
      raise "no such feed" if name.start_with?("raise_")

      stream.every(0.05) { |_| raise "feed ended" } if name.start_with?("tick_")
    end
  end

  get "/closed/:name" do |name|
    text Peers.closed_count(name).to_s
  end

  # In a pool thread, or on the event loop with THREADS=0.
  get "/close_ws/:name" do |name|
    socket = Peers.socket(name)
    socket.send_text("bye")
    socket.close(1000)
    text "closed"
  end

  get "/close_sse/:name" do |name|
    stream = Peers.stream(name)
    stream.send_event("bye")
    stream.close
    text "closed"
  end

  get "/close_ws_twice/:name" do |name|
    socket = Peers.socket(name)
    socket.send_text("bye")
    socket.close(1000)
    socket.close(1000)
    text "closed"
  end

  get "/close_sse_twice/:name" do |name|
    stream = Peers.stream(name)
    stream.send_event("bye")
    stream.close
    stream.close
    text "closed"
  end

  # More than a socket's buffers hold, so the close waits behind it.
  get "/close_ws_big/:name" do |name|
    socket = Peers.socket(name)
    socket.send_text(BIG)
    socket.close(1000)
    text "closed"
  end

  get "/close_ws_medium/:name" do |name|
    socket = Peers.socket(name)
    socket.send_text(MEDIUM)
    socket.close(1000)
    text "closed"
  end

  get "/close_sse_big/:name" do |name|
    stream = Peers.stream(name)
    stream.send_event(BIG)
    stream.close
    text "closed"
  end

  # In a thread of the app's own, after the request that started it was answered.
  get "/close_ws_later/:name" do |name|
    socket = Peers.socket(name)
    Thread.new do
      sleep 0.05
      socket.send_text("bye")
      socket.close(1000)
    end
    text "later"
  end

  get "/close_sse_later/:name" do |name|
    stream = Peers.stream(name)
    Thread.new do
      sleep 0.05
      stream.send_event("bye")
      stream.close
    end
    text "later"
  end

  # Several threads close the same connection at once.
  get "/close_ws_race/:name" do |name|
    socket = Peers.socket(name)
    socket.send_text("bye")
    threads = Array.new(8) { Thread.new { socket.close(1000) } }
    threads.each(&:join)
    text "closed"
  end

  get "/close_sse_race/:name" do |name|
    stream = Peers.stream(name)
    stream.send_event("bye")
    threads = Array.new(8) { Thread.new { stream.close } }
    threads.each(&:join)
    text "closed"
  end
end

Road::Server.from_env(ClosedApp.handler).run

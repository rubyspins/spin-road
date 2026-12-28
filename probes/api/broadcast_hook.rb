# Parity probe for socket.subscribe(channel) { |message| ... } and unsubscribe(handle):
# plain forwarding unchanged, multiple blocks on one channel, selective handle removal,
# channel-wide removal, error isolation across blocks/sockets, large rendered output,
# and automatic cleanup on disconnect.
require_relative "../../lib/road"
require_relative "../../lib/road/websocket"

class MemoryTransport
  attr_reader :frames

  def initialize = @frames = []

  def write(_fd, bytes)
    # Decode single unmasked server text frame for readable parity output.
    len = bytes.getbyte(1) & 127
    off = 2
    if len == 126
      len = bytes.byteslice(2, 2).unpack1("n")
      off = 4
    elsif len == 127
      len = bytes.byteslice(6, 4).unpack1("N")
      off = 10
    end
    @frames << bytes.byteslice(off, len).force_encoding(Encoding::UTF_8)
    true
  end
end

class HookHandler
  def opened(_socket) = nil
  def received(_socket, _data) = nil
  def closed(_socket) = nil
end

t1 = MemoryTransport.new
t2 = MemoryTransport.new
s1 = Road::WebSocket::Connection.new(t1, 1, HookHandler.new)
s2 = Road::WebSocket::Connection.new(t2, 2, HookHandler.new)

# 1. Without a block: plain forwarding unchanged and returns self.
ret = s1.subscribe("room:1")
puts "plain returns self: #{ret.equal?(s1)}"

# 2. Multiple blocks on the same socket and same channel, plus an erroring block and a second socket.
h1 = s1.subscribe("room:1") { |msg| s1.send_text("first:#{msg}") }
h2 = s1.subscribe("room:1") { |msg| raise "bad hook #{msg}" }
s1.subscribe("room:1") { |msg| s1.send_text("third:#{msg}") }
s2.subscribe("room:1") { |msg| s2.send_text("s2:#{msg}:#{"x" * 2500}") }

count1 = Road.broadcast("room:1", "m1")
puts "broadcast 1 count=#{count1} s1=#{t1.frames.inspect} s2_len=#{t2.frames.last.bytesize} s2_prefix=#{t2.frames.last[0, 10]}"
t1.frames.clear
t2.frames.clear

# 3. Selective unsubscribe(handle) removes only h1 and h2; plain + h3 + s2 still receive.
s1.unsubscribe(h1)
s1.unsubscribe(h2)
count2 = Road.broadcast("room:1", "m2")
puts "broadcast 2 count=#{count2} s1=#{t1.frames.inspect} s2_len=#{t2.frames.last.bytesize}"
t1.frames.clear
t2.frames.clear

# 4. unsubscribe(channel) removes all subscriptions (plain + remaining blocks) on room:1 for s1.
s1.unsubscribe("room:1")
count3 = Road.broadcast("room:1", "m3")
puts "broadcast 3 count=#{count3} s1=#{t1.frames.inspect} s2_len=#{t2.frames.last.bytesize}"
t2.frames.clear

# 5. Disconnecting drops all block subscriptions on s2.
s2.disconnected
count4 = Road.broadcast("room:1", "m4")
puts "after disconnect count=#{count4} s2=#{t2.frames.inspect}"

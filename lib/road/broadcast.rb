# frozen_string_literal: true

require_relative "../road"
require_relative "transport"

class Road
  # Road.broadcast's registry in one process: channel => subscribed connections, plus
  # the outboxes of every worker's inbox when the server runs forked workers.
  class Broadcast
    # Handle returned by connection.subscribe(channel) { |message| ... }.
    # Passed back to connection.unsubscribe(handle) to drop one hook when a socket
    # holds several on the same channel; closed sockets drop every handle automatically.
    class Subscription
      attr_reader :channel

      def initialize(channel, connection, block)
        @channel = channel
        @connection = connection
        @block = block
      end

      def closed? = @connection.closed?

      def deliver_broadcast(message, _event = nil, _id = nil)
        @block.call(message)
        !@connection.closed?
      end
    end

    MAX = 65_536  # bytes of one message with its channel; a worker's inbox holds four of these
    UNFINISHED = 64 # split messages a worker keeps while their other pieces are on the way

    def initialize
      @lock = Road::Lock.new
      @sent = 0       # split messages this process has sent, to tell their pieces apart
      @unfinished = {} # "sender pid:number" => pieces so far, oldest first
      @channels = {}
      @outboxes = []
      @own = -1
      @dropped = 0
    end

    # Set by Road::Server in each forked process: every worker's outbox, and which one
    # is this process's own (-1 in the jobs process).
    def join(outboxes, own)
      @outboxes = outboxes
      @own = own
    end

    # Rack callbacks and request threads share this registry. Take snapshots
    # under the lock, but never hold it across a write to a client.
    def subscribe(channel, connection)
      @lock.synchronize { add_subscriber(channel, connection) }
    end

    def add_subscriber(channel, connection)
      list = @channels[channel]
      if list.nil?
        list = []
        @channels[channel] = list
      end
      list << connection unless list.include?(connection)
    end

    def unsubscribe(channel, connection)
      @lock.synchronize { remove_subscriber(channel, connection) }
    end

    def remove_subscriber(channel, connection)
      list = @channels[channel]
      return if list.nil?
      list.delete(connection)
      @channels.delete(channel) if list.empty?
    end

    def forget(connection)
      @lock.synchronize { @channels.keys.each { |channel| remove_subscriber(channel, connection) } }
    end

    def deliver(channel, message, event = nil, id = nil)
      list = @lock.synchronize { @channels[channel]&.dup }
      return 0 if list.nil?
      sent = 0
      list.each do |connection|
        next if connection.closed?
        begin
          sent += 1 if connection.deliver_broadcast(message, event, id)
        rescue StandardError => error
          warn "broadcast: #{error.class}: #{error.message}"
        end
      end
      sent
    end

    # Delivers here and sends to every other worker. A message that cannot be queued for
    # a worker (its inbox is full) is dropped for that worker and counted in dropped.
    def publish(channel, message, event: nil, id: nil)
      raise ArgumentError, "broadcast channel must not contain a newline" if channel.include?("\n")
      event_str = event.nil? ? nil : event.to_s
      id_str = id.nil? ? nil : id.to_s
      if event_str && (event_str.include?("\r") || event_str.include?("\n"))
        raise ArgumentError, "broadcast event must not contain CR or LF"
      end
      if id_str && (id_str.include?("\r") || id_str.include?("\n") || id_str.include?("\0"))
        raise ArgumentError, "broadcast id must not contain CR, LF or NUL"
      end
      packet = if event_str.nil? && id_str.nil?
                 "0".b + channel.b + "\n".b + message.b
               else
                 "1".b + channel.b + "\n".b + (event_str || "").b + "\n".b + (id_str || "").b + "\n".b + message.b
               end
      raise ArgumentError, "broadcast over #{MAX} bytes" if packet.bytesize > MAX
      pieces = split(packet)
      @outboxes.each_with_index do |fd, index|
        next if index == @own
        @dropped += 1 unless pieces.all? { |piece| Road::Bus.send(fd, piece) }
      end
      deliver(channel, message.dup.force_encoding(Encoding::UTF_8), event_str, id_str)
    end

    # A packet as it travels between processes: whole, or in pieces that each fit a datagram,
    # "2<pid>:<number>:<pieces>\n<bytes>". A process's datagrams arrive in the order it sent them.
    def split(packet)
      return [packet] if packet.bytesize <= Road::Bus::MAX || @outboxes.empty?
      room = Road::Bus::MAX - 40 # what the longest head takes
      count = (packet.bytesize + room - 1) / room
      number = @lock.synchronize { @sent += 1 }
      head = "2#{Process.pid}:#{number}:#{count}\n".b
      Array.new(count) { |i| head + packet.byteslice(i * room, room).b }
    end

    # Keeps a piece. The whole packet once the last one is here, else nil. When a full inbox lost
    # a piece the rest are never completed, and leave when newer messages need the room.
    def join_piece(packet)
      cut = packet.index("\n".b)
      return nil if cut.nil?
      head = packet.byteslice(1, cut - 1)
      pieces = (@unfinished[head] ||= [])
      pieces << packet.byteslice(cut + 1, packet.bytesize - cut - 1)
      if pieces.length < head.split(":").last.to_i
        @unfinished.delete(@unfinished.keys.first) if @unfinished.length > UNFINISHED
        return nil
      end
      @unfinished.delete(head)
      pieces.join
    end

    # A packet that arrived on this worker's inbox. Only the worker's event loop calls this.
    def receive(packet)
      return 0 if packet.bytesize < 2
      if packet.getbyte(0) == 50 # "2": a piece
        packet = join_piece(packet)
        return 0 if packet.nil?
      end
      kind = packet.getbyte(0)
      rest = packet.byteslice(1, packet.bytesize - 1)
      if kind == 48 # "0": channel\nmessage
        cut = rest.index("\n")
        return 0 if cut.nil?
        channel = rest.byteslice(0, cut).force_encoding(Encoding::UTF_8)
        message = rest.byteslice(cut + 1, rest.bytesize - cut - 1).force_encoding(Encoding::UTF_8)
        deliver(channel, message, nil, nil)
      elsif kind == 49 # "1": channel\nevent\nid\nmessage
        c1 = rest.index("\n")
        return 0 if c1.nil?
        c2 = rest.index("\n", c1 + 1)
        return 0 if c2.nil?
        c3 = rest.index("\n", c2 + 1)
        return 0 if c3.nil?
        channel = rest.byteslice(0, c1).force_encoding(Encoding::UTF_8)
        ev = rest.byteslice(c1 + 1, c2 - c1 - 1).force_encoding(Encoding::UTF_8)
        ev_id = rest.byteslice(c2 + 1, c3 - c2 - 1).force_encoding(Encoding::UTF_8)
        message = rest.byteslice(c3 + 1, rest.bytesize - c3 - 1).force_encoding(Encoding::UTF_8)
        deliver(channel, message, ev.empty? ? nil : ev, ev_id.empty? ? nil : ev_id)
      else
        0
      end
    end

    def dropped = @dropped
  end

  BROADCAST = Broadcast.new

  # Sends message to every WebSocket and SSE connection subscribed to channel
  # (connection.subscribe), in every worker process of this Road::Server and from its
  # jobs process. Optional event: and id: set SSE event and id fields (WebSockets
  # receive message as a text frame). Up to Road::Broadcast::MAX bytes; returns the
  # subscribers reached in this process. Without a Road::Server (Rack, tests) it
  # reaches this process only.
  def self.broadcast(channel, message, event: nil, id: nil)
    BROADCAST.publish(channel, message, event: event, id: id)
  end
end

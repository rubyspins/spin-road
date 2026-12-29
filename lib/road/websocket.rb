# frozen_string_literal: true

require "digest/sha1"
require_relative "broadcast"

class Road
  module WebSocket
    MAX_MESSAGE = 4 * 1024 * 1024
    GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    CLOSE_LOCK = Road::Lock.new # held only to pick the thread that closes a connection
    TOKEN = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

    def self.valid_protocol?(name) = name.is_a?(String) && !name.empty? && name.ascii_only? && name.match?(TOKEN)

    def self.negotiate_protocol(request, protocols)
      return nil if protocols.nil?
      raise ArgumentError, "protocols must be an Array of HTTP tokens" unless protocols.is_a?(Array)

      protocols.each do |name|
        raise ArgumentError, "invalid WebSocket subprotocol: #{name.inspect}" unless valid_protocol?(name)
      end
      return nil if protocols.empty?

      raw = request.header("sec-websocket-protocol")
      return nil if raw.nil? || raw.empty?

      offered = raw.split(",").map(&:strip).reject(&:empty?)
      protocols.find { |name| offered.include?(name) }
    end

    def self.accept(request)
      return nil unless request.method == "GET" && request.header("upgrade").to_s.downcase == "websocket"

      connection = request.header("connection").to_s.downcase.split(",").map(&:strip)
      return nil unless connection.include?("upgrade") && request.header("sec-websocket-version") == "13"

      key = request.header("sec-websocket-key").to_s
      return nil unless key.match?(%r{\A[A-Za-z0-9+/]{22}==\z}) && key.unpack1("m0").bytesize == 16

      [Digest::SHA1.digest(key + GUID)].pack("m0") # base64 without the base64 gem
    rescue ArgumentError
      nil
    end

    # A whole unfragmented frame, as a server sends it.
    # @rbs opcode: Integer
    # @rbs message: String
    def self.frame(opcode, message)
      length = message.bytesize
      prefix = 128 | opcode
      header = if length < 126
                 [prefix, length].pack("CC")
               elsif length < 65_536
                 [prefix, 126, length].pack("CCn")
               else
                 [prefix, 127, 0, length].pack("CCNN")
               end
      header << message.b
    end

    # A text message made into its frame once, for any number of connections (send_text).
    # Text sent to a room is the same bytes for everyone in it.
    class Text
      attr_reader :frame

      def initialize(message) = @frame = WebSocket.frame(1, message).freeze
    end

    class Connection
      attr_reader :protocol

      # closed_fds: the server's Server::ClosedFds, told once when this connection closes.
      def initialize(transport, fd, handler, protocol = nil, closed_fds = nil)
        @transport = transport
        @closed_fds = closed_fds
        @fd = fd
        @handler = handler
        @protocol = protocol
        @pending = "".b
        @message = "".b
        @fragment = 0
        @closed = false
        @closing = false
        @pinged_after = -1.0
        @tick_every = 0.0
        @tick_due = 0.0
        @subscriptions = []
      end

      def open = @handler.opened(self)
      def closed? = @closed

      # The socket is gone. Its descriptor may already belong to another client, so nothing
      # is written to it from here on.
      def disconnected
        @closed = true
        subs = @subscriptions
        @subscriptions = []
        subs.each { |sub| Road::BROADCAST.unsubscribe(sub.channel, sub) }
        Road::BROADCAST.forget(self)
        @handler.closed(self)
      end

      # Receive every Road.broadcast(channel, message) on this connection, from any
      # worker process. Without a block, forwards message as a text frame and returns
      # self. With a block, calls the block with message and returns a subscription
      # handle that can be passed to unsubscribe(handle) to remove just that block.
      def subscribe(channel, &block)
        if block
          sub = Road::Broadcast::Subscription.new(channel, self, block)
          @subscriptions << sub
          Road::BROADCAST.subscribe(channel, sub)
          sub
        else
          Road::BROADCAST.subscribe(channel, self)
          self
        end
      end

      # Removes one block subscription when given the handle returned by subscribe, or
      # every subscription (plain and block) on channel when given a channel String.
      def unsubscribe(target)
        if target.is_a?(Road::Broadcast::Subscription)
          Road::BROADCAST.unsubscribe(target.channel, target)
          @subscriptions.delete(target)
        else
          Road::BROADCAST.unsubscribe(target, self)
          @subscriptions.reject! do |sub|
            if sub.channel == target
              Road::BROADCAST.unsubscribe(target, sub)
              true
            else
              false
            end
          end
        end
        self
      end

      # Calls the handler's tick(connection) every seconds (at least 0.05), first after
      # that long, until the connection closes. every(0) stops it.
      def every(seconds)
        @tick_every = if seconds <= 0
                        0.0
                      else
                        (seconds < 0.05 ? 0.05 : seconds.to_f)
                      end
        @tick_due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @tick_every
        self
      end

      # The monotonic time of the next tick, or -1.0 when none is due.
      def tick_due = @tick_every > 0 && !@closed ? @tick_due : -1.0

      def run_tick(now)
        @tick_due = now + @tick_every
        @handler.tick(self)
      end

      def send_binary(message) = send_frame(2, message)
      def send_text(message) = send_frame(1, message)
      # Sends a Road::WebSocket::Text, whose frame every connection shares.
      def send_shared(text) = write_frame(text.frame)
      def deliver_broadcast(message, _event = nil, _id = nil) = send_text(message)

      # A delayed sweep still sends the ping. Receiving any data starts a new idle period.
      def expired?(now, last_read)
        return true if @closed || now - last_read >= 60

        if now - last_read >= 30 && @pinged_after != last_read
          @pinged_after = last_read
          send_frame(9, "")
        end
        @closed
      end

      def receive(chunk)
        return if @closed

        @pending << chunk.b
        until @closed || @pending.bytesize < 2
          consumed = read_frame
          break if consumed.zero?

          @pending = @pending.byteslice(consumed..)
        end
      end

      def close(code)
        hang_up([code].pack("n"))
        true
      end

      private

      # Sends the close frame, after which nothing else is sent.
      def hang_up(payload)
        return unless claim_close

        @transport.write(@fd, WebSocket.frame(8, payload))
        mark_closed
      end

      # True for the first caller only: threads that close at once send one goodbye.
      def claim_close
        CLOSE_LOCK.synchronize do
          next false if @closed || @closing

          @closing = true
          true
        end
      end

      # After the last frame is written: a server on another thread hangs up once it sees this.
      def mark_closed
        return if @closed

        @closed = true
        @closed_fds&.add(@fd)
      end

      def read_frame
        first = @pending.getbyte(0)
        second = @pending.getbyte(1)
        final = (first & 128) != 0
        opcode = first & 15
        length = second & 127
        offset = 2

        return refuse(1002) if (first & 112) != 0 || (second & 128).zero?
        return refuse(1002) unless [0, 1, 2, 8, 9, 10].include?(opcode)
        return refuse(1002) if opcode >= 8 && (!final || length > 125)

        if length >= 126
          width = length == 126 ? 2 : 8
          return 0 if @pending.bytesize < offset + width

          size = 0
          width.times do |index|
            size = (size << 8) | @pending.getbyte(offset + index)
            return refuse(1009) if size > MAX_MESSAGE
          end
          return refuse(1002) if size < (width == 2 ? 126 : 65_536)

          length = size
          offset += width
        end

        end_at = offset + 4 + length
        return 0 if @pending.bytesize < end_at

        payload = "".b
        length.times do |index|
          payload << (@pending.getbyte(offset + 4 + index) ^ @pending.getbyte(offset + (index & 3)))
        end
        handle_frame(opcode, final, payload)
        end_at
      end

      def handle_frame(opcode, final, payload)
        case opcode
        when 8
          return refuse(1002) if payload.bytesize == 1

          if payload.bytesize >= 2
            code = payload.unpack1("n")
            valid = (code >= 1000 && code <= 1014 && ![1004, 1005, 1006].include?(code)) || code.between?(3000, 4999)
            return refuse(1002) unless valid
            return refuse(1007) unless payload.byteslice(2..).force_encoding(Encoding::UTF_8).valid_encoding?
          end
          hang_up(payload)
        when 9
          send_frame(10, payload)
        when 10
          nil
        else
          data_frame(opcode, final, payload)
        end
      end

      def data_frame(opcode, final, payload)
        if opcode.zero?
          return refuse(1002) if @fragment.zero?
        else
          return refuse(1002) unless @fragment.zero?

          @fragment = opcode
        end
        return refuse(1009) if @message.bytesize + payload.bytesize > MAX_MESSAGE

        @message << payload
        return unless final

        if @fragment == 1
          @message.force_encoding(Encoding::UTF_8)
          return refuse(1007) unless @message.valid_encoding?
        end
        @handler.received(self, @message)
        @message = "".b
        @fragment = 0
      end

      def refuse(code)
        close(code)
        0
      end

      def send_frame(opcode, message) = @closed ? false : write_frame(WebSocket.frame(opcode, message))

      def write_frame(frame)
        return false if @closed || @closing

        written = @transport.write(@fd, frame)
        mark_closed unless written
        written
      end
    end
  end

  if RUBY_ENGINE != "spinel"
    module WebSocket
      # The Connection's transport over a hijacked Rack socket. Writes are serialized:
      # the reader thread (pongs, ticks) and request threads (Road.broadcast) share it.
      class RackTransport
        def initialize(io)
          @io = io
          @lock = Mutex.new
        end

        def write(_fd, str)
          @lock.synchronize { @io.write(str) }
          true
        rescue SystemCallError, IOError
          false
        end
      end

      UNSUPPORTED = "This server cannot hand the socket over (no rack.hijack). Run the app under " \
                    "Puma, or under Road::Server natively."

      # Upgrades a Rack request whose route called websocket(handler): takes the socket
      # (full rack.hijack, as Puma offers), writes the 101 and runs the connection on a
      # thread of its own: reads, pings after 30 s idle, closes at 60 s, and calls the
      # handler's tick on schedule (Connection#every). Road.broadcast reaches sockets in
      # this process only; Puma workers are separate processes, so state shared between
      # them needs every(seconds) polling or the native server.
      def self.rack(env, res)
        hijack = env["rack.hijack"]
        unless hijack
          warn "road: websocket refused with 501: #{UNSUPPORTED}"
          return [501, { "content-type" => "text/plain" }, [UNSUPPORTED + "\n"]]
        end
        io = hijack.call
        io = env["rack.hijack_io"] unless io.respond_to?(:write)
        begin
          res.headers.delete("content-length")
          io.write(res.write_to(+""))
          Thread.new { serve(io, res.upgrade, res.upgrade_protocol) }
        rescue StandardError
          begin
            io.close
          rescue StandardError
            nil
          end
          raise
        end
        [-1, {}, []]
      end

      def self.serve(io, handler, protocol = nil)
        socket = Connection.new(RackTransport.new(io), 0, handler, protocol)
        socket.open
        last_read = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        until socket.closed?
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          due = socket.tick_due
          wait = 1.0
          wait = [[due - now, 0.0].max, wait].min if due > 0
          if IO.select([io], nil, nil, wait)
            chunk = io.read_nonblock(16_384, exception: false)
            break if chunk.nil?
            next if chunk == :wait_readable

            last_read = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            socket.receive(chunk)
          end
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          due = socket.tick_due
          socket.run_tick(now) if due > 0 && due <= now
          break if socket.expired?(now, last_read)
        end
      rescue StandardError => e
        warn "websocket: #{e.class}: #{e.message}"
      ensure
        begin
          io.close
        rescue StandardError
          nil
        end
        socket&.disconnected
      end
    end
  end

  def self.websocket(handler, protocols: nil)
    chosen = WebSocket.negotiate_protocol(req, protocols)
    accept = WebSocket.accept(req)
    halt(400, { error: "websocket_required" }) unless accept
    res.status = 101
    res["upgrade"] = "websocket"
    res["connection"] = "Upgrade"
    res["sec-websocket-accept"] = accept
    res["sec-websocket-protocol"] = chosen if chosen
    res.upgrade = handler
    res.upgrade_protocol = chosen
    nil
  end
end

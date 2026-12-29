# frozen_string_literal: true

require_relative "../road"
require_relative "broadcast"

class Road
  module Events
    DEFAULT_KEEP_ALIVE = 15.0
    MIN_INTERVAL = 0.05
    CLOSE_LOCK = Road::Lock.new # held only to pick the thread that closes a connection

    def self.format_event(data, event: nil, id: nil)
      out = +"".b
      unless id.nil?
        id_str = id.to_s
        raise ArgumentError, "SSE id must not contain CR, LF or NUL" if id_str.include?("\r") || id_str.include?("\n") || id_str.include?("\0")

        out << "id: ".b << id_str.b << "\n".b
      end
      unless event.nil?
        event_str = event.to_s
        raise ArgumentError, "SSE event name must not contain CR or LF" if event_str.include?("\r") || event_str.include?("\n")

        out << "event: ".b << event_str.b << "\n".b
      end
      data.to_s.split(/\r\n|\r|\n/, -1).each do |line|
        out << "data: ".b << line.b << "\n".b
      end
      out << "\n".b
      out
    end

    def self.format_retry(ms)
      raise ArgumentError, "SSE retry must be a non-negative Integer (milliseconds)" unless ms.is_a?(Integer) && ms >= 0

      "retry: #{ms}\n\n".b
    end

    def self.format_comment(text = "")
      str = text.to_s
      return ":\n\n".b if str.empty?

      out = +"".b
      str.split(/\r\n|\r|\n/, -1).each do |line|
        out << ": ".b << line.b << "\n".b
      end
      out << "\n".b
      out
    end

    def self.encode_chunk(bytes) = "#{bytes.bytesize.to_s(16)}\r\n".b << bytes.b << "\r\n".b

    class Connection
      attr_reader :last_event_id

      # closed_fds: the server's Server::ClosedFds, told once when this connection closes.
      def initialize(transport, fd, open_block, chunked: true, keep_alive: DEFAULT_KEEP_ALIVE, last_event_id: nil,
                     closed_fds: nil)
        @transport = transport
        @closed_fds = closed_fds
        @fd = fd
        @open_block = open_block
        @chunked = chunked
        @last_event_id = last_event_id
        @closed = false
        @closing = false
        @disconnected = false
        @tick_every = 0.0
        @tick_due = 0.0
        @tick_block = nil
        @close_block = nil
        @subscriptions = []
        ka = keep_alive.nil? ? 0.0 : keep_alive.to_f
        @keep_alive = if ka <= 0.0
                        0.0
                      else
                        (ka < MIN_INTERVAL ? MIN_INTERVAL : ka)
                      end
        @keep_alive_due = @keep_alive > 0.0 ? Process.clock_gettime(Process::CLOCK_MONOTONIC) + @keep_alive : 0.0
      end

      def open
        @open_block.call(self)
      rescue StandardError => e
        warn "events: #{e.class}: #{e.message}"
        mark_closed
      end

      def closed? = @closed

      def disconnected
        return if @disconnected

        @disconnected = true
        @closed = true
        subs = @subscriptions
        @subscriptions = []
        subs.each { |sub| Road::BROADCAST.unsubscribe(sub.channel, sub) }
        Road::BROADCAST.forget(self)
        @close_block&.call(self)
      rescue StandardError => e
        warn "events close: #{e.class}: #{e.message}"
      end

      # Receive every Road.broadcast(channel, message, event:, id:) on this stream,
      # from any worker process or the jobs process. With a block, invokes the block
      # with message and returns a subscription handle for unsubscribe(handle).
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

      # Calls block(connection) every seconds (at least 0.05), first after that long,
      # until the stream closes. every(0) stops it.
      def every(seconds, &block)
        if seconds <= 0
          @tick_every = 0.0
          @tick_block = nil
          return self
        end
        raise ArgumentError, "every requires a block" unless block

        @tick_every = seconds < MIN_INTERVAL ? MIN_INTERVAL : seconds.to_f
        @tick_block = block
        @tick_due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @tick_every
        self
      end

      def on_close(&block)
        @close_block = block
        self
      end

      # The monotonic time of the next scheduled tick or keep-alive, or -1.0 when none.
      def tick_due
        return -1.0 if @closed

        due = -1.0
        due = @tick_due if @tick_every > 0.0
        due = @keep_alive_due if @keep_alive > 0.0 && (due < 0.0 || @keep_alive_due < due)
        due
      end

      def run_tick(now)
        return if @closed

        if @tick_every > 0.0 && @tick_due <= now
          @tick_due = now + @tick_every
          begin
            @tick_block&.call(self)
          rescue StandardError => e
            warn "events tick: #{e.class}: #{e.message}"
            mark_closed
            return
          end
        end
        return unless !@closed && @keep_alive > 0.0 && @keep_alive_due <= now

        @keep_alive_due = now + @keep_alive
        comment("keep-alive")
      end

      # SSE connections do not time out while idle; keep-alive comments detect vanished peers.
      def expired?(_now, _last_read) = @closed

      def send_event(data, event: nil, id: nil) = write_frame(Events.format_event(data, event:, id:))

      def deliver_broadcast(message, event = nil, id = nil) = send_event(message, event:, id:)

      def retry(ms) = write_frame(Events.format_retry(ms))

      def comment(text = "") = write_frame(Events.format_comment(text))

      # Ends the event stream cleanly: writes the final chunk on HTTP/1.1.
      def close
        return unless claim_close

        @transport.write(@fd, "0\r\n\r\n") if @chunked
        mark_closed
        nil
      end

      private

      # True for the first caller only: threads that close at once send one goodbye.
      def claim_close
        CLOSE_LOCK.synchronize do
          next false if @closed || @closing

          @closing = true
          true
        end
      end

      # After the last bytes are written: a server on another thread hangs up once it sees this.
      def mark_closed
        return if @closed

        @closed = true
        @closed_fds&.add(@fd)
      end

      def write_frame(frame)
        return false if @closed || @closing

        wire = @chunked ? Events.encode_chunk(frame) : frame
        written = @transport.write(@fd, wire)
        if written
          @keep_alive_due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @keep_alive if @keep_alive > 0.0
        else
          mark_closed
        end
        written
      end
    end
  end

  if RUBY_ENGINE != "spinel"
    module Events
      # Transport over a hijacked Rack socket. Serializes writes between the connection
      # thread (ticks, keep-alives) and request threads (Road.broadcast).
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

      # Transport backing RackBody#each when rack.hijack is not available.
      class QueueTransport
        def initialize(queue) = @queue = queue

        def write(_fd, str)
          @queue << str
          true
        rescue ClosedQueueError
          false
        end
      end

      # Enumerable Rack response body fallback when rack.hijack is unavailable.
      class RackBody
        def initialize(block, keep_alive, last_event_id)
          @block = block
          @keep_alive = keep_alive
          @last_event_id = last_event_id
          @queue = Queue.new
          @conn = nil
        end

        def each
          conn = Connection.new(QueueTransport.new(@queue), 0, @block,
            chunked: false, keep_alive: @keep_alive, last_event_id: @last_event_id)
          @conn = conn
          conn.open
          loop do
            while (item = pop_nowait)
              yield item
            end
            break if conn.closed?

            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            due = conn.tick_due
            wait = due > 0.0 ? [due - now, 0.0].max : 1.0
            wait = 1.0 if wait > 1.0
            item = @queue.pop(timeout: wait)
            yield item if item
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            due = conn.tick_due
            conn.run_tick(now) if due > 0.0 && due <= now
          end
        ensure
          begin
            @queue.close
          rescue StandardError
            nil
          end
          conn&.disconnected
        end

        def close
          @conn&.close
          begin
            @queue.close
          rescue StandardError
            nil
          end
        end

        private

        def pop_nowait
          @queue.pop(true)
        rescue ThreadError
          nil
        end
      end

      # Serves an SSE response under Rack: uses full rack.hijack when available (so
      # single-threaded Puma workers stay free for other requests), otherwise returns a
      # streaming enumerable RackBody.
      def self.rack(env, res)
        hijack = env["rack.hijack"]
        return res.to_rack(false) unless hijack

        io = hijack.call
        io = env["rack.hijack_io"] unless io.respond_to?(:write)
        http10 = env["SERVER_PROTOCOL"] == "HTTP/1.0"
        begin
          io.write(res.write_to(+"", false, http10))
          Thread.new { serve_hijack(io, res.events_block, !http10, res.events_keep_alive, res.events_last_id) }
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

      def self.serve_hijack(io, block, chunked, keep_alive, last_event_id)
        conn = Connection.new(RackTransport.new(io), 0, block,
          chunked:, keep_alive:, last_event_id:)
        conn.open
        until conn.closed?
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          due = conn.tick_due
          wait = 1.0
          wait = [[due - now, 0.0].max, wait].min if due > 0.0
          if IO.select([io], nil, nil, wait)
            chunk = io.read_nonblock(1024, exception: false)
            break if chunk.nil?
          end
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          due = conn.tick_due
          conn.run_tick(now) if due > 0.0 && due <= now
        end
      rescue StandardError => e
        warn "events: #{e.class}: #{e.message}"
      ensure
        begin
          io.close
        rescue StandardError
          nil
        end
        conn&.disconnected
      end
    end
  end

  def self.events(keep_alive: Events::DEFAULT_KEEP_ALIVE, &block)
    raise ArgumentError, "events requires a block" unless block

    r = res
    r.headers["content-type"] ||= "text/event-stream"
    r.headers["cache-control"] ||= "no-cache"
    r.headers["x-accel-buffering"] ||= "no"
    r.events(keep_alive:, last_event_id: req.header("last-event-id"), &Road.in_request(block))
  end
end

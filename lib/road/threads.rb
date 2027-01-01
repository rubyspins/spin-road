# Opt-in thread pool and native thread-safe request isolation for Road and Road::Server.
#
# Requiring this file links Spinel's threaded runtime so Road::Server can serve fast
# requests while other requests wait on I/O, queries, sleeps, or password hashes:
#
#   require "road"
#   require "road/server"
#   require "road/threads"
#   Road::Server.from_env(App.handler).run   # THREADS=8 QUEUE_LIMIT=128
#
# Apps that do not require "road/threads" keep Spinel's single-threaded runtime with
# zero overhead. With THREADS=N (N > 0), the event loop keeps every socket and hands
# complete requests to a bounded pool of N threads; results return over a wake-up pipe
# and are written non-blockingly in strict pipelined order per connection. When the
# pool's queue is full, requests needing the pool answer 503. Road::Server#cached_get
# hits run before this queue, and work with or without this file.
#
# Each thread gets its own Road::Context (sessions, params, cookies, observers) and its
# own Road::SQLiteSessions connection. App code using Road::SQLite or Spinoff directly
# should open one connection per thread (Spinoff connections belong to one thread).
require_relative "../road"
require_relative "server"

class Road
  THREAD_TEMP_LOCK = Mutex.new

  def self.next_temp_id = THREAD_TEMP_LOCK.synchronize { TEMP_SEQ[0] += 1 }

  class Router
    def serve(method, path, query, head, body, out, body_path = nil, http_version = "HTTP/1.1", remote_addr = nil)
      reentered = !@observer.nil? && Road.observing?
      req = Request.new.reset(method, path, query, head, body, nil, body_path, remote_addr)
      res = dispatch(req, Response.new)
      res.write_to(out, method == "HEAD", http_version == "HTTP/1.0")
      unless reentered
        no_body = method == "HEAD" || NO_BODY.include?(res.status)
        @upgrade_to = res.status == 101 ? res.upgrade : nil
        @upgrade_protocol = res.status == 101 ? res.upgrade_protocol : nil
        @file_to_send = no_body ? nil : res.file_path
        @file_offset = no_body ? 0 : res.file_offset
        @file_length = no_body ? -1 : res.file_length
        @stream_to_send = no_body ? nil : res.stream_block
        @events_to_send = no_body ? nil : res.events_block
        @events_keep_alive = res.events_keep_alive
        @events_last_id = res.events_last_id
      end
      req.cleanup
      out
    end
  end

  if RUBY_ENGINE == "spinel"
    def self.thread_id = Thread.current.object_id

    class Lock
      INIT_LOCK = Mutex.new

      def initialize = @mutex = Mutex.new

      def lock = mutex.lock
      def unlock = mutex.unlock

      def synchronize = mutex.synchronize { yield }

      private

      def mutex
        m = @mutex
        m.nil? ? INIT_LOCK.synchronize { @mutex ||= Mutex.new } : m
      end
    end

    class Semaphore
      INIT_LOCK = Mutex.new

      def initialize(limit = 1)
        raise ArgumentError, "semaphore limit must be a positive Integer" unless limit.is_a?(Integer) && limit >= 1

        @limit = limit
        @in_use = 0
        @mutex = Mutex.new
        @cv = ConditionVariable.new
      end

      def limit
        m, = ensure_sync
        m.synchronize { @limit }
      end

      def limit=(value)
        raise ArgumentError, "semaphore limit must be a positive Integer" unless value.is_a?(Integer) && value >= 1

        m, cv = ensure_sync
        m.synchronize do
          @limit = value
          cv.broadcast
        end
      end

      def acquire
        m, cv = ensure_sync
        m.synchronize do
          cv.wait(m) while @in_use >= @limit
          @in_use += 1
        end
        begin
          yield
        ensure
          m.synchronize do
            @in_use -= 1
            cv.signal
          end
        end
      end

      private

      def ensure_sync
        m = @mutex
        cv = @cv
        if m.nil? || cv.nil?
          INIT_LOCK.synchronize do
            @mutex ||= Mutex.new
            @cv ||= ConditionVariable.new
            m = @mutex
            cv = @cv
          end
        end
        [m, cv]
      end
    end

    class ThreadContext
      def current = Thread.current[:road_context] || @shared
    end

    def self.dispatching? = !Thread.current[:road_context].nil?
    def self.observing? = Thread.current[:road_observing] == true

    def self.set_observing(value) = Thread.current[:road_observing] = value ? true : nil

    class Router
      private

      def dispatch(req, res)
        local = Thread.current
        outer = local[:road_context]
        ctx = Context.new
        ctx.outer = outer
        local[:road_context] = ctx
        begin
          run(req, res)
        ensure
          local[:road_context] = outer
        end
      end

      def enter_observer(ctx, sink) = enclosing_observer?(ctx, sink)
      def leave_observer = nil
    end
  end

  class Server
    def self.threaded_supported? = true

    class WorkItem
      attr_reader :fd, :conn_id, :req, :peer, :result

      # result is the answer of an on: :loop route that already ran and needs the pool
      # only to finish it (a stream, file, events or upgrade); nil runs the route there.
      def initialize(fd, conn_id, req, peer = nil, result = nil)
        @fd = fd
        @conn_id = conn_id
        @req = req
        @peer = peer
        @result = result
      end
    end

    class DoneItem
      attr_reader :fd, :conn_id, :out, :file_to_send, :file_offset, :file_length,
        :upgrade_to, :upgrade_protocol, :close_conn,
        :events_to_send, :events_chunked, :events_keep_alive, :events_last_id

      def initialize(fd, conn_id, out, file_to_send, upgrade_to, close_conn,
                     events_to_send = nil, events_chunked = true,
                     events_keep_alive = 15.0, events_last_id = nil, upgrade_protocol = nil,
                     file_offset = 0, file_length = -1)
        @fd = fd
        @conn_id = conn_id
        @out = out
        @file_to_send = file_to_send
        @file_offset = file_offset
        @file_length = file_length
        @upgrade_to = upgrade_to
        @upgrade_protocol = upgrade_protocol
        @close_conn = close_conn
        @events_to_send = events_to_send
        @events_chunked = events_chunked
        @events_keep_alive = events_keep_alive
        @events_last_id = events_last_id
      end
    end

    class PendingFrame
      attr_reader :fd, :conn_id, :bytes, :ack

      def initialize(fd, conn_id, bytes, ack = nil)
        @fd = fd
        @conn_id = conn_id
        @bytes = bytes
        @ack = ack
      end
    end

    # Keeps WebSocket writes (including Road.broadcast from pool threads) on the event loop.
    class ThreadedWriter
      def initialize(server, net, done_lock, ws_writes, wake_w, loop_thread, conn_id)
        @server = server
        @net = net
        @done_lock = done_lock
        @ws_writes = ws_writes
        @wake_w = wake_w
        @loop_thread = loop_thread
        @conn_id = conn_id
      end

      def write(fd, str)
        return true if str.empty?

        if Thread.current.equal?(@loop_thread)
          @server.write_nonblock(@net, fd, str)
        else
          should_wake = @done_lock.synchronize do
            was_empty = @ws_writes.empty?
            @ws_writes << PendingFrame.new(fd, @conn_id, str)
            was_empty
          end
          Road::WakePipe.wake(@wake_w) if should_wake
          true
        end
      end
    end

    def wake_loop
      w = @wake_w
      Road::WakePipe.wake(w) if w && w >= 0
    end

    # The loop itself reaps before it waits again, so only another thread has to wake it.
    def wake_to_reap
      wake_loop unless Thread.current.equal?(@loop_thread)
    end

    def threaded_event_loop(server)
      net = RUBY_ENGINE == "spinel" ? Road::NativeTransport.new : Road.socket_transport
      net.listen(server, @counts.nil?)
      net.write_wait = @write_timeout
      net.watch(@inbox) if @inbox >= 0
      wake_r, wake_w = Road::WakePipe.open
      @wake_w = wake_w
      net.watch(wake_r)
      @net = net
      # Asked once: with no on: :loop route, the loop never looks a route up.
      @loop_routes = @handler.respond_to?(:any_loop_routes?) && @handler.any_loop_routes?
      listener = server.fileno
      loop_thread = Thread.current
      @loop_thread = loop_thread
      bufs = {}
      seen = {}
      conns = {}
      next_id = 0
      in_flight = {}
      @stream_waiters = {} # fd => Queue awaiting outbox flush/close during a pooled stream
      pending = [0] # exact count of requests running in pool threads + queued in work_q
      capacity = @threads + @queue_limit
      work_q = Queue.new
      done_lock = Mutex.new
      done = []
      ws_writes = []
      @streams = 0 # stream blocks running in the pool; this and the next are under done_lock
      @streams_closed = false
      pool = Array.new(@threads) { Thread.new { pool_worker(work_q, done_lock, done, ws_writes, wake_w) } }
      tick = @idle_timeout < 1.0 ? @idle_timeout : 1.0
      next_sweep = Process.clock_gettime(Process::CLOCK_MONOTONIC) + tick
      draining = false
      while true
        if @stopping
          unless draining
            draining = true
            begin_stop_threaded(net, server, bufs, seen, conns, in_flight)
            listener = -1
            tick = 0.05
          end
          break if bufs.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @stop_at
        end
        wait = tick
        if @tick_at > 0
          left = @tick_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          wait = left < 0 ? 0.0 : left if left < wait
        end
        share_count(bufs.length)
        wait = 0.0 if @accept_since > 0
        ready = net.wait(wait)
        @accept_since = 0.0 if @accept_since > 0 && !ready.include?(listener)
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if now >= next_sweep
          stop_gracefully if orphaned?
          overdue_writers(now).each { |fd| flush_writer_threaded(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now) }
          sweep_idle_threaded(net, bufs, seen, conns, in_flight, done_lock, ws_writes, now)
          next_sweep = now + tick
        end
        writable = net.writable
        writable.each { |fd| flush_writer_threaded(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now) } unless writable.empty?
        ready.each do |fd|
          if fd == wake_r
            Road::WakePipe.drain(wake_r)
            drain_ws_writes(net, bufs, seen, conns, in_flight, done_lock, ws_writes, now)
            drain_done(net, bufs, seen, conns, in_flight, pending, capacity, work_q, done_lock, done, ws_writes, wake_w, loop_thread, now)
            next
          end
          if fd == @inbox
            read_inbox(net)
            next
          end
          if fd == listener
            accepted = 0
            quota = accept_quota(bufs.length, now)
            sleep ACCEPT_PAUSE if quota == 0 && ready.length == 1
            while accepted < quota
              client = net.accept
              out_of_files(ready.length == 1) if client == -2
              break if client < 0

              next_id += 1
              @peers.delete(client)
              bufs[client] = ""
              seen[client] = now
              conns[client] = next_id
              accepted += 1
            end
            next
          end
          unless bufs.key?(fd)
            discard_input(net, fd, now) if @lingering.key?(fd)
            next
          end
          seen[fd] = now
          chunk = net.read(fd)
          next if chunk == ""

          if chunk.nil?
            if !@websockets.key?(fd) && !@sse.key?(fd) && (in_flight.key?(fd) || @writers.key?(fd))
              half_close(net, fd)
            else
              close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
            end
            next
          end
          if @websockets.key?(fd)
            rest = websocket_bytes(fd, @websockets[fd], chunk)
            close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if rest.nil?
            next
          end
          if @sse.key?(fd)
            close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if @sse[fd].closed? && !@writers.key?(fd)
            next
          end
          cur = bufs[fd]
          data = cur.empty? ? chunk : cur + chunk
          if in_flight.key?(fd) || @writers.key?(fd)
            # Keep pipelined bytes in bufs[fd] until the active request/response finishes,
            # closing connections that flood past @pipeline_limit.
            if data.bytesize > @pipeline_limit
              close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
            else
              bufs[fd] = data.dup
            end
          else
            submit_next(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, data, now)
          end
        end
        run_ticks(now) if @tick_at > 0 && now >= @tick_at
        reap_closed_threaded(net, bufs, seen, conns, in_flight, done_lock, ws_writes, now)
      end
      finish_stop_threaded(net, bufs, seen, conns, in_flight, pending, work_q, pool, done_lock, ws_writes, wake_r, wake_w)
    end

    private

    def pool_worker(work_q, done_lock, done, ws_writes, wake_w)
      Thread.current[:road_pool_worker] = true # so app code can tell where it is running
      while (job = work_q.pop)
        req = job.req
        out = nil
        file = nil
        file_offset = 0
        file_length = -1
        upgrade = nil
        upgrade_protocol = nil
        stream = nil
        events = nil
        keep_alive = Road::Events::DEFAULT_KEEP_ALIVE
        last_id = nil
        failed = false
        begin
          res = job.result || @handler.respond_isolated(req.method, req.target, req.headers, req.body, req.body_path, req.version, job.peer)
          out = req.close_header ? Server.with_close_header(res.out) : res.out
          file = res.file_to_send
          file_offset = res.file_offset
          file_length = res.file_length
          upgrade = res.upgrade_to
          upgrade_protocol = res.upgrade_protocol
          stream = res.stream_to_send
          events = res.events_to_send
          keep_alive = res.events_keep_alive
          last_id = res.events_last_id
        rescue Exception => e # NotImplementedError, exit, ...: this thread serves the next request too
          warn "road thread worker: #{e.class}: #{e.message}"
          out = ROUTE_FAILED
          file = nil
          upgrade = nil
          upgrade_protocol = nil
          stream = nil
          events = nil
          failed = true
        end
        if req.body_path
          begin
            File.delete(req.body_path)
          rescue StandardError
            nil
          end
        end
        chunked = req.version != "HTTP/1.0"
        if stream
          ok = run_pooled_stream(job.fd, job.conn_id, out, stream, chunked, done_lock, ws_writes, wake_w)
          out = ok && chunked ? "0\r\n\r\n" : ""
          close_conn = !ok || req.close_conn || !chunked
        else
          close_conn = failed || req.close_conn
        end
        item = DoneItem.new(job.fd, job.conn_id, out, file, upgrade, close_conn,
          events, chunked, keep_alive, last_id, upgrade_protocol, file_offset, file_length)
        should_wake = done_lock.synchronize do
          was_empty = done.empty?
          done << item
          was_empty
        end
        Road::WakePipe.wake(wake_w) if should_wake
      end
    end

    # Runs a route's stream block on this pool thread, handing each chunk to the event
    # loop with per-chunk backpressure so slow readers never grow memory and fast
    # requests keep flowing on other pool threads.
    # @rbs fd: Integer
    # @rbs conn_id: Integer
    # @rbs head: String
    def run_pooled_stream(fd, conn_id, head, block, chunked, done_lock, ws_writes, wake_w)
      ack = Queue.new
      done_lock.synchronize { @streams += 1 }
      return false unless send_pooled_bytes(fd, conn_id, head, ack, done_lock, ws_writes, wake_w)

      out = Road::StreamWriter.new(lambda do |bytes|
        wire = chunked ? ("#{bytes.bytesize.to_s(16)}\r\n".b << bytes.b << "\r\n".b) : bytes
        send_pooled_bytes(fd, conn_id, wire, ack, done_lock, ws_writes, wake_w)
      end)
      block.call(out)
      true
    rescue Road::StreamClosed
      false
    rescue Road::Halt => e
      warn "stream: halt after headers sent (#{e.message})"
      false
    rescue StandardError => e
      warn "stream: #{e.message} (#{e.class})"
      false
    ensure
      done_lock.synchronize { @streams -= 1 }
    end

    # @rbs fd: Integer
    # @rbs conn_id: Integer
    # @rbs bytes: String
    def send_pooled_bytes(fd, conn_id, bytes, ack, done_lock, ws_writes, wake_w)
      return true if bytes.empty?
      return false if @stopping && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @stop_at

      should_wake = done_lock.synchronize do
        was_empty = ws_writes.empty?
        if @streams_closed
          ack << false # the loop has ended, and nothing would answer
        else
          ws_writes << PendingFrame.new(fd, conn_id, bytes, ack)
        end
        was_empty && !@streams_closed
      end
      Road::WakePipe.wake(wake_w) if should_wake
      ack.pop == true
    end

    # Parses at most one complete request from data and submits it to the thread pool,
    # keeping any pipelined trailing bytes in bufs[fd] so responses stay strictly ordered.
    # @rbs capacity: Integer
    # @rbs fd: Integer
    # @rbs data: String
    def submit_next(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, data, now)
      err_out = +""
      rest = parse_one(fd, data, err_out)
      req = @parsed
      if req.nil?
        if rest.nil?
          ok = write_response(net, fd, err_out, nil, true, now)
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if !ok || !@writers.key?(fd)
          bufs[fd] = "" if bufs.key?(fd)
        else
          if !err_out.empty? && !write_response(net, fd, err_out, nil, false, now)
            close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
            return
          end
          bufs[fd] = rest.empty? ? "" : rest.dup
        end
        return
      end
      @parsed = nil
      peer = lookup_peer(net, fd) || ""
      # Only a standalone request can finish inline. Let the normal completion
      # path advance a pipeline, without recursively dispatching its tail.
      inline = rest.empty? && err_out.empty? && !@stopping && !@half_closed.key?(fd)
      if inline && !@cached_gets.empty?
        reply = cached_reply(req, peer)
        if reply
          bufs[fd] = ""
          ok = write_response(net, fd, reply, nil, req.close_conn, now)
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if !ok || (req.close_conn && !@writers.key?(fd))
          return
        end
      end
      # on: :loop. Filters, sessions and errors run as they do in the pool, because
      # this is the same dispatch; only the hand-off is gone. The route runs once: a
      # reply the loop cannot finish itself is queued with its result for the pool.
      result = nil
      if inline && @loop_routes && @handler.route_on_loop?(req.method, req.target)
        result = run_on_loop(req, peer)
        if result.nil? || !needs_pool?(result)
          File.delete(req.body_path) if req.body_path && File.exist?(req.body_path)
          out = result.nil? ? ROUTE_FAILED : result.out
          out = Server.with_close_header(out) if result && req.close_header
          close = req.close_conn || result.nil?
          bufs[fd] = ""
          ok = write_response(net, fd, out, nil, close, now)
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if !ok || (close && !@writers.key?(fd))
          return
        end
      end
      # A route that already ran is never refused: its work is done.
      if result.nil? && pending[0] >= capacity
        File.delete(req.body_path) if req.body_path && File.exist?(req.body_path)
        ok = write_response(net, fd, SERVICE_UNAVAILABLE, nil, true, now)
        close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if !ok || !@writers.key?(fd)
        bufs[fd] = "" if bufs.key?(fd)
        return
      end
      if !err_out.empty? && !write_response(net, fd, err_out, nil, false, now)
        File.delete(req.body_path) if req.body_path && File.exist?(req.body_path)
        close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
        return
      end
      cid = conns[fd]
      pending[0] += 1
      in_flight[fd] = cid
      bufs[fd] = rest.empty? ? "" : rest.dup
      work_q << WorkItem.new(fd, cid, req, peer, result)
    end

    # A route on the loop holds up every other request on this process, so one that
    # takes longer than this is worth saying out loud, once per method and target so a
    # slow route cannot flood the log.
    LOOP_ROUTE_BUDGET = 0.010

    # What a client gets when a route fails outside Road's own error handling.
    ROUTE_FAILED = "HTTP/1.1 500 Internal Server Error\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"

    # Runs an on: :loop route here. nil means it raised past the router, as in the pool.
    # @rbs peer: String?
    def run_on_loop(req, peer)
      began = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = @handler.respond_isolated(req.method, req.target, req.headers, req.body, req.body_path, req.version, peer)
      warn_slow_loop_route(req, Process.clock_gettime(Process::CLOCK_MONOTONIC) - began)
      result
    rescue Exception => e # NotImplementedError, exit, ...: the loop serves everyone else too
      warn "road loop route: #{e.class}: #{e.message}"
      nil
    end

    def needs_pool?(result) = !(result.file_to_send.nil? && result.stream_to_send.nil? && result.events_to_send.nil? && result.upgrade_to.nil?)

    def warn_slow_loop_route(req, seconds)
      return if seconds < LOOP_ROUTE_BUDGET

      @slow_loop_routes ||= {}
      key = "#{req.method} #{req.target}"
      return if @slow_loop_routes.key?(key)

      @slow_loop_routes.clear if @slow_loop_routes.length >= 64 # a path per id would grow forever
      @slow_loop_routes[key] = true
      warn "road: on: :loop route #{key} took #{(seconds * 1000).round(1)} ms and held the event loop. " \
           "Move it to on: :pool, or do its slow work elsewhere."
    end

    def drain_ws_writes(net, bufs, seen, conns, in_flight, done_lock, ws_writes, now)
      frames = done_lock.synchronize do
        next nil if ws_writes.empty?

        batch = ws_writes.dup
        ws_writes.clear
        batch
      end
      return if frames.nil?

      frames.each do |frame|
        fd = frame.fd
        ack = frame.ack
        if conns[fd] != frame.conn_id
          ack << false if ack
          next
        end
        if ack && @stopping && now >= @stop_at
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
          ack << false
          next
        end
        seen[fd] = now
        if write_nonblock(net, fd, frame.bytes)
          if ack
            if @writers.key?(fd)
              @stream_waiters[fd] = ack
            else
              ack << true
            end
          end
        else
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
          ack << false if ack
        end
      end
    end

    # @rbs capacity: Integer
    def drain_done(net, bufs, seen, conns, in_flight, pending, capacity, work_q, done_lock, done, ws_writes, wake_w, loop_thread, now)
      items = done_lock.synchronize do
        next nil if done.empty?

        batch = done.dup
        done.clear
        batch
      end
      return if items.nil?

      items.each do |item|
        pending[0] -= 1
        fd = item.fd
        in_flight.delete(fd) if in_flight[fd] == item.conn_id
        next unless conns[fd] == item.conn_id

        seen[fd] = now
        close_after = item.close_conn && item.upgrade_to.nil? && item.events_to_send.nil?
        if item.out.empty? && item.file_to_send.nil?
          if @writers.key?(fd)
            @writers[fd].close_after = true if close_after
            next
          end
          if close_after
            close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
            next
          end
          advance_conn(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now)
          next
        end
        ok = write_response(net, fd, item.out, item.file_to_send, close_after, now, item.file_offset, item.file_length)
        unless ok
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
          next
        end
        upgrade = item.upgrade_to
        if upgrade && !@half_closed.key?(fd)
          writer = ThreadedWriter.new(self, net, done_lock, ws_writes, wake_w, loop_thread, item.conn_id)
          socket = WebSocket::Connection.new(writer, fd, upgrade, item.upgrade_protocol, @closed_fds)
          @websockets[fd] = socket
          rest = bufs[fd]
          bufs[fd] = ""
          begin
            socket.open
            socket.receive(rest) if rest && !rest.empty?
            note_tick(socket)
          rescue StandardError => e
            warn "websocket: #{e.class}: #{e.message}"
            close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
            next
          end
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if socket.closed? && !@writers.key?(fd)
          next
        end
        events = item.events_to_send
        if events && !@half_closed.key?(fd)
          writer = ThreadedWriter.new(self, net, done_lock, ws_writes, wake_w, loop_thread, item.conn_id)
          conn = Road::Events::Connection.new(writer, fd, events, chunked: item.events_chunked,
            keep_alive: item.events_keep_alive, last_event_id: item.events_last_id,
            closed_fds: @closed_fds)
          @sse[fd] = conn
          bufs[fd] = ""
          conn.open
          conn.close if @stopping && !conn.closed?
          note_tick(conn)
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if conn.closed? && !@writers.key?(fd)
          next
        end
        next if @writers.key?(fd)

        if item.close_conn
          close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
          next
        end
        advance_conn(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now)
      end
    end

    def reap_closed_threaded(net, bufs, seen, conns, in_flight, done_lock, ws_writes, now)
      until (fds = @closed_fds.take).empty?
        # A pool thread queues a socket's last frames before it marks it closed, so those
        # frames are here by now. Send them before closing anything.
        drain_ws_writes(net, bufs, seen, conns, in_flight, done_lock, ws_writes, now)
        # Skips what is gone already, or still sending: its outbox closes it once drained.
        fds.each { |fd| close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if closed_and_sent?(fd) }
      end
    end

    # @rbs capacity: Integer
    # @rbs fd: Integer
    def advance_conn(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now)
      cur = bufs[fd]
      if cur && !cur.empty?
        submit_next(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, cur, now)
        idle = conns.key?(fd) && !in_flight.key?(fd) && !@writers.key?(fd)
        close_threaded_conn(net, bufs, seen, conns, in_flight, fd) if idle && @half_closed.key?(fd)
      elsif @half_closed.key?(fd)
        close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
      elsif @stopping && !@spools.key?(fd) && !@writers.key?(fd) && !in_flight.key?(fd) && !@websockets.key?(fd) && !@sse.key?(fd)
        close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
      end
    end

    # @rbs capacity: Integer
    # @rbs fd: Integer
    def flush_writer_threaded(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now)
      outcome = flush_outbox(net, seen, fd, now)
      if outcome == :close
        close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
        return
      end
      return unless outcome == :drained

      waiter = @stream_waiters.delete(fd)
      if waiter
        waiter << true
        return
      end
      advance_conn(net, bufs, seen, conns, in_flight, pending, capacity, work_q, fd, now) unless in_flight.key?(fd)
    end

    def begin_stop_threaded(net, server, bufs, seen, conns, in_flight)
      net.unlisten
      begin
        server.close
      rescue StandardError
        nil
      end
      net.write_wait = @shutdown_timeout
      idle = []
      bufs.each do |fd, buf|
        idle << fd if !in_flight.key?(fd) && stop_connection_idle?(fd, buf)
      end
      idle.each { |fd| close_threaded_conn(net, bufs, seen, conns, in_flight, fd) }
    end

    # How long the worker waits, past the deadline, for the ensure blocks of streams it cut
    # off. Less than the second after which the parent kills it (stop_children).
    STREAM_GRACE = 0.5

    def finish_stop_threaded(net, bufs, seen, conns, in_flight, pending, work_q, pool, done_lock, ws_writes, wake_r, wake_w)
      @wake_w = -1
      work_q.close
      sweep_lingering(net, 0.0, true)
      bufs.keys.each { |fd| close_threaded_conn(net, bufs, seen, conns, in_flight, fd) }
      leftover = done_lock.synchronize do
        batch = ws_writes.dup
        ws_writes.clear
        @streams_closed = true
        batch
      end
      leftover.each { |frame| frame.ack << false if frame.ack }
      wait_for_streams(done_lock)
      pool.each(&:join) if pending[0] == 0
      Road::WakePipe.close(wake_r, wake_w)
    end

    def wait_for_streams(done_lock)
      limit = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STREAM_GRACE
      while done_lock.synchronize { @streams } > 0
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= limit

        sleep 0.01
      end
    end

    def sweep_idle_threaded(net, bufs, seen, conns, in_flight, done_lock, ws_writes, now)
      sweep_lingering(net, now)
      idle = []
      stalled = []
      seen.each do |fd, last|
        writer = @writers[fd]
        if !writer.nil? && now - writer.since >= @write_timeout
          stalled << fd
        elsif !in_flight.key?(fd) && connection_expired?(fd, last, now)
          idle << fd
        end
      end
      stalled.each { |fd| close_threaded_conn(net, bufs, seen, conns, in_flight, fd) }
      return if idle.empty?

      writing = idle.select { |fd| @writers.key?(fd) }
      drain_ws_writes(net, bufs, seen, conns, in_flight, done_lock, ws_writes, now)
      idle.each do |fd|
        next if !bufs.key?(fd) || (@writers.key?(fd) && !writing.include?(fd))

        close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
      end
    end

    # @rbs fd: Integer
    def close_threaded_conn(net, bufs, seen, conns, in_flight, fd)
      conns.delete(fd)
      in_flight.delete(fd)
      waiter = @stream_waiters.delete(fd)
      waiter << false if waiter
      close_conn(net, bufs, seen, fd)
    end
  end
end

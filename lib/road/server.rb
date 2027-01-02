# Road::Server: a plain-Ruby HTTP/1.1 keep-alive server for CRuby and Spinel native.
#
# One event loop per process, never a Thread, so Spinel links its single-threaded
# runtime. Native builds use epoll or kqueue and raw descriptors
# (lib/road/transport.rb); CRuby uses TCPSocket and IO.select. WORKERS forked
# processes share the listener.
#
#   Road::Server.from_env(App.handler).run   # BIND, PORT, WORKERS, IDLE_TIMEOUT
#
# The handler is any object with
#   respond(method, target, headers, body, out, body_path)  # append the HTTP response to out
#   file_to_send                                            # then: a file to stream, or nil
#   file_offset, file_length                                # optional: the slice of it to send
# where headers is the raw header block. Road apps pass App.handler, their router.
#
# Big bodies never sit whole in memory. A request body over SPOOL_AT bytes (1 MiB;
# env SPOOL_AT) goes to an owner-only temporary file as it arrives, and the handler gets
# its path (body ""); the file is removed after the response. A file response
# (send_file) is streamed from disk a chunk at a time after its head. Both collect
# garbage every Road::COLLECT_EVERY bytes (8 MiB). Writes are non-blocking: unsent bytes
# stay per connection until the socket is writable, so a slow reader never stalls others
# (a connection that makes no write progress for WRITE_STALL seconds is closed).
#
# Limits for a public box: a head over MAX_HEAD bytes gets 431, a body over
# MAX_BODY bytes (64 KiB; the MAX_BODY env var raises it, e.g. for uploads) gets 413, and a connection idle for IDLE_TIMEOUT seconds is
# closed.
#
# SIGTERM stops the server gracefully within SHUTDOWN_TIMEOUT seconds (5): each worker stops
# accepting, closes idle keep-alive connections, sends open WebSockets a 1001 close,
# finishes requests already being handled or still arriving (and file responses being
# read), and exits 0 when none is left or the deadline passes. At the deadline, what is
# left is cancelled: an unfinished upload never reaches the app and its temporary file is
# removed, and a client that stopped reading a download gets fewer bytes than its
# Content-Length. The parent kills a worker or job still running one second after the
# deadline. A repeated SIGTERM changes nothing. A worker or jobs process whose parent
# dies stops the same way. docs/operations.md has the details.
require "socket"
require_relative "../road"
require_relative "transport"

require_relative "websocket"
require_relative "events"

class Road
  def self.active_peer
    srv = Server.active
    srv ? srv.active_peer : nil
  end

  class Server
    @active = nil

    def self.active = @active

    def self.active=(srv)
      @active = srv
    end
    CONTINUE = "HTTP/1.1 100 Continue\r\n\r\n"
    BAD_REQUEST = "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    HEAD_TOO_LARGE = "HTTP/1.1 431 Request Header Fields Too Large\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    BODY_TOO_LARGE = "HTTP/1.1 413 Content Too Large\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    EXPECTATION_FAILED = "HTTP/1.1 417 Expectation Failed\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    SERVICE_UNAVAILABLE = "HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
    MAX_HEAD = 8192
    MAX_BODY = 65_536
    MAX_PIPELINE_BUF = 1024 * 1024 # cap unread pipelined bytes while a response or request is in flight
    BACKLOG = 1024     # the kernel caps it (somaxconn: 128 on macOS, 4096 on recent Linux)
    ACCEPT_BATCH = 256 # connections accepted per wake before serving ready sockets
    ACCEPT_PATIENCE = 0.003 # seconds a worker leaves a new connection to one that has fewer
    ACCEPT_PAUSE = 0.0001   # and how long it sleeps between looks when it has nothing else to do
    FILES_PAUSE = 0.01 # the same, when no open file is left for a new connection
    PAUSE_RETRY = 1.0 # seconds without ACCEPT_PAUSE once it took far longer than asked
    EVEN_WORKERS = 16 # up to this many workers share connections evenly (accept_quota)
    CONNECTION_CLOSE = /^connection:[^\r\n]*close/i

    # Parsed framing metadata from a request's headers.
    class Framing
      attr_reader :chunked, :length, :expect_continue, :error

      def initialize(chunked, length, expect_continue, error)
        @chunked = chunked
        @length = length
        @expect_continue = expect_continue
        @error = error
      end
    end

    # These run for every byte of every request's headers, so their types are declared: a
    # native build infers them from the whole program, and a library can blur them.

    # RFC 9110 section 5.6.2 token character (tchar).
    #: (Integer) -> bool
    def self.tchar?(b)
      return true if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)

      b == 33 || b == 35 || b == 36 || b == 37 || b == 38 || b == 39 || b == 42 ||
        b == 43 || b == 45 || b == 46 || b == 94 || b == 95 || b == 96 || b == 124 || b == 126
    end

    # True when str contains a LF byte not preceded by CR.
    #: (String) -> bool
    def self.bare_lf?(str)
      pos = 0
      while (lf = str.index("\n", pos))
        return true if lf == 0 || str.getbyte(lf - 1) != 13

        pos = lf + 1
      end
      false
    end

    # Strict HTTP/1.1 header/trailer field-line syntax: 1+ tchar, ":", value without
    # bare CR/LF or disallowed control bytes (RFC 9110 section 5.5).
    #: (String) -> bool
    def self.valid_field_line?(line)
      colon = line.index(":")
      return false if colon.nil? || colon == 0

      i = 0
      while i < colon
        return false unless tchar?(line.getbyte(i))

        i += 1
      end
      i = colon + 1
      len = line.bytesize
      while i < len
        b = line.getbyte(i)
        return false if (b < 32 && b != 9) || b == 127

        i += 1
      end
      true
    end

    # Parses Transfer-Encoding, Content-Length and Expect strictly to prevent request
    # smuggling. Returns Framing with error :bad (400), :expect (417), or nil.
    if RUBY_ENGINE != "spinel"
      # CONTROL is every byte valid_field_line? refuses in a value, except CR and LF.
      CONTROL = "\x00-\x08\x0b\x0c\x0e-\x1f\x7f".b.freeze
      FRAMING_FIELDS = %w[content-length transfer-encoding expect].freeze
      NO_BODY_FRAMING = Framing.new(false, 0, false, nil).freeze
      FIELD_NAMES = {} # names as clients spell them, already checked byte by byte
      FIELD_NAMES_LIMIT = 256

      # Whether headers are well formed and none of them changes how a body is read, which is
      # nearly every GET. It answers what the line-by-line pass below would, without reading
      # each byte in Ruby. False only means: take that pass. Compiled, the pass is fast.
      def self.plain_head?(headers)
        return false if headers.empty? || headers.count(CONTROL) > 0

        lines = headers.split("\r\n", -1)
        return false if headers.count("\r\n") != (lines.length - 1) * 2 # a CR or LF on its own

        lines.each do |line|
          colon = line.index(":")
          return false if colon.nil?

          name = line.byteslice(0, colon)
          next if FIELD_NAMES.key?(name)
          return false if FRAMING_FIELDS.include?(name.downcase) || !valid_field_line?(line)

          FIELD_NAMES[name] = true if FIELD_NAMES.length < FIELD_NAMES_LIMIT && name.bytesize <= 64
        end
        true
      rescue ArgumentError, Encoding::CompatibilityError
        false # bytes that are not valid in the String's encoding
      end
    end

    #: (String, String) -> Framing
    def self.parse_framing(headers, version)
      return NO_BODY_FRAMING if RUBY_ENGINE != "spinel" && plain_head?(headers)

      seen_cl = false
      seen_te = false
      chunked = false
      length = 0
      expect_continue = false
      expect_bad = false
      unless headers.empty?
        headers.split("\r\n", -1).each do |line|
          return Framing.new(false, 0, false, :bad) if line.include?("\r") || line.include?("\n")
          return Framing.new(false, 0, false, :bad) unless valid_field_line?(line)

          colon = line.index(":")
          name = line.byteslice(0, colon).downcase
          val = line.byteslice(colon + 1, line.bytesize - colon - 1)
          if name == "content-length"
            return Framing.new(false, 0, false, :bad) if seen_cl || seen_te

            seen_cl = true
            digits = val[/\A[ \t]*(\d+)[ \t]*\z/, 1]
            return Framing.new(false, 0, false, :bad) if digits.nil? || digits.bytesize > 18

            length = digits.to_i
          elsif name == "transfer-encoding"
            return Framing.new(false, 0, false, :bad) if seen_te || seen_cl
            return Framing.new(false, 0, false, :bad) unless version == "HTTP/1.1"
            return Framing.new(false, 0, false, :bad) unless val.match?(/\A[ \t]*chunked[ \t]*\z/i)

            seen_te = true
            chunked = true
          elsif name == "expect"
            if val.match?(/\A[ \t]*100-continue[ \t]*\z/i)
              expect_continue = true
            else
              expect_bad = true
            end
          end
        end
      end
      return Framing.new(false, 0, false, :expect) if expect_bad

      Framing.new(chunked, length, expect_continue, nil)
    end

    #: (String) -> bool
    def self.close_requested?(headers) = headers.match?(CONNECTION_CLOSE)

    # Returns response with "connection: close" added to its headers when absent.
    #: (String) -> String
    def self.with_close_header(response)
      sep = response.index("\r\n\r\n")
      return response if sep.nil?

      head = response.byteslice(0, sep)
      return response if head.match?(/^connection:/i)

      head + "\r\nconnection: close" + response.byteslice(sep, response.bytesize - sep)
    end

    SHUTDOWN_TIMEOUT = 5.0
    LINGER = 30.0     # seconds a client may go on sending after the last answer before the socket closes,
    LINGER_IDLE = 5.0 # and seconds without a byte from it
    WRITE_STALL = 5.0 # seconds a pending write may make no progress before closing the socket

    def self.threaded_supported? = false

    # Builds a server from BIND, PORT, WORKERS, IDLE_TIMEOUT, MAX_BODY, SPOOL_AT,
    # SHUTDOWN_TIMEOUT, THREADS, QUEUE_LIMIT and WRITE_TIMEOUT in ENV.
    def self.from_env(handler)
      new(handler, ENV.fetch("BIND", "127.0.0.1"), ENV.fetch("PORT", "4592").to_i,
        ENV.fetch("WORKERS", "1").to_i, ENV.fetch("IDLE_TIMEOUT", "10").to_f,
        ENV.fetch("MAX_BODY", MAX_BODY.to_s).to_i, Road::SPOOL_AT,
        ENV.fetch("SHUTDOWN_TIMEOUT", SHUTDOWN_TIMEOUT.to_s).to_f,
        ENV.fetch("THREADS", "0").to_i, ENV.fetch("QUEUE_LIMIT", "0").to_i,
        ENV.fetch("WRITE_TIMEOUT", WRITE_STALL.to_s).to_f)
    end

    def initialize(handler, host, port, workers, idle_timeout = 10.0, max_body = MAX_BODY, spool_at = Road::SPOOL_AT,
                   shutdown_timeout = SHUTDOWN_TIMEOUT, threads = 0, queue_limit = 0, write_timeout = WRITE_STALL)
      raise ArgumentError, "THREADS must be a non-negative Integer" unless threads.is_a?(Integer) && threads >= 0
      raise ArgumentError, "THREADS=#{threads} requires `require \"road/threads\"`" if threads > 0 && !Server.threaded_supported?
      # Another handler may keep a response's file on itself, where threads would mix them up.
      raise ArgumentError, "THREADS=#{threads} needs an app's handler (App.handler)" if threads > 0 && !handler.is_a?(Road::Router)

      @handler = handler
      @want_peer = handler.is_a?(Road::Router) && handler.wants_remote_addr?
      handler.server_max_body = max_body if handler.is_a?(Road::Router)
      @host = host
      @port = port
      @workers = workers
      @idle_timeout = idle_timeout
      @max_body = max_body
      @spool_at = spool_at
      plimit = MAX_HEAD + max_body
      plimit = MAX_HEAD * 2 if plimit < MAX_HEAD * 2
      plimit = MAX_PIPELINE_BUF if plimit > MAX_PIPELINE_BUF
      @pipeline_limit = plimit
      @threads = threads
      @queue_limit = if queue_limit > 0
                       queue_limit
                     else
                       (if threads > 0
                          threads * 32 > 256 ? threads * 32 : 256
                        else
                          0
                        end)
                     end
      @jobs = []
      @cached_gets = []
      @peers = {} # fd => client IP (or "" when unknown), cached for the connection's life
      @active_fd = -1
      @websockets = {}
      @sse = {}
      @closed_fds = ClosedFds.new(self)
      @writers = {} # fd => Outbox, for responses, file streams, WebSockets and SSE waiting for socket space
      @half_closed = {} # fd => true once the client has sent its last byte
      @refused = {}      # fd => true once a request on it was refused before its end
      @lingering = {}    # fd => when a client that gets no more answers last sent something (see linger)
      @linger_until = {} # fd => when to stop waiting for it
      @upgrade = nil
      @upgrade_protocol = nil
      @events = nil
      @events_chunked = true
      @events_keep_alive = Road::Events::DEFAULT_KEEP_ALIVE
      @events_last_id = nil
      @parsed = nil
      @spools = {}    # fd => Spool or ChunkedBody, for bodies still arriving
      @continued = {} # fd => true once 100 Continue was sent for a pending Content-Length body
      @file = nil     # set by drain when a response's file must be streamed next
      @file_offset = 0
      @file_length = -1
      @stream = nil
      @stream_chunked = true
      @shutdown_timeout = shutdown_timeout
      @write_timeout = write_timeout
      @stopping = false # set by SIGTERM
      @stop_at = 0.0    # the deadline, set with @stopping
      @net = nil        # the event loop's transport, woken by SIGTERM
      @wake_w = -1      # wake-up pipe write fd when road/threads is active
      @parent = 0       # in a forked worker or jobs process, the parent's pid
      @inboxes = []     # Road.broadcast: one inbox per worker, when forked
      @outboxes = []
      @inbox = -1       # this worker's
      @tick_at = 0.0    # the next WebSocket or SSE tick/keep-alive, 0 when none
      @out_of_files = false # said once
      @broken_lookups = {} # cached_get prefixes whose lookup raised, already reported
      @accept_since = 0.0 # when this worker first left a waiting connection to another
      @no_pause_until = 0.0 # when accept_pause may sleep again
      @counts = nil # WorkerCounts, when forked workers share connections evenly
      @worker_index = 0
      @counted = 0
    end

    # Runs the block every seconds, first after that long, in one process of its own beside
    # the workers: a job may block (an HTTP call, a slow query) without holding up requests,
    # and it runs once however many workers there are. An error it raises goes to stderr and
    # the job runs again next time. Call it before run:
    #
    #   server = Road::Server.from_env(App.handler)
    #   server.every(300) { Payments.refresh_open }
    #   server.run
    #
    # The process is forked, so it shares no memory with the workers: pass results through
    # the database. Open a SQLite connection after the fork (lazily), never before it.
    def every(seconds, &block)
      @jobs << Job.new(seconds, block)
      self
    end

    # Answers a GET or HEAD whose target starts with prefix from the event loop,
    # before dispatch, skipping filters, the router and (with THREADS) the pool.
    # The block gets a bare Road::Request and Road::Response and must verify access
    # itself: no session is loaded and no before/around filter runs. Return true once
    # the response is complete, false or nil to let the request take the normal path.
    #
    #   server.cached_get("/assets/") { |request, response| Assets.serve(request, response) }
    #
    # The reply must be a plain 200 with no cookie, file, stream or upgrade. A lookup
    # that raises is treated as a miss. See Road::PageCache#loop_entry for serving
    # kept pages this way.
    def cached_get(prefix, &lookup)
      raise ArgumentError, "cached_get needs a lookup" unless lookup

      @cached_gets << CachedGet.new(prefix, lookup)
      self
    end

    CachedGet = Struct.new(:prefix, :lookup)

    # @rbs peer: String?
    def cached_reply(parsed, peer)
      method = parsed.method
      return nil unless (method == "GET" || method == "HEAD") && parsed.body_path.nil? && parsed.body.empty?
      return nil if parsed.close_header || parsed.version != "HTTP/1.1"

      # Every matching prefix is tried, in the order registered, so a lookup for a
      # narrower path still runs when a wider one declined the request.
      prefix = ""
      @cached_gets.each do |entry|
        next unless parsed.target.start_with?(entry.prefix)

        prefix = entry.prefix
        reply = @handler.cached_reply_for(method, parsed.target, parsed.headers, peer, entry.lookup)
        return reply if reply
      end
      nil
    rescue StandardError => e
      # A broken lookup must not take down the loop or send a partial answer. The whole
      # request takes the normal path: later prefixes are not tried after a raise. It answers
      # correctly and slowly, so say so, once for each prefix.
      unless @broken_lookups.key?(prefix)
        @broken_lookups[prefix] = true
        warn "road: the cached_get lookup for #{prefix} raised #{e.class}: #{e.message}. Its requests take the normal route."
      end
      nil
    end

    # A block to run every so many seconds.
    class Job
      attr_reader :due

      def initialize(seconds, block)
        @seconds = seconds
        @block = block
        @due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      end

      def run
        @block.call
      rescue StandardError => e
        warn "job every #{@seconds}s: #{e.message} (#{e.class})"
      ensure
        @due = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @seconds
      end
    end

    # A request body on its way into a temporary file.
    class Spool
      attr_reader :path, :method, :target, :headers, :remaining, :version

      def initialize(method, target, headers, length, version = "HTTP/1.1")
        @method = method
        @target = target
        @headers = headers
        @remaining = length
        @version = version
        @path = Road.temp_path("body")
        @io = Road.create_temp(@path)
        @moved = 0
      end

      # Writes what belongs to the body and returns the bytes after it.
      def feed(bytes)
        take = bytes.bytesize < @remaining ? bytes.bytesize : @remaining
        Road.write_all(@io, take == bytes.bytesize ? bytes : bytes.byteslice(0, take)) if take > 0
        @remaining -= take
        @moved = Road.collect_every(@moved + take)
        take == bytes.bytesize ? "" : bytes.byteslice(take, bytes.bytesize - take)
      end

      def done? = @remaining == 0
      def error = nil
      def body = ""
      def close = @io.close

      def discard
        begin
          @io.close
        rescue StandardError
          nil
        end
        File.delete(@path) if File.exist?(@path)
      end
    end

    # Streaming RFC 9112 chunked transfer-coding decoder beside Spool.
    # Decodes into memory up to spool_at, then spills into an owner-only temporary file,
    # enforcing the decoded body limit as bytes arrive. Trailers are validated up to
    # MAX_HEAD and dropped (never merged into request headers).
    class ChunkedBody
      MAX_CHUNK_LINE = MAX_HEAD
      MAX_HEX_DIGITS = 15 # fits comfortably in a signed 64-bit Integer without overflow

      attr_reader :path, :method, :target, :headers, :error

      # Parses "chunk-size [ chunk-ext ]" (without CRLF). Returns size >= 0, or -1 if invalid.
      def self.parse_size_line(line)
        len = line.bytesize
        return -1 if len == 0

        semi = line.index(";")
        if semi
          return -1 unless valid_chunk_ext?(line, semi)

          end_hex = semi
          end_hex -= 1 while end_hex > 0 && ((b = line.getbyte(end_hex - 1)) == 32 || b == 9)
        else
          end_hex = len
        end
        return -1 if end_hex == 0 || end_hex > MAX_HEX_DIGITS

        val = 0
        i = 0
        while i < end_hex
          b = line.getbyte(i)
          if b >= 48 && b <= 57
            digit = b - 48
          elsif b >= 65 && b <= 70
            digit = b - 55
          elsif b >= 97 && b <= 102
            digit = b - 87
          else
            return -1
          end
          val = (val << 4) | digit
          i += 1
        end
        val
      end

      # Validates RFC 9112 section 7.1.1 chunk-ext starting at the first ";".
      def self.valid_chunk_ext?(line, pos)
        len = line.bytesize
        while pos < len
          pos += 1 while pos < len && ((b = line.getbyte(pos)) == 32 || b == 9)
          return false if pos >= len || line.getbyte(pos) != 59 # ";"

          pos += 1
          pos += 1 while pos < len && ((b = line.getbyte(pos)) == 32 || b == 9)
          name_start = pos
          pos += 1 while pos < len && Server.tchar?(line.getbyte(pos))
          return false if pos == name_start

          after_name = pos
          pos += 1 while pos < len && ((b = line.getbyte(pos)) == 32 || b == 9)
          if pos < len && line.getbyte(pos) == 61 # "="
            pos += 1
            pos += 1 while pos < len && ((b = line.getbyte(pos)) == 32 || b == 9)
            return false if pos >= len

            if line.getbyte(pos) == 34 # '"'
              pos += 1
              closed = false
              while pos < len
                b = line.getbyte(pos)
                pos += 1
                if b == 34
                  closed = true
                  break
                elsif b == 92 # "\\"
                  return false if pos >= len

                  eb = line.getbyte(pos)
                  return false unless eb == 9 || (eb >= 32 && eb <= 126) || eb >= 128

                  pos += 1
                else
                  return false unless b == 9 || (b >= 32 && b <= 126) || b >= 128
                end
              end
              return false unless closed
            else
              val_start = pos
              pos += 1 while pos < len && Server.tchar?(line.getbyte(pos))
              return false if pos == val_start
            end
          elsif pos < len && line.getbyte(pos) != 59
            return false
          elsif pos == len && pos != after_name
            return false
          end
        end
        true
      end

      def initialize(method, target, headers, limit, spool_at)
        @method = method
        @target = target
        @headers = headers
        @limit = limit
        @spool_at = spool_at
        @state = 0 # 0:size, 1:data, 2:data_cr, 3:data_lf, 4:trailers, 5:done, 6:error
        @error = nil
        @chunk_left = 0
        @total = 0
        @buf = +"".b
        @path = nil
        @io = nil
        @moved = 0
        @line = +"".b
        @pending_cr = false
        @trailer_bytes = 0
      end

      def done? = @state == 5
      def body = @path ? "" : @buf
      def version = "HTTP/1.1" # chunked framing is refused on HTTP/1.0

      # Consumes chunked bytes and returns any trailing bytes after the terminating CRLF.
      def feed(bytes)
        bytes = bytes.b unless bytes.encoding == Encoding::BINARY
        pos = 0
        len = bytes.bytesize
        while pos < len && @state < 5
          if @state == 0
            nxt = read_line_step(bytes, pos, len, MAX_CHUNK_LINE)
            return "" if nxt == -1
            return fail_with(BAD_REQUEST) if nxt == -2

            pos = nxt
            size = ChunkedBody.parse_size_line(@line)
            @line.clear
            return fail_with(BAD_REQUEST) if size < 0

            if size == 0
              @state = 4
              @pending_cr = false
              @trailer_bytes = 0
            else
              return fail_with(BODY_TOO_LARGE) if size > @limit - @total

              @chunk_left = size
              @state = 1
            end
          elsif @state == 1
            avail = len - pos
            take = avail < @chunk_left ? avail : @chunk_left
            slice = pos == 0 && take == len ? bytes : bytes.byteslice(pos, take)
            append_data(slice, take)
            @total += take
            @chunk_left -= take
            pos += take
            @state = 2 if @chunk_left == 0
          elsif @state == 2
            return fail_with(BAD_REQUEST) unless bytes.getbyte(pos) == 13

            pos += 1
            @state = 3
          elsif @state == 3
            return fail_with(BAD_REQUEST) unless bytes.getbyte(pos) == 10

            pos += 1
            @state = 0
            @line.clear
            @pending_cr = false
          else
            budget = MAX_HEAD - @trailer_bytes
            nxt = read_line_step(bytes, pos, len, budget)
            return "" if nxt == -1
            return fail_with(BAD_REQUEST) if nxt == -2

            pos = nxt
            if @line.empty?
              @state = 5
            else
              @trailer_bytes += @line.bytesize + 2
              return fail_with(BAD_REQUEST) if @trailer_bytes > MAX_HEAD
              return fail_with(BAD_REQUEST) unless Server.valid_field_line?(@line)

              @line.clear
            end
          end
        end
        return "" if @state != 5 || pos >= len

        bytes.byteslice(pos, len - pos)
      end

      def close
        io = @io
        return unless io

        io.close
        @io = nil
      end

      def discard
        io = @io
        if io
          begin
            io.close
          rescue StandardError
            nil
          end
          @io = nil
        end
        path = @path
        File.delete(path) if path && File.exist?(path)
      end

      private

      def fail_with(response)
        @state = 6
        @error = response
        ""
      end

      def append_data(slice, take)
        if @io.nil? && @total + take > @spool_at
          @path = Road.temp_path("body")
          @io = Road.create_temp(@path)
          Road.write_all(@io, @buf) unless @buf.empty?
          @buf.clear
        end
        io = @io
        if io
          Road.write_all(io, slice)
          @moved = Road.collect_every(@moved + take)
        else
          @buf << slice
        end
      end

      # Reads bytes into @line until CRLF. Returns new pos >= 0 when a line finished,
      # -1 when more bytes are needed, or -2 on bare CR/LF or line > max_len.
      def read_line_step(bytes, pos, len, max_len)
        if @pending_cr
          return -2 unless bytes.getbyte(pos) == 10

          @pending_cr = false
          return pos + 1
        end
        cr = bytes.index("\r", pos)
        lf = bytes.index("\n", pos)
        if cr.nil? && lf.nil?
          add = len - pos
          return -2 if @line.bytesize + add > max_len

          @line << (pos == 0 ? bytes : bytes.byteslice(pos, add))
          return -1
        end
        return -2 if lf && (cr.nil? || lf < cr)

        add = cr - pos
        return -2 if @line.bytesize + add > max_len

        @line << bytes.byteslice(pos, add) if add > 0
        if cr + 1 == len
          @pending_cr = true
          return -1
        end
        return -2 unless bytes.getbyte(cr + 1) == 10

        cr + 2
      end
    end

    # Unsent bytes and an optional streaming file for one connection.
    # Allocated only when a non-blocking send cannot finish at once or a file streams.
    class Outbox
      MAX_BUFFER = 4 * 1024 * 1024 # unsent WebSocket/SSE frames; a response is never refused
      SLICE = 256 * 1024

      attr_reader :since
      attr_accessor :close_after, :file

      def initialize(now)
        @chunks = []
        @offset = 0 # bytes of the first chunk already sent
        @buffered = 0
        @file = nil
        @close_after = false
        @since = now
      end

      # Queues a response, which is in memory already, whatever its size. sent: the bytes
      # of it that went out before this outbox existed.
      def push(bytes, sent = 0)
        return if bytes.bytesize == sent

        @offset = sent if @chunks.empty?
        @chunks << bytes
        @buffered += bytes.bytesize - sent
      end

      # Queues a WebSocket or SSE frame; false when the reader is too far behind.
      def append(bytes, sent = 0)
        return false if @buffered + bytes.bytesize - sent > MAX_BUFFER

        push(bytes, sent)
        true
      end

      # Flushes as many bytes as the socket accepts without blocking.
      # Returns :done, :more (try again when writable), or :closed (peer gone).
      def flush(net, fd, now)
        loop do
          if @chunks.empty?
            file = @file
            return :done unless file

            chunk = file.read
            if chunk.nil?
              @file = nil
              return :done
            end
            push(chunk)
          end
          head = @chunks[0]
          left = head.bytesize - @offset
          # A slice at a time: copying all that is left on every write would cost
          # gigabytes for a large response.
          part = if @offset == 0 && left <= SLICE
                   head
                 else
                   head.byteslice(@offset, left < SLICE ? left : SLICE)
                 end
          n = net.try_write(fd, part)
          return :closed if n < 0
          return :more if n == 0

          @since = now
          @buffered -= n
          @offset += n
          if n == left
            @chunks.shift
            @offset = 0
          elsif n < part.bytesize
            return :more
          end
        end
      end

      def discard
        @chunks.clear
        @offset = 0
        @buffered = 0
        file = @file
        file&.close
        @file = nil
      end
    end

    # Routes WebSocket and SSE writes through the server's non-blocking outbox.
    class ServerWriter
      def initialize(server, net)
        @server = server
        @net = net
      end

      def write(fd, str) = @server.write_nonblock(@net, fd, str)
    end

    # The descriptors of WebSocket and SSE connections closed since the event loop last
    # looked, so finding them costs nothing for those that stay open. A connection adds
    # its own from whichever thread closed it, after queueing its last bytes. An entry is
    # only a hint: by the time the loop takes it, the descriptor may be another client's.
    class ClosedFds
      NONE = Array.new(0, 0).freeze

      def initialize(server)
        @server = server
        @lock = Road::Lock.new
        @fds = []
      end

      # @rbs fd: Integer
      def add(fd)
        first = false
        @lock.synchronize do
          first = @fds.empty?
          @fds << fd
        end
        @server.wake_to_reap if first
        nil
      end

      # Those added since the last call, oldest first.
      # @rbs return: Array[Integer]
      def take
        taken = NONE
        @lock.synchronize do
          unless @fds.empty?
            taken = @fds
            @fds = []
          end
        end
        taken
      end
    end

    # A complete parsed HTTP request ready to dispatch (inline or on a pool thread).
    class ParsedRequest
      attr_reader :method, :target, :headers, :body, :body_path, :close_conn, :version, :close_header

      def initialize(method, target, headers, body, body_path, close_conn, version = "HTTP/1.1", close_header = false)
        @method = method
        @target = target
        @headers = headers
        @body = body
        @body_path = body_path
        @close_conn = close_conn
        @version = version
        @close_header = close_header
      end
    end

    # Parses the next complete request (head plus Content-Length body or finished spool)
    # from buf. Sets @parsed and returns remaining bytes; returns remaining bytes with
    # @parsed = nil when more data is needed; appends an error response to out and returns
    # nil when the request is rejected and the connection must close.
    # @rbs fd: Integer
    # @rbs buf: String
    # @rbs out: String
    def parse_one(fd, buf, out)
      @parsed = nil
      loop do
        spool = @spools[fd]
        if spool
          buf = spool.feed(buf)
          if (err = spool.error)
            @spools.delete(fd)
            spool.discard
            return reject(fd, out, err)
          end
          return buf unless spool.done?

          @spools.delete(fd)
          spool.close
          @parsed = ParsedRequest.new(spool.method, spool.target, spool.headers, spool.body, spool.path,
            Server.close_requested?(spool.headers), spool.version)
          return buf
        end
        head_end = buf.index("\r\n\r\n")
        if head_end.nil?
          return reject(fd, out, BAD_REQUEST) if Server.bare_lf?(buf)

          return buf.bytesize > MAX_HEAD ? reject(fd, out, HEAD_TOO_LARGE) : buf
        end
        return reject(fd, out, HEAD_TOO_LARGE) if head_end > MAX_HEAD

        line_end = buf.index("\r\n")
        request_line = buf.byteslice(0, line_end)
        return reject(fd, out, BAD_REQUEST) if request_line.include?("\n") || request_line.include?("\r")

        method, target, version = request_line.split(" ", 3)
        if method.nil? || target.nil? || version.nil? || method.empty? || target.empty? ||
           !version.match?(%r{\AHTTP/\d+\.\d+\z})
          return reject(fd, out, BAD_REQUEST)
        end

        headers = buf.byteslice(line_end + 2, head_end - line_end - 2) || ""
        framing = Server.parse_framing(headers, version)
        return reject(fd, out, BAD_REQUEST) if framing.error == :bad
        return reject(fd, out, EXPECTATION_FAILED) if framing.error == :expect

        # The matched route's max_body, else MAX_BODY: decided before buffering or spooling.
        # Without a body there is nothing to limit, so the route is not looked up here.
        limit = -1
        if framing.chunked || framing.length > 0
          limit = @handler.is_a?(Road::Router) ? @handler.body_limit(method, target, @max_body) : @handler.body_limit(method, target)
        end
        limit = @max_body if limit < 0
        return reject(fd, out, BODY_TOO_LARGE) if !framing.chunked && framing.length > limit

        # Expect: 100-continue (HTTP/1.1 only, when a body is expected):
        # answer 100 Continue only after headers pass size and route checks.
        if framing.expect_continue && version == "HTTP/1.1" && (framing.chunked || framing.length > 0)
          if @handler.respond_to?(:route_exists?) && !@handler.route_exists?(method, target)
            @continued.delete(fd)
            @parsed = ParsedRequest.new(method, target, headers, "", nil, true, version, true)
            return ""
          end
          unless @continued.key?(fd)
            out << CONTINUE
            @continued[fd] = true unless framing.chunked || framing.length > @spool_at
          end
        end

        body_start = head_end + 4
        if framing.chunked
          @spools[fd] = ChunkedBody.new(method, target, headers, limit, @spool_at)
          buf = buf.byteslice(body_start, buf.bytesize - body_start) || ""
          next
        end
        length = framing.length
        if length > @spool_at
          @spools[fd] = Spool.new(method, target, headers, length, version)
          buf = buf.byteslice(body_start, buf.bytesize - body_start) || ""
          next
        end
        return buf if buf.bytesize < body_start + length

        @continued.delete(fd)
        body = buf.byteslice(body_start, length)
        rest = buf.byteslice(body_start + length, buf.bytesize)
        @parsed = ParsedRequest.new(method, target, headers, body, nil, Server.close_requested?(headers), version)
        return rest
      end
    end

    # Serves every complete request (head plus Content-Length body) in buf, appending
    # the responses to out. Returns the bytes of an unfinished request, or nil when
    # the connection must close. It stops after a response whose body streams (@file,
    # @stream) or upgrades (@upgrade, @events), returning the bytes after it.
    def drain(fd, buf, out)
      loop do
        buf = parse_one(fd, buf, out)
        req = @parsed
        return buf if req.nil?

        @parsed = nil
        unless @cached_gets.empty?
          reply = cached_reply(req, peer_for(@net, fd))
          if reply
            out << reply
            # As the normal path does below: a client that asked to close gets no
            # further replies on this connection, and waits for none.
            return nil if req.close_conn

            next
          end
        end
        if req.close_header
          single = +""
          respond_once(fd, req, single)
          out << Server.with_close_header(single)
        else
          respond_once(fd, req, out)
        end
        File.delete(req.body_path) if req.body_path && File.exist?(req.body_path)
        capture_pending(req.version)
        return buf if @upgrade || @events
        return nil if req.close_conn || (@stream && !@stream_chunked)
        return buf if @file || @stream
      end
    end

    # @rbs version: String
    def capture_pending(version)
      @file = @handler.file_to_send
      @file_offset = @file && @handler.respond_to?(:file_offset) ? @handler.file_offset : 0
      @file_length = @file && @handler.respond_to?(:file_length) ? @handler.file_length : -1
      @stream = @handler.respond_to?(:stream_to_send) ? @handler.stream_to_send : nil
      @stream_chunked = version != "HTTP/1.0"
      @events = @handler.respond_to?(:events_to_send) ? @handler.events_to_send : nil
      @events_chunked = version != "HTTP/1.0"
      if @events
        @events_keep_alive = @handler.events_keep_alive
        @events_last_id = @handler.events_last_id
      end
      @upgrade = @handler.respond_to?(:upgrade_to) ? @handler.upgrade_to : nil
      @upgrade_protocol = @handler.respond_to?(:upgrade_protocol) ? @handler.upgrade_protocol : nil
    end

    # Serves what arrived on fd: drains it, writes responses non-blockingly, streams any
    # file or block response, hands off upgrades/SSE, and drains again after streamed bodies.
    # Returns the bytes kept for later, or nil when the connection must close.
    # @rbs fd: Integer
    # @rbs data: String
    # @rbs now: Float
    def serve_bytes(net, fd, data, now)
      out = +""
      rest = drain(fd, data, out)
      ok = true
      while true
        file = @file
        file_offset = @file_offset
        file_length = @file_length
        @file = nil
        @file_offset = 0
        @file_length = -1
        stream = @stream
        @stream = nil
        chunked = @stream_chunked
        close_after = rest.nil?
        if stream
          ok = net.write(fd, out) if ok && !out.empty?
          ok = stream_response(net, fd, stream, chunked) if ok
          break unless ok && rest && !rest.empty?
        else
          ok = write_response(net, fd, out, file, close_after, now, file_offset, file_length) if ok && (!out.empty? || file)
          break unless ok
          break if @upgrade || @events # head may still be draining; frames queue behind it
          # If bytes or a file are still draining, keep remaining pipelined bytes until writable.
          return rest || "" if @writers.key?(fd)
          break unless file && rest && !rest.empty?
        end
        out = +""
        rest = drain(fd, rest, out)
      end
      upgrade = @upgrade
      protocol = @upgrade_protocol
      @upgrade = nil
      @upgrade_protocol = nil
      if ok && upgrade
        socket = WebSocket::Connection.new(ServerWriter.new(self, net), fd, upgrade, protocol, @closed_fds)
        @websockets[fd] = socket
        socket.open
        socket.receive(rest) if rest && !rest.empty?
        note_tick(socket)
        return socket.closed? && !@writers.key?(fd) ? nil : ""
      end
      events = @events
      @events = nil
      if ok && events
        conn = Road::Events::Connection.new(ServerWriter.new(self, net), fd, events, chunked: @events_chunked,
          keep_alive: @events_keep_alive, last_event_id: @events_last_id,
          closed_fds: @closed_fds)
        @sse[fd] = conn
        conn.open
        conn.close if @stopping && !conn.closed?
        note_tick(conn)
        return conn.closed? && !@writers.key?(fd) ? nil : ""
      end
      ok ? rest : nil
    rescue StandardError => e
      raise e unless @websockets.key?(fd)

      warn "websocket: #{e.class}: #{e.message}"
      nil
    end

    # Runs a route's stream block after its headers went out. Chunked on HTTP/1.1,
    # raw until close on HTTP/1.0. False on disconnect, stall, shutdown deadline or error
    # (never writes the terminating chunk so the client sees an incomplete body).
    def stream_response(net, fd, block, chunked)
      out = Road::StreamWriter.new(->(bytes) { bytes.is_a?(String) && write_stream_chunk(net, fd, bytes, chunked) })
      block.call(out)
      return true unless chunked

      if @stopping
        left = @stop_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return false if left <= 0

        net.write_wait = left
      end
      net.write(fd, "0\r\n\r\n")
    rescue Road::StreamClosed
      false
    rescue Road::Halt => e
      warn "stream: halt after headers sent (#{e.message})"
      false
    rescue StandardError => e
      warn "stream: #{e.message} (#{e.class})"
      false
    end

    def write_stream_chunk(net, fd, bytes, chunked)
      if @stopping
        left = @stop_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return false if left <= 0

        net.write_wait = left
      end
      if chunked
        if bytes.bytesize <= 4096
          net.write(fd, "#{bytes.bytesize.to_s(16)}\r\n".b << bytes.b << "\r\n".b)
        else
          net.write(fd, "#{bytes.bytesize.to_s(16)}\r\n") && net.write(fd, bytes) && net.write(fd, "\r\n")
        end
      else
        net.write(fd, bytes)
      end
    end

    # @rbs fd: Integer
    # @rbs return: String?
    def lookup_peer(net, fd)
      held = @peers[fd]
      if held.nil?
        held = (net ? net.peer(fd) : nil) || ""
        @peers[fd] = held if net
      end
      held.empty? ? nil : held
    end

    # @rbs return: String?
    def active_peer
      fd = @active_fd
      return nil if fd < 0

      lookup_peer(@net, fd)
    end

    # @rbs fd: Integer
    # @rbs return: String?
    def peer_for(net, fd)
      return nil unless @want_peer

      lookup_peer(net, fd)
    end

    # Only an app that trusts proxies by address gets the client's address eagerly;
    # other handlers resolve it lazily through Road.active_peer only if client_ip or
    # req.remote_addr is called, with zero cost for other requests.
    def respond_once(fd, req, out)
      if @want_peer
        @handler.respond(req.method, req.target, req.headers, req.body, out, req.body_path, req.version, peer_for(@net, fd))
      else
        @active_fd = fd
        Server.active = self
        begin
          @handler.respond(req.method, req.target, req.headers, req.body, out, req.body_path, req.version)
        ensure
          @active_fd = -1
          Server.active = nil
        end
      end
    end

    # Writes a response (and optional file) non-blockingly. Returns false when the peer
    # went away or the connection should close immediately.
    # @rbs fd: Integer
    # @rbs bytes: String
    # @rbs close_after: bool
    # @rbs now: Float
    # @rbs file_offset: Integer
    # @rbs file_length: Integer
    def write_response(net, fd, bytes, file, close_after, now, file_offset = 0, file_length = -1)
      writer = @writers[fd]
      if writer.nil? && file.nil? && !bytes.empty?
        n = net.try_write(fd, bytes)
        return false if n < 0
        return true if n == bytes.bytesize

        writer = Outbox.new(now)
        writer.push(bytes, n)
        writer.close_after = close_after
        @writers[fd] = writer
        net.watch_write(fd)
        return true
      end
      if writer.nil?
        writer = Outbox.new(now)
        writer.push(bytes)
        writer.file = Road::Chunks.new("", file, true, file_offset, file_length) if file
        writer.close_after = close_after
        state = writer.flush(net, fd, now)
        if state == :closed
          writer.discard
          return false
        end
        if state == :more
          @writers[fd] = writer
          net.watch_write(fd)
        end
        return true
      end
      writer.push(bytes)
      writer.file = Road::Chunks.new("", file, true, file_offset, file_length) if file
      writer.close_after = true if close_after
      true
    end

    # Non-blocking write for WebSocket frames: fast path sends immediately; partial or
    # EAGAIN writes queue in @writers[fd] up to Outbox::MAX_BUFFER.
    # @rbs fd: Integer
    # @rbs str: String
    def write_nonblock(net, fd, str)
      return true if str.empty?

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      writer = @writers[fd]
      if writer.nil?
        n = net.try_write(fd, str)
        return false if n < 0
        return true if n == str.bytesize

        writer = Outbox.new(now)
        return false unless writer.append(str, n)

        @writers[fd] = writer
        net.watch_write(fd)
        return true
      end
      writer.append(str) ? true : false
    end

    # Advances the pending outbox for fd. Returns :more (still draining), :close (must
    # close connection), :ws_open (WebSocket drained and stays open), or :drained (HTTP
    # response/file finished and connection is ready for pipelined input or shutdown).
    def flush_outbox(net, seen, fd, now)
      writer = @writers[fd]
      return :more unless writer

      state = writer.flush(net, fd, now)
      return :close if state == :closed

      seen[fd] = writer.since if seen.key?(fd) && writer.since > seen[fd]
      return :more if state == :more

      @writers.delete(fd)
      net.unwatch_write(fd)
      return :close if writer.close_after

      socket = @websockets[fd]
      return socket.closed? ? :close : :ws_open if socket

      sse = @sse[fd]
      return sse.closed? ? :close : :ws_open if sse

      :drained
    end

    # Continues flushing a connection that became writable.
    def flush_writer(net, bufs, seen, fd, now)
      outcome = flush_outbox(net, seen, fd, now)
      if outcome == :close
        close_conn(net, bufs, seen, fd)
        return
      end
      return unless outcome == :drained

      pending = bufs[fd]
      if pending && !pending.empty?
        rest = serve_bytes(net, fd, pending, now)
        if rest.nil? || (@half_closed.key?(fd) && !@writers.key?(fd)) ||
           (@stopping && rest.empty? && !@spools.key?(fd) && !@writers.key?(fd) && !@websockets.key?(fd) && !@sse.key?(fd))
          close_conn(net, bufs, seen, fd)
        else
          bufs[fd] = rest.empty? ? "" : rest.dup
        end
      elsif @half_closed.key?(fd) || (@stopping && !@spools.key?(fd))
        close_conn(net, bufs, seen, fd)
      end
    end

    # The client will send nothing more but may still read: answer what it asked for
    # before closing, as after shutdown(SHUT_WR).
    def half_close(net, fd)
      return if @half_closed.key?(fd)

      @half_closed[fd] = true
      net.unwatch_read(fd)
    end

    # @rbs fd: Integer
    def reject(fd, out, response)
      @refused[fd] = true
      out << response
      nil
    end

    # How many connections to accept now; 0 leaves them to another worker. Workers share the
    # listener, and the first to wake could take all that are waiting: one worker would serve
    # nearly everyone while the others sit idle. So each keeps its count of open connections
    # where the others can read it (WorkerCounts), and one that has more than another, by an
    # eighth, lets that one go first. If it does not come (it is stuck in a slow route), the
    # rest go on after 3 ms, and then take whatever is waiting.
    def accept_quota(open, now)
      counts = @counts
      return ACCEPT_BATCH if counts.nil?

      share = open / 8
      spare = counts.fewest(@worker_index) + share - open
      if spare < 0
        @accept_since = now if @accept_since == 0.0
        return 0 if now - @accept_since < ACCEPT_PATIENCE

        return share + 1
      end
      @accept_since = 0.0
      spare < ACCEPT_BATCH ? spare + 1 : ACCEPT_BATCH
    end

    # A short sleep while another worker takes the connection. On some virtual machines any
    # sleep lasts 15 ms. That would use up the patience above while the other workers sleep
    # too, and the first to wake would take all that wait. So a sleep that long does not count,
    # and for the next second the worker looks again at once.
    def accept_pause(now)
      return if now < @no_pause_until

      sleep ACCEPT_PAUSE
      woke = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if woke - now < ACCEPT_PATIENCE

      @accept_since += woke - now
      @no_pause_until = woke + PAUSE_RETRY
    end

    # A client refused in the middle of its body is still sending it. Closing now would answer
    # those bytes with a reset, and the client would lose the refusal (a 413, say) before
    # reading it. So nothing more is written, and what comes is thrown away until the client
    # closes, falls silent or has had its time. The same goes for a WebSocket that Road closed:
    # its client may talk until it has read the close frame, and the frames before it.
    # @rbs fd: Integer
    def linger(net, fd)
      return net.close(fd) unless net.finish(fd)

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @lingering[fd] = now
      @linger_until[fd] = now + LINGER
    end

    # @rbs fd: Integer
    def discard_input(net, fd, now)
      8.times do
        chunk = net.read(fd)
        return stop_lingering(net, fd) if chunk.nil?
        return if chunk == ""

        @lingering[fd] = now
      end
    end

    # @rbs fd: Integer
    def stop_lingering(net, fd)
      @lingering.delete(fd)
      @linger_until.delete(fd)
      net.close(fd)
    end

    # Closes the lingering connections whose time is up, or all of them.
    def sweep_lingering(net, now, all = false)
      return if @lingering.empty?

      idle = @idle_timeout < LINGER_IDLE ? @idle_timeout : LINGER_IDLE
      done = @lingering.keys.select { |fd| all || now >= @linger_until[fd] || now - @lingering[fd] >= idle }
      done.each { |fd| stop_lingering(net, fd) }
    end

    # No open file is left for the connections waiting. They stay in the listen queue, which
    # keeps the listener ready, so a loop with nothing else to do pauses instead of spinning.
    # @rbs idle: bool
    def out_of_files(idle)
      unless @out_of_files
        @out_of_files = true
        warn "road: no open files left for new connections. They wait until others close. " \
             "Raise the limit (ulimit -n, or LimitNOFILE= under systemd)."
      end
      sweep_lingering(@net, 0.0, true)
      sleep FILES_PAUSE if idle
    end

    # Tells the other workers how many connections this one has, when that changed.
    def share_count(open)
      return if open == @counted

      @counted = open
      @counts&.set(@worker_index, open)
    end

    # One poller watches every socket and the loop reads only the
    # ready ones, so an idle keep-alive socket costs no read attempt.
    # Wakes at least once a second to close connections idle past @idle_timeout.
    def event_loop(server)
      net = if RUBY_ENGINE == "spinel"
              Road::NativeTransport.new
            else
              Road.socket_transport
            end
      net.listen(server, @counts.nil?)
      net.write_wait = @write_timeout
      net.watch(@inbox) if @inbox >= 0
      @net = net
      listener = server.fileno
      bufs = {}
      seen = {}
      tick = @idle_timeout < 1.0 ? @idle_timeout : 1.0
      next_sweep = Process.clock_gettime(Process::CLOCK_MONOTONIC) + tick
      draining = false
      while true
        if @stopping
          unless draining
            draining = true
            begin_stop(net, server, bufs, seen)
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
          sweep_idle(net, bufs, seen, now)
          next_sweep = now + tick
        end
        writable = net.writable
        writable.each { |fd| flush_writer(net, bufs, seen, fd, now) } unless writable.empty?
        ready.each do |fd|
          if fd == @inbox
            read_inbox(net)
            next
          end
          if fd == listener
            # Drain the accept queue: one accept per wake lets a connection burst
            # overflow the listen backlog, and clients then see connect timeouts.
            accepted = 0
            quota = accept_quota(bufs.length, now)
            accept_pause(now) if quota == 0 && ready.length == 1
            while accepted < quota
              client = net.accept
              out_of_files(ready.length == 1) if client == -2
              break if client < 0

              @peers.delete(client)
              bufs[client] = ""
              seen[client] = now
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

          if chunk.nil? && @writers.key?(fd) && !@websockets.key?(fd) && !@sse.key?(fd)
            half_close(net, fd)
            next
          end
          rest = nil
          if chunk
            pending = bufs[fd]
            if @websockets.key?(fd)
              rest = websocket_bytes(fd, @websockets[fd], chunk)
            elsif @sse.key?(fd)
              rest = @sse[fd].closed? && !@writers.key?(fd) ? nil : ""
            elsif @writers.key?(fd)
              # Hold pipelined input until the current response/file finishes draining,
              # closing connections that flood past @pipeline_limit.
              if @writers[fd].close_after
                rest = ""
              else
                next_buf = pending.empty? ? chunk : pending + chunk
                rest = next_buf.bytesize > @pipeline_limit ? nil : next_buf
              end
            else
              rest = serve_bytes(net, fd, pending.empty? ? chunk : pending + chunk, now)
            end
          end
          if rest.nil? || (@stopping && rest.empty? && !@spools.key?(fd) && !@writers.key?(fd) && !@websockets.key?(fd) && !@sse.key?(fd))
            close_conn(net, bufs, seen, fd) # while stopping, a connection closes after its last response
          else
            # A transport may reuse its read buffer, and rest can be that buffer or a
            # slice of it: keep a copy.
            bufs[fd] = rest.empty? ? "" : rest.dup
          end
        end
        run_ticks(now) if @tick_at > 0 && now >= @tick_at
        reap_closed(net, bufs, seen)
      end
      finish_stop(net, bufs, seen)
    end

    # Delivers the broadcasts other processes sent to this worker (Road.broadcast).
    def read_inbox(net)
      while true
        packet = net.read(@inbox)
        break if packet.nil? || packet == ""

        Road::BROADCAST.receive(packet.dup)
      end
    rescue StandardError => e
      warn "broadcast: #{e.class}: #{e.message}"
    end

    # Calls the handlers whose tick or keep-alive is due, then finds the next one.
    def run_ticks(now)
      @tick_at = 0.0
      @websockets.values.each do |socket|
        due = socket.tick_due
        next if due < 0

        if due <= now
          begin
            socket.run_tick(now)
          rescue StandardError => e
            warn "websocket tick: #{e.class}: #{e.message}"
          end
          due = socket.tick_due
        end
        @tick_at = due if due > 0 && (@tick_at <= 0 || due < @tick_at)
      end
      @sse.values.each do |conn|
        due = conn.tick_due
        next if due < 0

        if due <= now
          conn.run_tick(now)
          due = conn.tick_due
        end
        @tick_at = due if due > 0 && (@tick_at <= 0 || due < @tick_at)
      end
    end

    # Closes the WebSocket and SSE connections marked closed since the last pass, during a
    # broadcast or tick say. One still sending is left to its outbox, which closes it once
    # drained (flush_outbox). Closing one may close others, so it looks again until none is left.
    def reap_closed(net, bufs, seen)
      until (fds = @closed_fds.take).empty?
        fds.each { |fd| close_conn(net, bufs, seen, fd) if closed_and_sent?(fd) }
      end
    end

    # True when fd is a closed WebSocket or SSE connection with nothing left to send.
    # @rbs fd: Integer
    def closed_and_sent?(fd) = stream_closed?(fd) && !@writers.key?(fd)

    # @rbs fd: Integer
    def stream_closed?(fd)
      socket = @websockets[fd]
      return socket.closed? if socket

      sse = @sse[fd]
      sse ? sse.closed? : false
    end

    # A connection may start a tick from any callback: keep the earliest due time.
    def note_tick(socket)
      due = socket.tick_due
      @tick_at = due if due > 0 && (@tick_at <= 0 || due < @tick_at)
    end

    # Sends a 1001 close to any WebSocket and a final chunk to any SSE stream on fd,
    # returning true when fd is idle enough to close immediately at SIGTERM.
    def stop_connection_idle?(fd, buf)
      socket = @websockets[fd]
      socket.close(1001) if socket && !socket.closed?
      sse = @sse[fd]
      sse.close if sse && !sse.closed?
      !socket.nil? || !sse.nil? || (buf.empty? && !@spools.key?(fd) && !@writers.key?(fd))
    end

    # Stops accepting and closes what is idle: keep-alive connections with no request
    # under way, WebSockets (after a 1001 close), and SSE streams (after the final chunk).
    # Connections in the middle of a request stay until it is answered or the deadline passes.
    def begin_stop(net, server, bufs, seen)
      net.unlisten
      begin
        server.close
      rescue StandardError
        nil
      end
      net.write_wait = @shutdown_timeout
      idle = []
      bufs.each { |fd, buf| idle << fd if stop_connection_idle?(fd, buf) }
      idle.each { |fd| close_conn(net, bufs, seen, fd) }
    end

    # Closes whatever is left when the worker stops at the deadline: an unfinished upload
    # loses its temporary file and never reaches the app.
    def finish_stop(net, bufs, seen)
      sweep_lingering(net, 0.0, true)
      bufs.keys.each { |fd| close_conn(net, bufs, seen, fd) }
    end

    # nil when the connection must close now.
    # @rbs fd: Integer
    def websocket_bytes(fd, socket, chunk)
      socket.receive(chunk)
      note_tick(socket)
      closed_and_sent?(fd) ? nil : ""
    rescue StandardError => e
      warn "websocket: #{e.class}: #{e.message}"
      nil
    end

    # @rbs fd: Integer
    def close_conn(net, bufs, seen, fd)
      socket = @websockets.delete(fd)
      last_words = @refused.delete(fd) || (!socket.nil? && socket.closed?)
      lingers = last_words && !@stopping && !@writers.key?(fd) && !@half_closed.key?(fd)
      sse = @sse.delete(fd)
      spool = @spools.delete(fd)
      spool&.discard
      @continued.delete(fd)
      writer = @writers.delete(fd)
      writer&.discard
      @half_closed.delete(fd)
      @peers.delete(fd)
      bufs.delete(fd)
      seen.delete(fd)
      lingers ? linger(net, fd) : net.close(fd)
      socket&.disconnected
      sse&.disconnected
    rescue StandardError => e
      warn "websocket close: #{e.class}: #{e.message}"
    end

    # True when fd has stalled on a write for @write_timeout seconds, expired as a
    # WebSocket/SSE stream, or sat idle for @idle_timeout seconds. A closed stream that is
    # still sending its last frames has only the write limit.
    # @rbs fd: Integer
    # @rbs last: Float
    # @rbs now: Float
    def connection_expired?(fd, last, now)
      writer = @writers[fd]
      return true if writer && now - writer.since >= @write_timeout
      return false if writer && stream_closed?(fd)

      socket = @websockets[fd]
      return socket.expired?(now, last) if socket

      sse = @sse[fd]
      return sse.expired?(now, last) if sse

      now - last >= @idle_timeout
    end

    # The connections whose writes have waited @write_timeout seconds. A sweep writes to them
    # once more before it closes any: Linux calls a socket writable only once about a third of
    # its send buffer is free, so a slow client may have been reading all along.
    def overdue_writers(now)
      overdue = []
      @writers.each { |fd, writer| overdue << fd if now - writer.since >= @write_timeout }
      overdue
    end

    # Closes every client connection idle for at least @idle_timeout seconds, or stalled
    # on a write for at least @write_timeout seconds.
    def sweep_idle(net, bufs, seen, now)
      sweep_lingering(net, now)
      overdue_writers(now).each { |fd| flush_writer(net, bufs, seen, fd, now) }
      idle = []
      seen.each { |fd, last| idle << fd if connection_expired?(fd, last, now) }
      idle.each { |fd| close_conn(net, bufs, seen, fd) }
    end

    # Listens and runs the event loop in @workers forked processes sharing the listener.
    # A block with yield inside fork is refused by Spinel, so fork calls a method.
    # SIGTERM (systemd stop) stops gracefully and exits 0; the parent passes it on to its
    # workers and waits for them (stop_children). The parent restarts a worker that exits
    # on its own. Jobs (every) add one more process.
    def run
      server = TCPServer.new(@host, @port)
      server.listen(BACKLOG)
      $stdout.puts "listening on #{@host}:#{@port} workers=#{@workers}#{" threads=#{@threads}" if @threads > 0} engine=#{RUBY_ENGINE}"
      $stdout.flush
      if @workers > 1 || !@jobs.empty?
        pids = []
        @parent = Process.pid
        @workers.times do
          inbox, outbox = Road::Bus.pair
          @inboxes << inbox
          @outboxes << outbox
        end
        @counts = Road::WorkerCounts.new(@workers) if @workers <= EVEN_WORKERS
        @workers.times { |i| pids << fork { worker(server, i) } }
        pids << fork { work_jobs(server) } unless @jobs.empty?
        Signal.trap("TERM") { stop_children(server, pids) }
        supervise(server, pids)
      else
        worker(server, -1)
      end
    end

    # Closes the parent's copy of the listener, so new connections are refused once the
    # workers have closed theirs, passes SIGTERM on, and waits for every child until one
    # second after the deadline; a child still running then is killed. Exits 0.
    def stop_children(server, pids)
      return if @stopping

      @stopping = true
      begin
        server.close
      rescue StandardError
        nil
      end
      pids.each do |pid|
        Process.kill("TERM", pid)
      rescue StandardError
        nil
      end
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @shutdown_timeout + 1.0
      live = pids.dup
      until live.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        live = live.reject { |pid| reaped?(pid) }
        sleep 0.02 unless live.empty?
      end
      live.each do |pid|
        warn "process #{pid} still running #{@shutdown_timeout + 1.0} s after SIGTERM; killing it"
        begin
          Process.kill("KILL", pid)
        rescue StandardError
          nil
        end
        begin
          Process.wait(pid)
        rescue StandardError
          nil
        end
      end
      exit 0
    end

    def reaped?(pid)
      !Process.wait(pid, Process::WNOHANG).nil?
    rescue SystemCallError
      true
    end

    # Replaces a worker that exits on its own (a crash, an OOM kill), after a one-second
    # pause so a worker that dies while starting cannot spin the parent.
    def supervise(server, pids)
      loop do
        pid, status = Process.wait2
        i = -1
        pids.each_with_index { |p, idx| i = idx if p == pid }
        next if i < 0

        how = status.exitstatus.nil? ? "on a signal" : "with status #{status.exitstatus}"
        warn "worker #{pid} exited #{how}; starting another"
        sleep 1
        pids[i] = i < @workers ? fork { worker(server, i) } : fork { work_jobs(server) }
      end
    end

    # The jobs process: runs whatever is due, then sleeps until the next one is. At SIGTERM
    # a job already running finishes (the parent kills it one second after the deadline),
    # and no other starts.
    def work_jobs(server)
      Signal.trap("TERM") { @stopping = true }
      @handler.reset_after_fork if @handler.is_a?(Road::Router)
      Road::BROADCAST.join(@outboxes, -1)
      server.close # only the workers accept
      until @stopping
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @jobs.each { |job| job.run if job.due <= now && !@stopping }
        due = @jobs.map { |job| job.due }.min
        while !@stopping && (wait = due - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
          sleep(wait < 0.05 ? wait : 0.05)
          @stopping = true if orphaned?
        end
      end
    end

    # A worker: the event loop until it has stopped. index is its place among the forked
    # workers (its broadcast inbox), -1 when the server runs in one process.
    def worker(server, index)
      Signal.trap("TERM") { stop_gracefully }
      if index >= 0
        @handler.reset_after_fork if @handler.is_a?(Road::Router)
        @inbox = @inboxes[index]
        @worker_index = index
        @counts&.set(index, 0) # a worker that died here may have left its own
        Road::BROADCAST.join(@outboxes, index)
      end
      if @threads > 0
        threaded_event_loop(server)
      else
        event_loop(server)
      end
    end

    def threaded_event_loop(_server) = raise ArgumentError, "THREADS=#{@threads} requires `require \"road/threads\"`"

    # True in a forked process whose parent has died (SIGKILL, an OOM kill): it would
    # otherwise keep serving on the port with no one to stop it. It then stops as at
    # SIGTERM. Checked once a tick (at most a second) in workers, every 50 ms in jobs.
    def orphaned? = @parent != 0 && Process.ppid != @parent

    # A repeated SIGTERM changes nothing: systemd's default KillMode=control-group sends one
    # to every process of the unit, and the parent passes on another.
    def stop_gracefully
      return if @stopping

      @stop_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @shutdown_timeout
      @stopping = true
      @net&.wake(@stop_at)
      wake_loop
    end

    def wake_loop = nil

    # A connection was closed (ClosedFds). road/threads wakes a loop waiting on another thread.
    def wake_to_reap = nil
  end
end

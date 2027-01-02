require "json"
require_relative "road/version"

# Road: a small web framework that runs on CRuby and compiles natively with Spinel.
#
#   class App < Road
#     get "/hello/:name" do |name|
#       text "Hello, #{name}!"
#     end
#   end
#
# Routes live in a segment tree: static segments beat :params, which beat a trailing
# *splat, with backtracking when a branch dead-ends. Unknown paths answer 404, known
# paths with another method 405 and an Allow header. Road.call(env) is the Rack
# adapter for CRuby; Road::Server (lib/road/server.rb) serves the native binary.
class Road
  STATUS_TEXT = {
    101 => "Switching Protocols",
    200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content", 205 => "Reset Content",
    206 => "Partial Content",
    301 => "Moved Permanently", 302 => "Found", 303 => "See Other", 304 => "Not Modified",
    307 => "Temporary Redirect", 308 => "Permanent Redirect",
    400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found",
    405 => "Method Not Allowed", 406 => "Not Acceptable", 409 => "Conflict", 410 => "Gone",
    413 => "Content Too Large", 415 => "Unsupported Media Type", 416 => "Range Not Satisfiable",
    418 => "I'm a teapot",
    422 => "Unprocessable Content", 429 => "Too Many Requests",
    500 => "Internal Server Error", 502 => "Bad Gateway", 503 => "Service Unavailable"
  }.freeze
  STATUS_LINES = STATUS_TEXT.to_h { |code, text| [code, "HTTP/1.1 #{code} #{text}\r\n"] }.freeze
  NO_BODY = [101, 204, 205, 304].freeze
  HTML_ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\"" => "&quot;", "'" => "&#39;" }.freeze
  HTML_SPECIAL = /[&<>"']/
  MIME_TYPES = {
    "html" => "text/html; charset=utf-8", "css" => "text/css; charset=utf-8",
    "js" => "text/javascript; charset=utf-8", "mjs" => "text/javascript; charset=utf-8",
    "json" => "application/json", "txt" => "text/plain; charset=utf-8", "xml" => "application/xml",
    "svg" => "image/svg+xml", "png" => "image/png", "jpg" => "image/jpeg", "jpeg" => "image/jpeg",
    "gif" => "image/gif", "webp" => "image/webp", "avif" => "image/avif", "ico" => "image/x-icon",
    "mp3" => "audio/mpeg", "woff" => "font/woff", "woff2" => "font/woff2", "pdf" => "application/pdf",
    "wasm" => "application/wasm", "map" => "application/json", "webmanifest" => "application/manifest+json"
  }.freeze

  # Big bodies move a chunk at a time and never sit whole in memory: a request body
  # over SPOOL_AT bytes is spooled to an owner-only temporary file (the native server
  # does it as the bytes arrive, Rack input when it is read), multipart files go to
  # their own temporary files, and send_file streams from disk. Garbage is collected
  # every COLLECT_EVERY bytes moved, because neither CRuby's GC nor Spinel's counts the
  # chunk Strings soon enough to keep a big transfer near its live size (bin/membench).
  CHUNK = 65_536
  SPOOL_AT = (ENV["SPOOL_AT"] || "1048576").to_i
  COLLECT_EVERY = 8 * 1024 * 1024 # each byte is copied two or three times on its way
  TEMP_SEQ = [0]

  # Adds bytes to the count moved since the last collection; collects and answers 0
  # past COLLECT_EVERY.
  def self.collect_every(moved)
    return moved if moved < COLLECT_EVERY

    GC.start
    0
  end

  # Overridden by lib/road/server.rb so single-threaded requests resolve the socket peer
  # lazily on first req.remote_addr / client_ip call with zero cost for other requests.
  def self.active_peer = nil

  # Monotonic counter for temporary file paths. Overridden with locking by road/threads.
  def self.next_temp_id = TEMP_SEQ[0] += 1

  # Current thread identifier (0 in single-threaded native builds; overridden by road/threads).
  if RUBY_ENGINE == "spinel"
    def self.thread_id = 0

    # No-op lock in single-threaded native builds; road/threads replaces it with a Mutex.
    class Lock
      def initialize = @mutex = nil

      def lock = nil
      def unlock = nil
      def synchronize = yield
    end

    # No-op counting semaphore in single-threaded native builds; road/threads replaces it.
    class Semaphore
      def initialize(limit = 1)
        raise ArgumentError, "semaphore limit must be a positive Integer" unless limit.is_a?(Integer) && limit >= 1

        @limit = limit
        @in_use = 0
        @mutex = nil
        @cv = nil
      end

      attr_reader :limit

      def limit=(value)
        raise ArgumentError, "semaphore limit must be a positive Integer" unless value.is_a?(Integer) && value >= 1

        @limit = value
      end

      def acquire = yield
    end
  else
    def self.thread_id = Thread.current.object_id

    class Lock
      def initialize = @mutex = Mutex.new
      def lock = @mutex.lock
      def unlock = @mutex.unlock
      def synchronize(&) = @mutex.synchronize(&)
    end

    class Semaphore
      def initialize(limit = 1)
        raise ArgumentError, "semaphore limit must be a positive Integer" unless limit.is_a?(Integer) && limit >= 1

        @limit = limit
        @in_use = 0
        @mutex = Mutex.new
        @cv = ConditionVariable.new
      end

      def limit = @mutex.synchronize { @limit }

      def limit=(value)
        raise ArgumentError, "semaphore limit must be a positive Integer" unless value.is_a?(Integer) && value >= 1

        @mutex.synchronize do
          @limit = value
          @cv.broadcast
        end
      end

      def acquire
        @mutex.synchronize do
          @cv.wait(@mutex) while @in_use >= @limit
          @in_use += 1
        end
        begin
          yield
        ensure
          @mutex.synchronize do
            @in_use -= 1
            @cv.signal
          end
        end
      end
    end
  end

  # Which of these Road.thread_id keys belong to finished threads, so a per-thread cache
  # can drop them. Natively none: road/threads keeps its threads until the server exits.
  if RUBY_ENGINE == "spinel"
    def self.finished_threads(ids) = ids.reject { true }
  else
    def self.finished_threads(ids) = ids - Thread.list.map(&:object_id)
  end

  # A fresh path for a temporary file: TMPDIR (or /tmp), this process and a counter.
  def self.temp_path(tag)
    dir = (ENV["TMPDIR"] || "/tmp").delete_suffix("/")
    "#{dir}/road-#{Process.pid}-#{next_temp_id}-#{tag}"
  end

  # Creates path for writing, readable by this user only; fails if it exists.
  def self.create_temp(path) = File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600)

  # Writes every byte with syswrite. A buffered IO#write keeps CRuby's RSS climbing on
  # a big file (about 150 MB over 256 MB written); syswrite stays flat.
  def self.write_all(io, bytes)
    off = 0
    size = bytes.bytesize
    off += io.syswrite(off == 0 ? bytes : bytes.byteslice(off, size - off)) while off < size
    size
  end

  # Copies a file a chunk at a time.
  def self.copy_file(from, to)
    src = File.open(from, "rb")
    dst = File.open(to, File::WRONLY | File::CREAT | File::TRUNC, 0o644)
    moved = 0
    while (chunk = src.read(CHUNK))
      write_all(dst, chunk)
      moved = collect_every(moved + chunk.bytesize)
    end
    dst.close
    src.close
    to
  end

  # Creates any missing parent directories for path without requiring fileutils.
  def self.make_parent_dirs(path)
    dir = File.dirname(path)
    return if dir == "." || dir == "/" || File.directory?(dir)

    missing = []
    current = dir
    until current == "." || current == "/" || File.directory?(current)
      missing << current
      parent = File.dirname(current)
      break if parent == current

      current = parent
    end
    missing.reverse_each do |segment|
      Dir.mkdir(segment)
    rescue Errno::EEXIST
      raise unless File.directory?(segment)
    end
    nil
  end

  # A String or a file, read a chunk at a time. It collects garbage as it goes
  # (collect_every), so a loop over a big file stays near one chunk in memory. With
  # reuse, every file chunk is read into the same String: only for callers that copy
  # or write each chunk out before reading the next.
  class Chunks
    def initialize(str, path, reuse = false, offset = 0, length = -1)
      @str = str
      @pos = 0
      @io = path ? File.open(path, "rb") : nil
      @io.seek(offset) if @io && offset > 0
      @remaining = length
      @done = false
      @moved = 0
      @buffer = reuse ? String.new(capacity: CHUNK, encoding: Encoding::BINARY) : nil
    end

    def read
      return nil if @done

      io = @io
      if io
        if @remaining == 0
          io.close
          @io = nil
          @done = true
          return nil
        end
        want = @remaining > 0 && @remaining < CHUNK ? @remaining : CHUNK
        buffer = @buffer
        chunk = buffer ? io.read(want, buffer) : io.read(want)
        if chunk
          if @remaining > 0
            @remaining -= chunk.bytesize
            if @remaining <= 0
              io.close
              @io = nil
              @done = true
            end
          end
          @moved = Road.collect_every(@moved + chunk.bytesize)
          return chunk
        end
        io.close
        @io = nil
        @done = true
        return nil
      end
      @done = true if @pos + CHUNK >= @str.bytesize
      return nil if @pos >= @str.bytesize

      chunk = @str.byteslice(@pos, CHUNK)
      @pos += CHUNK
      @moved = Road.collect_every(@moved + chunk.bytesize)
      chunk
    end

    def close
      return nil if @done

      @io&.close
      @io = nil
      @done = true
      nil
    end
  end

  # A file response body for Rack: each yields it a chunk at a time, and to_path lets
  # Rack::Sendfile or the server send it from disk.
  class FileBody
    def initialize(path) = @path = path
    def to_path = @path

    def each
      source = Chunks.new("", @path)
      while (chunk = source.read)
        yield chunk
      end
    ensure
      source&.close
    end
  end

  # A partial (206) file body for Rack: omits to_path so Rack::Sendfile or servers never
  # substitute the whole file for the requested byte range, and streams in chunks.
  class RangeFileBody
    def initialize(path, offset, length)
      @path = path
      @offset = offset
      @length = length
    end

    def each
      source = Chunks.new("", @path, false, @offset, @length)
      while (chunk = source.read)
        yield chunk
      end
    ensure
      source&.close
    end
  end

  # Raised by StreamWriter when the client disconnects, stalls past write_wait, or the
  # server hits its shutdown deadline. Inherits from Exception (like Halt) so rescue => e
  # in app code cannot swallow a disconnect, while ensure blocks still free resources.
  class StreamClosed < Exception; end

  # The writer passed to stream { |out| ... }. Each << writes a chunk immediately and
  # collects garbage every COLLECT_EVERY bytes so large streams stay flat in memory.
  class StreamWriter
    def initialize(writer)
      @writer = writer
      @closed = false
      @moved = 0
    end

    def closed? = @closed

    def <<(chunk)
      raise StreamClosed if @closed

      bytes = chunk.is_a?(String) ? chunk : chunk.to_s
      return self if bytes.empty?

      unless @writer.call(bytes)
        @closed = true
        raise StreamClosed
      end
      @moved = Road.collect_every(@moved + bytes.bytesize)
      self
    end

    def write(chunk)
      bytes = chunk.is_a?(String) ? chunk : chunk.to_s
      self << bytes
      bytes.bytesize
    end

    def flush = self
  end

  if RUBY_ENGINE != "spinel"
    # A streaming response body for Rack: each invokes the route's stream block and yields
    # each written chunk as it is produced.
    class StreamBody
      def initialize(block) = @block = block

      def each(&)
        out = StreamWriter.new(lambda { |bytes|
          begin
            yield(bytes)
            true
          rescue SystemCallError, IOError
            false
          end
        })
        @block.call(out)
      rescue StreamClosed
        nil
      end
    end
  end

  # Decodes "+" and "%XX" (query and form encoding) into a UTF-8 String.
  def self.unescape(str)
    return utf8(str) unless str.include?("%") || str.include?("+")

    str.b.tr("+", " ").gsub(/%\h\h/) { |escape| escape[1, 2].hex.chr }.force_encoding(Encoding::UTF_8)
  end

  # Decodes the "%XX" of a path parameter into a UTF-8 String. In a path "+" is itself.
  def self.unescape_path(str)
    return utf8(str) unless str.include?("%")

    str.b.gsub(/%\h\h/) { |escape| escape[1, 2].hex.chr }.force_encoding(Encoding::UTF_8)
  end

  # str as UTF-8: a Rack server hands over the path and the query as bytes.
  def self.utf8(str) = str.encoding == Encoding::UTF_8 ? str : str.dup.force_encoding(Encoding::UTF_8)

  # Parses "a=1&b=two+words" into {"a" => "1", "b" => "two words"}. A key without "="
  # maps to "", and a later duplicate wins.
  def self.parse_pairs(str)
    str.split("&").each_with_object({}) do |pair, params|
      next if pair.empty?

      key, value = pair.split("=", 2)
      params[unescape(key)] = unescape(value || "")
    end
  end

  # One query string key or value, percent-encoded so that Road.unescape (and the params
  # a route sees) gives value.to_s back: every byte except A-Z a-z 0-9 - . _ ~ becomes
  # %XX, a space %20 and "+" %2B. Encode each key and each value on its own, never a
  # whole query, then HTML-escape the URL if it goes into an attribute:
  #   href = "/workshops?q=#{Road.query_component(q)}&page=#{page + 1}"
  #   %(<a href="#{Road.h(href)}">Next</a>)
  def self.query_component(value) = escape(value.to_s)

  # Percent-encodes every byte except A-Z a-z 0-9 - . _ ~ (cookie values, and query
  # components through query_component).
  def self.escape(str)
    return str if str.match?(/\A[A-Za-z0-9\-._~]*\z/)

    str.b.gsub(/[^A-Za-z0-9\-._~]/) { |c| "%#{c.ord.to_s(16).upcase.rjust(2, "0")}" }.force_encoding(Encoding::UTF_8)
  end

  # Joins a prefix and a pattern: join("/posts", ":id") and join("/posts", "/:id") are
  # "/posts/:id", join("/posts", "") is "/posts" and join("", "") is "/".
  def self.join(prefix, pattern)
    return prefix.empty? ? "/" : prefix if pattern.empty?

    pattern.start_with?("/") ? "#{prefix}#{pattern}" : "#{prefix}/#{pattern}"
  end

  # Escapes & < > " ' for HTML text and attribute values.
  # A path segment a :name(int) parameter accepts: 1 to 18 ASCII digits, so the value
  # fits a 64-bit Integer on both runtimes.
  def self.digits?(str)
    return false if str.empty? || str.length > 18

    str.each_byte { |b| return false if b < 48 || b > 57 }
    true
  end

  # A route's max_body: option as the router keeps it, -1 for "the server's default".
  def self.body_limit(max_body)
    return -1 if max_body.nil?
    raise ArgumentError, "max_body must be a non-negative Integer (bytes)" unless max_body.is_a?(Integer) && max_body >= 0

    max_body
  end

  # A route's on: option as the router keeps it. :loop asks the event loop to run the
  # route itself, instead of handing it to a pool thread; :pool is today's behaviour and
  # the default. Only a route that always finishes in microseconds belongs on the loop:
  # while it runs, nothing else on that process is served.
  def self.on_loop(where)
    return false if where.nil? || where == :pool
    return true if where == :loop

    raise ArgumentError, "on: must be :loop or :pool, got #{where.inspect}"
  end

  # A relative file path with no way out of its root: no "..", "." or empty segment,
  # no dotfile, no backslash or NUL.
  def self.safe_path?(path)
    return false if path.empty? || path.include?("\\") || path.include?("\0")

    path.split("/", -1).each { |part| return false if part.empty? || part.start_with?(".") }
    true
  end

  REQUEST_ID_MAX_BYTES = 128

  # The Content-Type for a file name, from its extension (MIME_TYPES).
  def self.content_type_for(file)
    dot = file.rindex(".")
    ext = dot ? file[dot + 1, file.length - dot - 1].downcase : ""
    MIME_TYPES[ext] || "application/octet-stream"
  end

  # Strict bounded allowlist for request/correlation IDs: 1..128 safe ASCII bytes
  # ([A-Za-z0-9._:-]), preventing header splitting, log injection and unbounded headers.
  def self.valid_request_id?(value)
    return false unless value.is_a?(String)

    len = value.bytesize
    return false if len == 0 || len > REQUEST_ID_MAX_BYTES

    i = 0
    while i < len
      b = value.getbyte(i)
      ok = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) ||
           b == 45 || b == 46 || b == 58 || b == 95 # - . : _
      return false unless ok

      i += 1
    end
    true
  end

  def self.valid_header_name?(name)
    return false unless name.is_a?(String)

    len = name.bytesize
    return false if len == 0 || len > 128

    i = 0
    while i < len
      b = name.getbyte(i)
      ok = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95
      return false unless ok

      i += 1
    end
    true
  end

  # 64 bits of per-process OS entropy formatted as 16 lowercase hex characters, without
  # linking OpenSSL/libcrypto. Re-seeded automatically after fork.
  def self.random_hex8
    bytes = File.open("/dev/urandom", "rb") { |io| io.read(8) }
    return bytes.unpack1("H*") if bytes && bytes.bytesize == 8

    fallback_hex8
  rescue SystemCallError
    fallback_hex8
  end

  def self.fallback_hex8
    t = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
    ((Process.pid << 32) ^ t ^ rand(0x7fff_ffff)).abs.to_s(16).rjust(16, "0")[0, 16]
  end

  # An IPv4 client on a dual-stack socket shows up as ::ffff:1.2.3.4; this gives 1.2.3.4.
  def self.plain_ip(addr) = addr.start_with?("::ffff:") && addr.include?(".") ? addr.delete_prefix("::ffff:") : addr

  # "203.0.113.9:5123" and "[2001:db8::1]:443", as some proxies write them, without the port.
  def self.without_port(addr)
    return addr[1, (addr.index("]") || addr.length) - 1] if addr.start_with?("[")

    addr.count(":") == 1 ? addr[0, addr.index(":").to_i] : addr
  end

  # Loopback, private (RFC 1918, fc00::/7) and link-local addresses: where proxies live.
  def self.proxy_address?(addr)
    a = addr.downcase
    return true if a == "::1" || a == "localhost" || a == "unix" || a.start_with?("127.") || a.start_with?("10.")
    return true if a.start_with?("192.168.", "169.254.", "fe80:")
    return true if a.start_with?("fc", "fd")

    if a.start_with?("172.")
      second = a[4, 3].to_i
      return second >= 16 && second <= 31
    end
    false
  end

  def self.h(value)
    str = value.to_s
    str.match?(HTML_SPECIAL) ? str.gsub(HTML_SPECIAL, HTML_ESCAPES) : str
  end

  # A file from a multipart/form-data body. A small body's files are held in memory;
  # a spooled body's go to owner-only temporary files (path), removed after the
  # response unless save_as moved them.
  class Upload
    attr_reader :name, :filename, :content_type, :path

    def initialize(name, filename, content_type, data, path = nil)
      @name = name
      @filename = filename
      @content_type = content_type
      @data = data
      @path = path
    end

    # The bytes. For a big file this reads it whole: prefer save_as, or path.
    def data
      held = @data
      held || File.binread(@path.to_s)
    end

    def size
      held = @data
      held ? held.bytesize : File.size(@path.to_s)
    end

    # Puts the file at dest (creating missing parent directories) and returns dest: a
    # temporary file is moved there (copied a chunk at a time across filesystems), held
    # bytes are written. Mode 0644. (Not "save": Spinel types same-named methods together,
    # and the session store's save took a Context.)
    def save_as(dest)
      Road.make_parent_dirs(dest)
      temp = @path
      if temp
        begin
          File.rename(temp, dest)
        rescue SystemCallError
          Road.copy_file(temp, dest)
          File.delete(temp)
        end
        @path = dest
      else
        File.binwrite(dest, @data.to_s)
      end
      File.chmod(0o644, dest)
      dest
    end
  end

  class Request
    attr_reader :method, :path, :query_string, :env
    # route_pattern: the matched route as the app wrote it ("/posts/:id"), nil without one.
    attr_accessor :request_id, :route_pattern

    def initialize
      @temp_paths = []
      reset("GET", "/", "", "", "")
    end

    # Requests are reused: the native server keeps one per process. body_path is a
    # body the server spooled to a file; body is then "", and read from it when asked for.
    def reset(method, path, query_string, head, body, env = nil, body_path = nil, remote_addr = nil)
      @method = method
      @path = path
      @query_string = query_string
      @head = head.is_a?(String) ? head : ""
      @body = body
      @env = env
      @body_path = body_path
      @remote_addr = remote_addr
      @request_id = nil
      @route_pattern = nil
      @param_names = @param_values = nil
      @params = @path_params = @query = @form = @headers = @cookies = @uploads = nil
      self
    end

    # Replaces the request method when method_override rewrites a POST form request.
    def override_method(method) = @method = method

    # Enforces limit bytes against the already-read/spooled body (or Rack stream).
    # Returns 0 when within limit, else 413 (or 400 on malformed Content-Length).
    def check_body_limit(limit)
      return File.size(@body_path) > limit ? 413 : 0 if @body_path
      return @body.bytesize > limit ? 413 : 0 unless @body.nil?
      return read_limited_body(limit) if RUBY_ENGINE != "spinel" && @env

      0
    end

    def remote_addr
      unless @remote_addr.nil?
        return @remote_addr.empty? ? nil : @remote_addr
      end

      if @env
        addr = @env["REMOTE_ADDR"]
        return addr && !addr.empty? ? Road.plain_ip(addr) : nil
      end
      addr = Road.active_peer
      @remote_addr = addr || ""
      addr
    end

    # Called by the router with the matched route's parameter names and values.
    def route_params(names, values)
      @param_names = names
      @param_values = values
    end

    # Path captures, then urlencoded form fields, then query fields, in one Hash of
    # Strings; on a clash the earlier source wins. Built on first use.
    def params = @params ||= merged_params

    # Path parameters by name: {"id" => "42"} for "/posts/:id".
    def path_params = @path_params ||= @param_names ? @param_names.zip(@param_values).to_h : {}

    # A path parameter by name: req.param("id") for "/posts/:id".
    def param(name) = path_params[name]

    # The body parsed as JSON. Malformed JSON halts with 400.
    def json
      JSON.parse(body)
    rescue JSON::ParserError
      raise Halt.new(400, "Malformed JSON body")
    end

    # One request cookie by name, without building the Hash when only one is read.
    def cookie(name)
      return @cookies[name] if @cookies

      find_cookie(header("cookie"), name)
    end

    # Request cookies by name, parsed from the Cookie header on first use.
    def cookies = @cookies ||= parse_cookies(header("cookie") || "")

    # A urlencoded or multipart form body.
    def form?
      type = header("content-type")
      return false unless type

      type = type.downcase
      type.start_with?("application/x-www-form-urlencoded", "multipart/form-data")
    end

    def multipart?
      type = header("content-type")
      type ? type.downcase.start_with?("multipart/form-data") : false
    end

    # The raw body. A spooled one is read whole from its file: for big bodies prefer
    # body_path, or uploads, which stream.
    def body
      if @body.nil? || (@body.empty? && @body_path) # the server passes "" with a spooled body
        spooled = body_path
        @body = spooled ? File.binread(spooled) : (@env["rack.input"]&.read || "")
      end
      @body
    end

    # The file holding a body over SPOOL_AT bytes, or nil. On Rack the input is spooled
    # to an owner-only temporary file on first use, a chunk at a time.
    def body_path
      return @body_path if @body_path || @env.nil? || !@body.nil?

      length = (@env["CONTENT_LENGTH"] || "0").to_i
      input = @env["rack.input"]
      return nil if length <= SPOOL_AT || input.nil?

      path = Road.temp_path("body")
      io = Road.create_temp(path)
      @temp_paths << path
      moved = 0
      while (chunk = input.read(CHUNK))
        raise TypeError, "rack.input must return a String" unless chunk.is_a?(String)
        break if chunk.empty?

        Road.write_all(io, chunk)
        moved = Road.collect_every(moved + chunk.bytesize)
      end
      @body_path = path
    ensure
      io&.close
    end

    if RUBY_ENGINE != "spinel"
      # Rack may supply a decoded stream without a trustworthy length. Count
      # bytes before running filters, keeping large bodies on disk as usual.
      def read_limited_body(limit)
        length = @env["CONTENT_LENGTH"]
        if length && !length.empty?
          return 400 unless length.match?(/\A[0-9]+\z/)
          return 413 if length.to_i > limit
        end
        input = @env["rack.input"]
        return 0 unless input

        data = +"".b
        size = 0
        file = nil
        while (chunk = input.read([limit + 1 - size, CHUNK].min))
          break if chunk.empty?

          size += chunk.bytesize
          return 413 if size > limit

          if !file && size > SPOOL_AT
            path = Road.temp_path("body")
            file = Road.create_temp(path)
            @temp_paths << path
            @body_path = path
            Road.write_all(file, data)
          end
          file ? Road.write_all(file, chunk) : data << chunk.b
        end
        @body = data unless file
        @env["CONTENT_LENGTH"] = size.to_s
        0
      ensure
        file&.close
      end
    end

    # Removes the temporary files this request made (spooled body, uploads not saved).
    def cleanup
      return nil if @temp_paths.empty?

      @temp_paths.each { |path| File.delete(path) if File.exist?(path) }
      @temp_paths.clear
      nil
    end

    def query = @query ||= Road.parse_pairs(@query_string)

    # The form fields as a Hash of Strings: the urlencoded body, or the text fields of a
    # multipart body (its files are in uploads).
    def form
      return @form if @form
      return @form = Road.parse_pairs(body.dup.force_encoding(Encoding::UTF_8)) unless multipart?

      parse_multipart
      @form
    end

    # The files of a multipart/form-data body by field name, as Road::Upload. A file
    # input left empty (no filename) is not there.
    def uploads
      return @uploads if @uploads
      return @uploads = {} unless multipart?

      parse_multipart
      @uploads
    end

    # The Host header without its port, or the Rack SERVER_NAME; "" when neither is there.
    def host
      value = header("host") || (@env ? @env["SERVER_NAME"] : nil) || ""
      return value[1, value.index("]") - 1] if value.start_with?("[") && value.include?("]")

      colon = value.index(":")
      colon ? value[0, colon] : value
    end

    # The client address as Rack's request.ip finds it: the rightmost X-Forwarded-For
    # entry that is not a private or loopback (proxy) address, else the leftmost, else
    # X-Real-IP, else the Rack REMOTE_ADDR. The native server does not see the socket's
    # peer, so run it behind a proxy that sets these headers (nginx: proxy_add_x_forwarded_for).
    def ip
      forwarded = header("x-forwarded-for")
      if forwarded
        hops = forwarded.split(",").map { |hop| Road.without_port(hop.strip) }.reject(&:empty?)
        hops.reverse_each { |hop| return hop unless Road.proxy_address?(hop) }
        return hops.first unless hops.empty?
      end
      real = header("x-real-ip")
      return real.strip if real && !real.strip.empty?

      @env ? @env["REMOTE_ADDR"] : nil
    end

    def header(name)
      return rack_header(name.downcase) if @env
      return @headers[name.downcase] if @headers

      find_header(@head, name)
    end

    # Request headers by lowercase name, parsed on first use.
    def headers = @headers ||= parse_headers(@head)

    private

    def merged_params
      merged = {}
      query.each { |key, value| merged[key] = value }
      form.each { |key, value| merged[key] = value } if form?
      path_params.each { |key, value| merged[key] = value }
      merged
    end

    # Splits a multipart/form-data body at its boundary into form fields and uploads,
    # scanning it a chunk at a time so only one chunk and the delimiter's length are in
    # memory. A spooled body's files go straight to temporary files. A malformed or cut
    # body yields the parts completed before the fault.
    def parse_multipart
      fields = {}
      files = {}
      @form = fields
      @uploads = files
      boundary = Request.boundary(header("content-type") || "")
      return if boundary.empty?

      spooled = body_path
      source = Chunks.new(spooled ? "" : body.b, spooled, true) # each chunk is appended to buf
      delim = "\r\n--#{boundary}".b
      keep = delim.bytesize - 1
      buf = "\r\n".b # the body starts with "--boundary"
      state = 0 # 0 before a delimiter, 1 after it, 2 in a part's head, 3 in its data
      name = filename = type = ""
      text = "".b
      file = nil
      file_path = ""
      moved = 0
      done = false
      until done
        progressed = true
        while progressed && !done
          progressed = false
          if state == 0
            at = buf.index(delim)
            if at
              buf = buf.byteslice(at + delim.bytesize, buf.bytesize) || "".b
              state = 1
              progressed = true
            elsif buf.bytesize > keep
              buf = buf.byteslice(buf.bytesize - keep, keep)
            end
          elsif state == 1
            if buf.bytesize >= 2
              done = true unless buf.byteslice(0, 2) == "\r\n" # "--" ends the body
              buf = buf.byteslice(2, buf.bytesize) || "".b
              state = 2
              progressed = true
            end
          elsif state == 2
            at = buf.index("\r\n\r\n")
            if at
              name, filename, type = Request.part_info(buf.byteslice(0, at))
              buf = buf.byteslice(at + 4, buf.bytesize) || "".b
              text = "".b
              if spooled && !filename.empty? && filename != "\0"
                file_path = Road.temp_path("upload")
                @temp_paths << file_path
                file = Road.create_temp(file_path)
              end
              state = 3
              progressed = true
            elsif buf.bytesize > Request::PART_HEAD_MAX
              done = true
            end
          else
            at = buf.index(delim)
            cut = at || (buf.bytesize > keep ? buf.bytesize - keep : 0)
            if cut > 0
              data = buf.byteslice(0, cut)
              out = file
              if out
                Road.write_all(out, data)
                moved = Road.collect_every(moved + cut)
              else
                text << data
              end
              buf = buf.byteslice(cut, buf.bytesize - cut)
            end
            if at
              out = file
              if out
                out.close
                files[name] = Upload.new(name, filename, type, nil, file_path) unless name.empty?
                file = nil
              elsif !name.empty?
                if filename == "\0"
                  fields[name] = text.force_encoding(Encoding::UTF_8)
                elsif !filename.empty?
                  files[name] = Upload.new(name, filename, type, text)
                end
              end
              state = 0
              progressed = true
            end
          end
        end
        break if done

        chunk = source.read
        break unless chunk

        buf << chunk
      end
      out = file
      out&.close # a part cut off by the end of the body is dropped; cleanup removes it
    end

    PART_HEAD_MAX = 16_384

    # Name, filename and content type from a part's head. A field without a filename
    # gets "\0" as its filename, so "" still means an empty file input.
    def self.part_info(head)
      name = ""
      filename = "\0"
      type = "application/octet-stream"
      head.force_encoding(Encoding::UTF_8).split("\r\n").each do |line|
        colon = line.index(":")
        next unless colon

        key = line[0, colon].strip.downcase
        value = line[colon + 1, line.length - colon - 1].strip
        if key == "content-disposition"
          name = disposition_param(value, "name") || ""
          filename = disposition_param(value, "filename") || "\0"
        elsif key == "content-type"
          type = value
        end
      end
      [name, filename, type]
    end

    # The boundary parameter of a multipart Content-Type, unquoted, or "".
    def self.boundary(type)
      at = type.downcase.index("boundary=")
      return "" unless at

      value = type[at + 9, type.length - at - 9]
      semi = value.index(";")
      value = value[0, semi] if semi
      value = value.strip
      value = value[1, value.length - 2] if value.length >= 2 && value.start_with?("\"") && value.end_with?("\"")
      value
    end

    # A quoted or bare parameter of a Content-Disposition value: name="clip" -> "clip".
    # Only the base name of a filename is kept (browsers once sent full paths).
    def self.disposition_param(value, key)
      value.split(";").each do |part|
        part = part.strip
        next unless part.start_with?("#{key}=")

        found = part[key.length + 1, part.length - key.length - 1]
        found = found[1, found.length - 2] if found.length >= 2 && found.start_with?("\"") && found.end_with?("\"")
        if key == "filename"
          cut = [found.rindex("/") || -1, found.rindex("\\") || -1].max
          found = found[cut + 1, found.length - cut - 1] if cut >= 0
        end
        return found
      end
      nil
    end

    def self.strip_byte?(byte) = byte == 32 || (byte >= 9 && byte <= 13) || byte == 0

    def parse_headers(raw)
      headers = {}
      pos = 0
      len = raw.bytesize
      while pos < len
        eol = raw.index("\r\n", pos) || len
        colon = raw.index(":", pos)
        headers[raw.byteslice(pos, colon - pos).strip.downcase] = raw.byteslice(colon + 1, eol - colon - 1).strip if colon && colon < eol
        pos = eol + 2
      end
      headers
    end

    if RUBY_ENGINE != "spinel"
      MENTIONS = {} # header name => a pattern for it anywhere in the head
      MENTIONS_LIMIT = 64

      # False when raw cannot hold target, so an absent header costs no line-by-line scan.
      def mentions?(raw, target)
        pattern = MENTIONS[target]
        if pattern.nil?
          pattern = Regexp.new(Regexp.escape(target), Regexp::IGNORECASE)
          MENTIONS[target.dup.freeze] = pattern if MENTIONS.length < MENTIONS_LIMIT
        end
        raw.match?(pattern)
      rescue ArgumentError, RegexpError, Encoding::CompatibilityError
        true # not valid in its encoding: let the scan decide
      end
    end

    def find_header(raw, target)
      return nil if RUBY_ENGINE != "spinel" && !mentions?(raw, target)

      found = nil
      want = target.bytesize
      pos = 0
      len = raw.bytesize
      while pos < len
        eol = raw.index("\r\n", pos) || len
        colon = raw.index(":", pos)
        if colon && colon < eol
          ns = pos
          ne = colon
          ns += 1 while ns < ne && Request.strip_byte?(raw.getbyte(ns).to_i)
          ne -= 1 while ne > ns && Request.strip_byte?(raw.getbyte(ne - 1).to_i)
          found = raw.byteslice(colon + 1, eol - colon - 1).strip if ne - ns == want && raw.byteslice(ns, want).casecmp?(target)
        end
        pos = eol + 2
      end
      found
    end

    def parse_cookies(line)
      cookies = {}
      pos = 0
      len = line.bytesize
      while pos < len
        semi = line.index(";", pos) || len
        eq = line.index("=", pos)
        if eq && eq < semi
          name = line.byteslice(pos, eq - pos).strip
          cookies[name] = Road.unescape(line.byteslice(eq + 1, semi - eq - 1).strip) if !name.empty? && !cookies.key?(name)
        end
        pos = semi + 1
      end
      cookies
    end

    def find_cookie(line, target)
      return nil if line.nil? || line.empty? || !target.is_a?(String) || target.empty?

      want = target.bytesize
      pos = 0
      len = line.bytesize
      while pos < len
        semi = line.index(";", pos) || len
        eq = line.index("=", pos)
        if eq && eq < semi
          ns = pos
          ne = eq
          ns += 1 while ns < ne && Request.strip_byte?(line.getbyte(ns).to_i)
          ne -= 1 while ne > ns && Request.strip_byte?(line.getbyte(ne - 1).to_i)
          return Road.unescape(line.byteslice(eq + 1, semi - eq - 1).strip) if ne - ns == want && line.byteslice(ns, want) == target
        end
        pos = semi + 1
      end
      nil
    end

    def rack_header(key)
      case key
      when "content-type" then @env["CONTENT_TYPE"]
      when "content-length" then @env["CONTENT_LENGTH"]
      else @env["HTTP_#{key.upcase.tr("-", "_")}"]
      end
    end
  end

  class Response
    STRONG_ETAG = /\A"[\x21\x23-\x7e\x80-\xff]*"\z/n
    BYTE_RANGE = /\Abytes=([0-9]*)-([0-9]*)\z/i

    attr_accessor :status, :upgrade, :upgrade_protocol
    attr_reader :headers, :body, :file_path, :file_offset, :file_length,
      :stream_block, :events_block, :events_keep_alive, :events_last_id

    def initialize
      @headers = {}
      @cookies = []
      @file_path = nil
      @file_size = 0
      @file_offset = 0
      @file_length = 0
      @stream_block = nil
      @events_block = nil
      @events_keep_alive = 15.0
      @events_last_id = nil
      reset
    end

    def reset
      @status = 200
      @upgrade = nil
      @upgrade_protocol = nil
      @body = ""
      @file_path = nil
      @file_size = 0
      @file_offset = 0
      @file_length = 0
      @stream_block = nil
      @events_block = nil
      @events_keep_alive = 15.0
      @events_last_id = nil
      @headers.clear
      @cookies.clear unless @cookies.empty?
      self
    end

    COOKIE_DOMAIN = /\A\.?(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z/

    # The value is percent-encoded. A nil domain keeps the cookie host-only.
    def set_cookie(name, value, path: "/", domain: nil, max_age: nil, http_only: true, same_site: "Lax", secure: false)
      line = "#{Response.header_safe(name)}=#{Road.escape(value)}; Path=#{Response.header_safe(path)}"
      unless domain.nil?
        unless domain.is_a?(String) && domain.bytesize <= (domain.start_with?(".") ? 254 : 253) &&
               COOKIE_DOMAIN.match?(domain)
          raise ArgumentError, "invalid cookie domain"
        end

        line << "; Domain=#{domain}"
      end
      line << "; Max-Age=#{max_age}" if max_age
      line << "; HttpOnly" if http_only
      line << "; SameSite=#{Response.header_safe(same_site)}" if same_site
      line << "; Secure" if secure
      @cookies << line
      nil
    end

    def delete_cookie(name, path: "/", domain: nil, http_only: true, same_site: "Lax", secure: false)
      set_cookie(name, "", path:, domain:, max_age: 0,
        http_only:, same_site:, secure:)
    end

    # The set-cookie lines, in the order added.
    attr_reader :cookies

    def [](name)
      # A nested [] makes Spinel trace header writes as possible JSON callbacks.
      @headers.dig(name.downcase)
    end

    # A name or value with CR or LF raises ArgumentError: it would split the response.
    def []=(name, value)
      @headers[Response.header_safe(name).downcase] = Response.header_safe(value.to_s)
    end

    # An empty String with room for a reply of this size, so appending does not regrow it.
    if RUBY_ENGINE == "spinel"
      def self.buffer(_size) = +""
    else
      def self.buffer(size) = String.new(capacity: size + 1024, encoding: Encoding::UTF_8)
    end

    def self.header_safe(str)
      raise ArgumentError, "CR or LF in a header: #{str.inspect}" if str.include?("\r") || str.include?("\n")

      str
    end

    def html(body) = respond_with("text/html; charset=utf-8", body)
    def json(body) = respond_with("application/json", body) # body is encoded JSON
    def text(body) = respond_with("text/plain", body)
    def file(content_type, body) = respond_with(content_type, body) # body: the file's bytes

    # The file at path as the body, streamed from disk by the server (or by Rack through
    # FileBody), never read whole.
    def send_path(content_type, path)
      @headers["content-type"] = content_type
      @headers["accept-ranges"] = "bytes"
      @body = ""
      @file_path = path
      @file_size = File.size(path)
      @file_offset = 0
      @file_length = @file_size
      @stream_block = nil
      @events_block = nil
      nil
    end

    # RFC 9110 §14: single byte range on a 200 GET/HEAD file response, honouring strong
    # If-Range against ETag. Malformed or multi-range headers fall through to the full
    # 200 response; an unsatisfiable single range answers 416.
    def apply_range(req)
      return unless @file_path && @status == 200

      method = req.method
      return unless method == "GET" || method == "HEAD"

      @headers["accept-ranges"] ||= "bytes"
      range_header = req.header("range")
      return if range_header.nil? || range_header.empty?

      if_range = req.header("if-range")
      return if if_range && !if_range.empty? && !if_range_matches?(if_range)

      spec = parse_single_range(range_header)
      first = spec[0]
      return if first == -2

      last = spec[1]
      if first < 0
        @status = 416
        @file_path = nil
        @file_offset = 0
        @file_length = 0
        @body = ""
        @headers.delete("content-type")
        @headers.delete("cache-control") # the file's lifetime: a cache could keep this error for a year
        @headers["content-range"] = "bytes */#{@file_size}"
        @headers["content-length"] = "0"
        return
      end

      @status = 206
      @file_offset = first
      @file_length = last - first + 1
      @headers["content-range"] = "bytes #{first}-#{last}/#{@file_size}"
      @headers["content-length"] = @file_length.to_s
      nil
    end

    def stream(content_type = nil, &block)
      raise ArgumentError, "stream requires a block" unless block

      @headers["content-type"] = Response.header_safe(content_type) if content_type
      @headers["x-accel-buffering"] ||= "no"
      @body = ""
      @file_path = nil
      @upgrade = nil
      @events_block = nil
      @stream_block = block
      nil
    end

    def events(keep_alive: 15.0, last_event_id: nil, &block)
      raise ArgumentError, "events requires a block" unless block

      @body = ""
      @file_path = nil
      @upgrade = nil
      @stream_block = nil
      @events_block = block
      @events_keep_alive = keep_alive
      @events_last_id = last_event_id
      nil
    end

    def clear_stream
      @stream_block = nil
      @events_block = nil
      nil
    end

    def body=(value)
      @file_path = nil
      @stream_block = nil
      @events_block = nil
      @body = value
    end

    def write(str)
      @file_path = nil
      @stream_block = nil
      @events_block = nil
      @body = @body.frozen? ? @body + str : @body << str
      nil
    end

    def redirect(location, status = 302)
      @status = status
      @stream_block = nil
      @events_block = nil
      self["location"] = location
      nil
    end

    # Appends the HTTP/1.1 response to out. A HEAD response keeps its content-length
    # and sends no body. Streaming and SSE responses omit content-length and use
    # transfer-encoding: chunked on HTTP/1.1 (connection: close on HTTP/1.0).
    def write_to(out, head = false, http10 = false)
      out << STATUS_LINES.fetch(@status) { "HTTP/1.1 #{@status} Unknown\r\n" }
      streaming = !@stream_block.nil? || !@events_block.nil?
      @headers.each do |name, value|
        next if streaming && name == "content-length"

        out << name << ": " << value << "\r\n"
      end
      @cookies.each { |line| out << "set-cookie: " << line << "\r\n" } unless @cookies.empty?
      return out << "\r\n" if NO_BODY.include?(@status)

      if streaming
        return out << "\r\n" if head

        if http10
          out << "connection: close\r\n" unless @headers.key?("connection")
        else
          out << "transfer-encoding: chunked\r\n" unless @headers.key?("transfer-encoding")
        end
        return out << "\r\n"
      end
      size = @file_path ? @file_length : @body.bytesize
      out << "content-length: " << size.to_s << "\r\n" unless @headers.key?("content-length")
      return out << "\r\n" if head || @file_path # a file follows: the server streams it

      out << "\r\n" << @body
    end

    # Rack gets several cookies as one set-cookie value joined by newlines, which
    # Rack servers split back into lines.
    def to_rack(head = false)
      headers = @headers.dup
      headers["set-cookie"] = @cookies.join("\n") unless @cookies.empty?
      return [@status, headers, []] if NO_BODY.include?(@status)

      if RUBY_ENGINE != "spinel" && @stream_block
        headers.delete("content-length")
        headers.delete("transfer-encoding")
        return [@status, headers, head ? [] : StreamBody.new(@stream_block)]
      end
      if RUBY_ENGINE != "spinel" && @events_block
        headers.delete("content-length")
        headers.delete("transfer-encoding")
        return [@status, headers, head ? [] : Road::Events::RackBody.new(@events_block, @events_keep_alive, @events_last_id)]
      end
      path = @file_path
      if path
        headers["content-length"] ||= @file_length.to_s
        body = if head
                 []
               elsif @status == 206
                 RangeFileBody.new(path, @file_offset, @file_length)
               else
                 FileBody.new(path)
               end
        return [@status, headers, body]
      end
      headers["content-length"] ||= @body.bytesize.to_s
      [@status, headers, head || @body.empty? ? [] : [@body]]
    end

    private

    # Strong comparison (RFC 9110 §13.1.5): both If-Range and ETag must be strong tags
    # (no W/ prefix) and byte-equal. Dates or weak tags fall through to the full 200.
    def if_range_matches?(if_range)
      val = if_range.b.strip
      return false unless val.match?(STRONG_ETAG)

      tag = @headers["etag"]
      return false if tag.nil? || tag.start_with?("W/")

      tag.b == val
    end

    RANGE_IGNORE = [-2, -2].freeze
    RANGE_UNSATISFIABLE = [-1, -1].freeze

    # Parses a single byte-range-spec against @file_size. Returns [first, last] when
    # satisfiable, [-1, -1] when unsatisfiable (416), or [-2, -2] when malformed or multi-range.
    def parse_single_range(header)
      m = BYTE_RANGE.match(header.b.strip)
      return RANGE_IGNORE if m.nil?

      start_s = m[1]
      end_s = m[2]
      return RANGE_IGNORE if start_s.empty? && end_s.empty?

      if start_s.empty?
        e = end_s.sub(/\A0+/, "")
        return RANGE_UNSATISFIABLE if e.empty? || @file_size == 0
        return [0, @file_size - 1] if e.length > 18

        suffix = e.to_i
        first = suffix >= @file_size ? 0 : @file_size - suffix
        return [first, @file_size - 1]
      end

      s = start_s.sub(/\A0+/, "")
      if end_s.empty?
        return RANGE_UNSATISFIABLE if s.length > 18

        first = s.empty? ? 0 : s.to_i
        return RANGE_UNSATISFIABLE if first >= @file_size

        return [first, @file_size - 1]
      end

      e = end_s.sub(/\A0+/, "")
      if s.length > 18 || e.length > 18
        gt = s.length == e.length ? s > e : s.length > e.length
        return RANGE_IGNORE if gt
        return RANGE_UNSATISFIABLE if s.length > 18

        first = s.empty? ? 0 : s.to_i
        return RANGE_UNSATISFIABLE if first >= @file_size

        return [first, @file_size - 1]
      end

      first = s.empty? ? 0 : s.to_i
      last = e.empty? ? 0 : e.to_i
      return RANGE_IGNORE if first > last
      return RANGE_UNSATISFIABLE if first >= @file_size

      last = @file_size - 1 if last >= @file_size
      [first, last]
    end

    def respond_with(content_type, body)
      @headers["content-type"] = content_type
      @file_path = nil
      @stream_block = nil
      @events_block = nil
      @body = body
      nil
    end
  end

  # Raised by halt, redirect and not_found! to stop a route or filter at once. It is
  # an Exception, not a StandardError, so `rescue => e` in app code lets it through.
  class Halt < Exception
    def initialize(status, body, not_found = false)
      super("halt")
      @status = status
      @body = body
      @not_found = not_found
    end

    def not_found? = @not_found

    # A String body is sent as text (unless a content type is set); a Hash or Array
    # is encoded as JSON, as Roda's json plugin does for r.halt(404, {error: ...}).
    def apply(res)
      if @status
        res.status = @status
        res.clear_stream
      end
      body = @body
      return unless body

      if body.is_a?(String)
        res.body = body
        res.headers["content-type"] ||= "text/plain"
      else
        res.json(JSON.generate(body))
      end
    end
  end

  # A before or after block, for every path or for those under a prefix. A prefix
  # segment ":name" matches any one segment ("/posts/:id/comments"), ":name(int)" only
  # digits.
  class Filter
    def initialize(prefix, action)
      @prefix = prefix.delete_suffix("/")
      @action = action
      @segments = @prefix.include?("/:") ? @prefix.split("/", -1) : nil
    end

    def call(path)
      @action.call if covers?(path)
    end

    # The same filter for an app mounted under base.
    def under(base) = Filter.new(Road.join(base, @prefix), @action)

    def covers?(path)
      return true if @prefix.empty? || path == @prefix
      return matches?(path.split("/", -1)) if @segments

      path.start_with?(@prefix) && path.getbyte(@prefix.length) == 47 # "/"
    end

    private

    def matches?(parts)
      segments = @segments
      return false if parts.length < segments.length

      segments.each_with_index do |segment, i|
        part = parts[i]
        ok = if !segment.start_with?(":") then segment == part
             elsif segment.end_with?("(int)") then Road.digits?(part)
             else !part.empty?
             end
        return false unless ok
      end
      true
    end
  end

  # An around block, for every path or for those under a prefix (Filter's rules). It
  # receives the request and a Next, and wraps everything inside it.
  class AroundFilter
    attr_reader :prefix

    def initialize(prefix, action)
      @prefix = prefix
      @scope = Filter.new(prefix, NOTHING)
      @action = action
    end

    def covers?(path) = @scope.covers?(path)
    def wrap(req, rest) = @action.call(req, rest)
    def under(base) = AroundFilter.new(Road.join(base, @prefix), @action)
  end

  NOTHING = -> {}

  # The rest of a request, for an around block: call runs the inner around blocks, the
  # before filters, the route (or 404/405) and the after filters, and returns the
  # Response. A second call returns the same Response without running anything again.
  class Next
    def initialize(router, req, res, node, route, values, index)
      @router = router
      @req = req
      @res = res
      @node = node
      @route = route
      @values = values
      @index = index
      @called = false
    end

    def call
      return @res if @called

      @called = true
      @router.wrapped(@index, @req, @res, @node, @route, @values)
    end
  end

  # An action and the names of the path parameters it receives, in order. method and
  # pattern are kept so mount can add the route to another app.
  class Route
    attr_reader :method, :pattern, :param_names, :action, :max_body, :name, :slots, :ints, :source_pattern,
      :on_loop

    def initialize(method, pattern, param_names, action, ints = [], max_body = -1, name = nil, slots = nil,
                   source_pattern = nil, on_loop = false)
      @method = method
      @pattern = pattern
      @param_names = param_names
      @action = action
      @ints = ints # positions of :name(int) values, passed to the block as Integers
      @max_body = max_body # bytes; -1: the server's default (MAX_BODY natively)
      @name = name
      @slots = slots # nil for plain routes; else maps block arg index -> values index (-1 => nil)
      @source_pattern = source_pattern
      @on_loop = on_loop # on: :loop, so the event loop runs it instead of a pool thread
    end

    def declared_pattern = @source_pattern || @pattern

    def call(req, values)
      req.route_params(@param_names, values)
      slots = @slots
      if slots
        args = slots.map { |i| i < 0 ? nil : values[i] }
        @ints.each { |i| args[i] = args[i].to_i unless args[i].nil? }
        return @action.call(*args)
      end
      return @action.call(*values) if @ints.empty?

      args = values.dup # params keeps the matched Strings
      @ints.each { |i| args[i] = args[i].to_i }
      @action.call(*args)
    end
  end

  class Node
    attr_reader :children, :routes
    attr_accessor :param_child, :int_child, :splat_child, :ext_node

    def initialize
      @children = {}
      @routes = {}
      @param_child = nil
      @int_child = nil
      @splat_child = nil
      @ext_node = nil
    end

    def child(segment) = @children[segment] ||= Node.new

    def routes? = !@routes.empty?

    def allow = @routes.keys.join(", ")
  end

  HTTP_METHODS = %w[GET HEAD POST PUT PATCH DELETE OPTIONS].freeze
  OVERRIDABLE_METHODS = %w[PUT PATCH DELETE].freeze
  POST_OVERRIDE_METHODS = %w[POST PUT PATCH DELETE].freeze
  OBSERVERS = []
  @observing = false
  @dispatching = false

  def self.dispatching?
    if RUBY_ENGINE == "spinel"
      @dispatching
    else
      !Thread.current[:road_context].nil?
    end
  end

  def self.set_dispatching(value) = @dispatching = value ? true : false

  # stream and events blocks run after dispatch has returned. Natively the one shared
  # context still holds their request then; on CRuby the block gets its request's
  # context back, so params, header and session read the same on both runtimes.
  def self.in_request(block)
    if RUBY_ENGINE == "spinel"
      block
    else
      ctx = Thread.current[:road_context]
      return block if block.nil? || ctx.nil?

      lambda { |arg|
        local = Thread.current
        outer = local[:road_context]
        local[:road_context] = ctx
        begin
          block.call(arg)
        ensure
          local[:road_context] = outer
        end
      }
    end
  end

  def self.observing?
    if RUBY_ENGINE == "spinel"
      @observing ? true : false
    else
      Thread.current[:road_observing] == true
    end
  end

  def self.set_observing(value)
    if RUBY_ENGINE == "spinel"
      @observing = value ? true : false
    else
      Thread.current[:road_observing] = value ? true : nil
    end
    nil
  end

  class Router
    attr_reader :table, :around, :before, :after, :not_found, :error, :default_headers, :observer,
      :request_id_enabled, :request_id_header
    attr_accessor :store, :log_requests, :clock, :method_override, :server_max_body

    def initialize
      @root = Node.new
      @table = [] # every Route, in the order added
      @req = Request.new
      @res = Response.new
      @cached_req = Request.new
      @cached_res = Response.new
      @around = [] # AroundFilter, outermost first
      @before = []
      @after = []
      @not_found = [] # the last one registered is used
      @error = []
      @store = NO_SESSIONS # replaced by sessions
      @file_to_send = nil
      @file_offset = 0
      @file_length = -1
      @stream_to_send = nil
      @events_to_send = nil
      @events_keep_alive = 15.0
      @events_last_id = nil
      @upgrade_to = nil
      @upgrade_protocol = nil
      # lowercase name => value, set on every response first
      @default_headers = { "x-frame-options" => "SAMEORIGIN", "x-content-type-options" => "nosniff" }
      @log_requests = false
      @clock = nil # a block returning seconds as a Float; nil means the monotonic clock
      @observer = nil
      @observer_errors = 0
      @observer_pid = 0
      @request_id_enabled = false
      @request_id_header = "x-request-id"
      @request_id_trust_mode = 0 # 0: never, 1: always (behind trusted proxy), 2: :private, 3: explicit list
      @request_id_trusted_proxies = []
      @request_id_generator = nil
      @request_id_lock = Road::Lock.new
      @request_id_pid = 0
      @request_id_seq = 0
      @request_id_prefix = ""
      @method_override = NO_METHOD_OVERRIDE
      @server_max_body = -1
    end

    def configure_request_ids(header: "X-Request-Id", trust_proxy: false, generator: nil)
      header_str = header.to_s
      raise ArgumentError, "invalid request_id header name: #{header.inspect}" unless Road.valid_header_name?(header_str)

      mode = 0
      trusted = []
      if trust_proxy == false || trust_proxy.nil?
        mode = 0
      elsif trust_proxy == true
        mode = 1
      elsif trust_proxy == :private
        mode = 2
      elsif trust_proxy.is_a?(Array)
        trust_proxy.each do |addr|
          raise ArgumentError, "trust_proxy entries must be non-empty Strings" unless addr.is_a?(String) && !addr.strip.empty?

          trusted << addr.strip.downcase
        end
        mode = 3
      else
        raise ArgumentError, "trust_proxy must be false, true, :private, or an Array of proxy addresses"
      end
      @request_id_enabled = true
      @request_id_header = header_str.downcase
      @request_id_trust_mode = mode
      @request_id_trusted_proxies = trusted
      @request_id_generator = generator
      nil
    end

    # Boot-time optional instrumentation sink; nil detaches. Spans already open
    # finish on the sink that saw them start.
    def observer=(sink)
      @observer = sink
      if sink.nil?
        @observer_pid = 0
      else
        @observer_pid = Process.pid
        notify_hello(sink)
      end
      sink
    end

    def observer_errors
      check_observer_fork unless @observer.nil?
      @observer_errors
    end

    # True when request_ids trusts proxies by address: the server then passes the client's
    # address to respond, since the native server knows it only through its transport.
    def wants_remote_addr? = @request_id_trust_mode >= 2

    # Resets per-process observer and request-id generator bookkeeping in a forked child.
    def reset_after_fork
      @observer_errors = 0
      @observer_pid = @observer.nil? ? 0 : Process.pid
      @request_id_pid = 0
      @request_id_seq = 0
      @request_id_prefix = ""
      Road.set_observing(false)
      OBSERVERS.clear if RUBY_ENGINE == "spinel"
      nil
    end

    # Returns the observer for a new span, or nil when detached or re-entering
    # from inside an observer callback.
    def active_observer
      sink = @observer
      return nil if sink.nil?

      check_observer_fork
      Road.observing? ? nil : sink
    end

    def observe_phase(sink, name)
      notify_phase_start(sink, name)
      outcome = "ok"
      begin
        yield
      rescue Halt
        outcome = "halted"
        raise
      rescue Exception
        outcome = "error"
        raise
      ensure
        notify_phase_finish(sink, outcome)
      end
    end

    def add(method, pattern, action, max_body = -1, name = nil, slots = nil, slot_ints = nil, source_pattern = nil,
            on_loop = false)
      route_name = nil
      unless name.nil?
        route_name = name.to_s
        raise ArgumentError, "invalid route name #{name.inspect}: use lowercase letters, digits and _" unless route_name.match?(/\A[a-z][a-z0-9_]*\z/)
      end
      if slots.nil? && (expanded = Road.expand_route_patterns(pattern))
        last = nil
        expanded.each do |item|
          last = add_plain(method, item.pattern, action, max_body, route_name, item.slots, item.ints, pattern, on_loop)
        end
        return last
      end
      add_plain(method, pattern, action, max_body, route_name, slots, slot_ints, source_pattern, on_loop)
    end

    def add_plain(method, pattern, action, max_body, route_name, slots, slot_ints, source_pattern = nil,
                  on_loop = false)
      segments = pattern.delete_prefix("/").split("/", -1)
      segments = [] if pattern == "/" || pattern.empty?
      names = []
      ints = []
      node = segments.each_with_index.reduce(@root) do |parent, (segment, i)|
        ext_at = segment.rindex(".:")
        if ext_at && ext_at > 0 && ext_at < segment.length - 2
          stem = segment[0, ext_at]
          ext_name = segment[ext_at + 2, segment.length - ext_at - 2]
          ext = parent.ext_node ||= Node.new
          child = if stem.start_with?(":") && stem.end_with?("(int)") && stem.length > 6
                    ints << names.length
                    names << stem[1...-5]
                    ext.int_child ||= Node.new
                  elsif stem.start_with?(":") && stem.length > 1
                    names << stem[1..]
                    ext.param_child ||= Node.new
                  else
                    ext.child(stem)
                  end
          names << ext_name
          child
        elsif segment.start_with?(":") && segment.end_with?("(int)") && segment.length > 6
          ints << names.length
          names << segment[1...-5]
          parent.int_child ||= Node.new
        elsif segment.start_with?(":") && segment.length > 1
          names << segment[1..]
          parent.param_child ||= Node.new
        elsif segment.start_with?("*") && segment.length > 1
          raise ArgumentError, "*splat segment must be trailing" unless i == segments.length - 1

          names << segment[1..]
          parent.splat_child ||= Node.new
        else
          parent.child(segment)
        end
      end
      route = Route.new(method, pattern, names, action, slot_ints || ints, max_body, route_name, slots,
        source_pattern, on_loop)
      @table << route
      node.routes[method] = route
    end

    # The event loop's entry for a Road::Server#cached_get lookup: no filters, no
    # session, no router. Returns the response bytes, or nil to take the normal path.
    # A weak ETag the lookup set is matched against If-None-Match here, so a kept page
    # answers 304 from the loop instead of falling through to a full dispatch.
    def cached_reply_for(method, target, head, peer, lookup)
      return nil if @log_requests || @observer || @request_id_generator || !target.is_a?(String)

      qmark = target.index("?")
      if qmark
        path = target.byteslice(0, qmark)
        query = target.byteslice(qmark + 1, target.bytesize - qmark - 1)
      else
        path = target
        query = ""
      end
      req = @cached_req.reset(method, path, query, head, "", nil, nil, peer)
      return nil if req.header("range") || req.header("upgrade")

      res = @cached_res.reset
      defaults(res) unless @default_headers.empty?
      return nil unless lookup.call(req, res) == true
      return nil unless res.status == 200 && res.cookies.empty? && !res.file_path &&
                        !res.stream_block && !res.events_block && !res.upgrade

      head_only = method == "HEAD"
      # A conditional request is only answered here when the lookup set a validator to
      # compare against. Without one, the normal dispatch decides, as it did before.
      field = req.header("if-none-match")
      tag = res.headers["etag"]
      return nil if field && tag.nil?

      if field && cached_reply_fresh?(field, tag)
        res.status = 304
        res.body = ""
        res.headers.delete("content-length")
        res.headers.delete("content-encoding")
        head_only = true
      end

      res.headers[@request_id_header] = resolve_request_id(req) if @request_id_enabled
      res.write_to(Response.buffer(res.body.bytesize), head_only)
    end

    CACHED_TAG_LIST = %r{\A[ \t]*(?:(?:W/)?"[\x21\x23-\x7e\x80-\xff]*"[ \t]*)?(?:,[ \t]*(?:(?:W/)?"[\x21\x23-\x7e\x80-\xff]*"[ \t]*)?)*\z}n
    CACHED_QUOTED_TAG = /"[\x21\x23-\x7e\x80-\xff]*"/n

    # True when the client already holds the entity the lookup just produced. Kept here,
    # rather than in road/conditional_get, so the base loop needs no extra require.
    def cached_reply_fresh?(field, tag)
      field = field.b
      return true if field.match?(/\A[ \t]*\*[ \t]*\z/)
      return false unless field.match?(CACHED_TAG_LIST)

      quoted = tag.start_with?("W/") ? tag.byteslice(2, tag.bytesize - 2) : tag
      field.scan(CACHED_QUOTED_TAG).include?(quoted)
    end

    # The native entry: one request in, the HTTP response appended to out. A file,
    # stream, or SSE response appends only its head; file_to_send / stream_to_send /
    # events_to_send then tell the server what to send next.
    def serve(method, path, query, head, body, out, body_path = nil, http_version = "HTTP/1.1", remote_addr = nil)
      reentered = Road.dispatching? || (!@observer.nil? && Road.observing?)
      if reentered
        req = Request.new.reset(method, path, query, head, body, nil, body_path, remote_addr)
        res = dispatch(req, Response.new)
      else
        req = @req.reset(method, path, query, head, body, nil, body_path, remote_addr)
        res = dispatch(req, @res.reset)
      end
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

    # Result of an isolated request dispatch (no shared router state mutated).
    class DispatchResult
      attr_reader :out, :file_to_send, :file_offset, :file_length, :upgrade_to, :upgrade_protocol,
        :stream_to_send, :events_to_send, :events_keep_alive, :events_last_id

      def initialize(out, file_to_send, upgrade_to, stream_to_send = nil, events_to_send = nil,
                     events_keep_alive = 15.0, events_last_id = nil, upgrade_protocol = nil,
                     file_offset = 0, file_length = -1)
        @out = out
        @file_to_send = file_to_send
        @file_offset = file_offset
        @file_length = file_length
        @upgrade_to = upgrade_to
        @upgrade_protocol = upgrade_protocol
        @stream_to_send = stream_to_send
        @events_to_send = events_to_send
        @events_keep_alive = events_keep_alive
        @events_last_id = events_last_id
      end
    end

    # Road::Server's handler interface (lib/road/server.rb); head is the raw header block.
    def respond(method, target, head, body, out, body_path = nil, http_version = "HTTP/1.1", remote_addr = nil)
      path, query = target.split("?", 2)
      serve(method, path, query || "", head, body, out, body_path, http_version, remote_addr)
    end

    # Thread-safe dispatch returning a self-contained DispatchResult without touching
    # @req, @res, @file_to_send, @stream_to_send, @events_to_send or @upgrade_to on this Router.
    def respond_isolated(method, target, head, body, body_path = nil, http_version = "HTTP/1.1", remote_addr = nil)
      path, query = target.split("?", 2)
      req = Request.new.reset(method, path, query || "", head, body, nil, body_path, remote_addr)
      res = dispatch(req, Response.new)
      out = Response.buffer(res.body.bytesize)
      res.write_to(out, method == "HEAD", http_version == "HTTP/1.0")
      no_body = method == "HEAD" || NO_BODY.include?(res.status)
      upgrade = res.status == 101 ? res.upgrade : nil
      upgrade_protocol = res.status == 101 ? res.upgrade_protocol : nil
      file = no_body ? nil : res.file_path
      file_offset = no_body ? 0 : res.file_offset
      file_length = no_body ? -1 : res.file_length
      stream = no_body ? nil : res.stream_block
      events = no_body ? nil : res.events_block
      req.cleanup
      DispatchResult.new(out, file, upgrade, stream, events, res.events_keep_alive, res.events_last_id,
        upgrade_protocol, file_offset, file_length)
    end

    # The body limit of the route that would serve method and target, in bytes, or -1
    # when that route sets none (or no route matches): the server's default applies.
    # Both servers ask before reading the body, so a body over it never reaches a route.
    # When method_override is on, a POST may target a PUT, PATCH or DELETE route at the
    # same path, so the pre-read limit is the highest across those routes; run then
    # enforces the final matched route's own limit before filters or the action run.
    def body_limit(method, target, default_limit = -1)
      unless @method_override.override_enabled? && method == "POST"
        route = match_route(method, target)
        return route ? route.max_body : -1
      end
      q = target.index("?")
      path = q ? target[0, q] : target
      node = find(path, [])
      return -1 unless node

      best = -1
      any = false
      unbounded = false
      POST_OVERRIDE_METHODS.each do |candidate|
        route = route_for(node, candidate)
        next unless route

        any = true
        if route.max_body < 0
          if default_limit >= 0
            best = default_limit if default_limit > best
          else
            unbounded = true
          end
        elsif route.max_body > best
          best = route.max_body
        end
      end
      return -1 unless any

      unbounded ? -1 : best
    end

    # True when this app has any on: :loop route, so a server can skip the lookup below
    # entirely when it has none.
    def any_loop_routes? = @table.any?(&:on_loop)

    # True when the route for method and target asked for on: :loop, so the event loop
    # runs it instead of queuing it. Unknown routes answer false: a 404 is the router's
    # to give, on a pool thread, where a not_found block may do real work.
    def route_on_loop?(method, target)
      route = match_route(method, target)
      !route.nil? && route.on_loop
    end

    # True when a route matches method and target (used before answering 100-continue).
    def route_exists?(method, target)
      return !match_route(method, target).nil? unless @method_override.override_enabled? && method == "POST"

      q = target.index("?")
      path = q ? target[0, q] : target
      node = find(path, [])
      return false unless node

      POST_OVERRIDE_METHODS.any? { |candidate| !route_for(node, candidate).nil? }
    end

    # True when any HTTP method is registered for target (used by Road::Assets so
    # route 405s and route-level 404s stay separate from static/SPA asset serving).
    def path_matched?(target)
      q = target.index("?")
      path = q ? target[0, q] : target
      !find(path, []).nil?
    end

    # After respond: the file, stream, events or WebSocket upgrade to handle next, or nil.
    attr_reader :file_to_send
    attr_reader :file_offset
    attr_reader :file_length
    attr_reader :stream_to_send
    attr_reader :events_to_send
    attr_reader :events_keep_alive
    attr_reader :events_last_id
    attr_reader :upgrade_to
    attr_reader :upgrade_protocol

    # The Rack entry, for CRuby servers.
    def call(env)
      req = Request.new.reset(env["REQUEST_METHOD"] || "GET", env["PATH_INFO"] || "/",
        env["QUERY_STRING"] || "", "", nil, env)
      begin
        if RUBY_ENGINE != "spinel"
          limit = body_limit(req.method, req.path)
          if limit >= 0
            status = req.read_limited_body(limit)
            return [status, { "content-length" => "0" }, []] unless status.zero?
          end
        end
        res = dispatch(req, Response.new)
      ensure
        req.cleanup
      end
      # A route that called websocket(handler): Road::WebSocket takes the socket over
      # through rack.hijack, or refuses loudly where the server has none.
      return Road::WebSocket.rack(env, res) if RUBY_ENGINE != "spinel" && res.status == 101 && res.upgrade
      return Road::Events.rack(env, res) if RUBY_ENGINE != "spinel" && res.events_block && req.method != "HEAD" && !NO_BODY.include?(res.status)

      res.to_rack(req.method == "HEAD")
    end

    private

    # Native: one context per process, as the event loop serves one request at a time.
    # CRuby: each call gets its own context for this thread, and the caller's comes back
    # afterwards, so overlapping Rack threads and nested calls never see each other's
    # request. The branch folds away before Spinel analyses it, so no Thread is linked.
    def dispatch(req, res)
      if RUBY_ENGINE == "spinel"
        if Road.dispatching?
          ctx = CURRENT
          s_req = ctx.req
          s_res = ctx.res
          s_store = ctx.store
          s_sess = ctx.session
          s_json = ctx.session_json
          s_issued = ctx.session_issued_at
          s_sid = ctx.session_id
          s_acc = ctx.session_account
          s_obs = ctx.observer
          s_router = ctx.observer_router
          s_out = ctx.request_outcome
          s_flash = ctx.flash
          s_locale = ctx.locale
          s_rid = ctx.request_id
          s_memo = ctx.memo
          begin
            run(req, res)
          ensure
            ctx.req = s_req
            ctx.res = s_res
            ctx.store = s_store
            ctx.session = s_sess
            ctx.session_json = s_json
            ctx.session_issued_at = s_issued
            ctx.session_id = s_sid
            ctx.session_account = s_acc
            ctx.observer = s_obs
            ctx.observer_router = s_router
            ctx.request_outcome = s_out
            ctx.flash = s_flash
            ctx.locale = s_locale
            ctx.request_id = s_rid
            ctx.memo = s_memo
          end
        else
          Road.set_dispatching(true)
          begin
            run(req, res)
          ensure
            Road.set_dispatching(false)
          end
        end
      else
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
    end

    def run(req, res)
      start = @log_requests ? now : 0.0
      ctx = CURRENT
      ctx.req = req
      ctx.res = res
      store = @store
      ctx.store = store
      ctx.session = nil
      ctx.session_issued_at = -1
      ctx.session_id = ""
      ctx.session_account = ""
      ctx.flash = nil
      ctx.locale = nil
      ctx.memo = nil
      rid = @request_id_enabled ? resolve_request_id(req) : nil
      ctx.request_id = rid
      req.request_id = rid
      defaults(res) unless @default_headers.empty?
      res.headers[@request_id_header] = rid if rid
      was_post = @method_override.override_enabled? && req.method == "POST"
      values = []
      node = find(req.path, values)
      # The form is read before any filter, so only where a route could use its method.
      if was_post && OVERRIDABLE_METHODS.any? { |name| !route_for(node, name).nil? }
        begin
          @method_override.rewrite_method(req)
        rescue StandardError => e
          failed(req, res, e)
          return res
        end
      end
      route = route_for(node, req.method)
      req.route_pattern = route.declared_pattern if route
      if was_post
        final_limit = route && route.max_body >= 0 ? route.max_body : @server_max_body
        if final_limit >= 0
          code = req.check_body_limit(final_limit)
          if code != 0
            res.status = code
            res.body = ""
            return res
          end
        end
      end
      sink = active_observer
      if sink.nil?
        if RUBY_ENGINE == "spinel" && !ctx.observer.nil?
          prev_observer = ctx.observer
          prev_router = ctx.observer_router
          ctx.observer = nil
          ctx.observer_router = nil
          begin
            wrapped(0, req, res, node, route, values)
            res.apply_range(req)
            if ctx.session && res.status < 500
              Road.commit_flash(ctx) if ctx.flash
              protect(req, res) { store.save_session(ctx) }
            end
          ensure
            ctx.observer = prev_observer
            ctx.observer_router = prev_router
          end
        else
          wrapped(0, req, res, node, route, values)
          res.apply_range(req)
          if ctx.session && res.status < 500
            Road.commit_flash(ctx) if ctx.flash
            protect(req, res) { store.save_session(ctx) }
          end
        end
      else
        run_observed(sink, ctx, req, res, node, route, values, store)
      end
      log(req, res, start) if @log_requests
      res
    end

    def run_observed(sink, ctx, req, res, node, route, values, store)
      prev_observer = ctx.observer
      prev_router = ctx.observer_router
      prev_outcome = ctx.request_outcome
      nested = enter_observer(ctx, sink)
      ctx.observer = sink
      ctx.observer_router = self
      ctx.request_outcome = "ok"
      if nested
        notify_phase_start(sink, "nested_request")
      else
        notify_request_start(sink, req.method, route ? route.pattern : "(unmatched)")
      end
      begin
        wrapped(0, req, res, node, route, values)
        res.apply_range(req)
        if ctx.session && res.status < 500
          Road.commit_flash(ctx) if ctx.flash
          protect(req, res) do
            observe_phase(sink, "session.save") { store.save_session(ctx) }
          end
        end
      rescue Exception
        ctx.request_outcome = "error"
        raise
      ensure
        outcome = res.status >= 500 ? "error" : ctx.request_outcome
        if nested
          notify_phase_finish(sink, outcome)
        else
          notify_request_finish(sink, res.status, outcome)
        end
        leave_observer
        ctx.observer = prev_observer
        ctx.observer_router = prev_router
        ctx.request_outcome = prev_outcome
      end
    end

    def enter_observer(ctx, sink)
      if RUBY_ENGINE == "spinel"
        nested = OBSERVERS.any? { |s| s.equal?(sink) }
        OBSERVERS << sink
        nested
      else
        enclosing_observer?(ctx, sink)
      end
    end

    def leave_observer
      OBSERVERS.pop if RUBY_ENGINE == "spinel"
    end

    def enclosing_observer?(ctx, sink)
      cur = ctx.outer
      while cur
        return true if cur.observer.equal?(sink)

        cur = cur.outer
      end
      false
    end

    def check_observer_fork
      pid = Process.pid
      return if @observer_pid == pid

      reset_after_fork
    end

    def notify_hello(sink)
      return if Road.observing?

      Road.set_observing(true)
      begin
        sink.hello("road", "request,phase")
      rescue StandardError
        @observer_errors += 1
      ensure
        Road.set_observing(false)
      end
    end

    def notify_request_start(sink, method, route)
      return if Road.observing?

      m = HTTP_METHODS.include?(method) ? method : "OTHER"
      Road.set_observing(true)
      begin
        sink.request_start(m, route)
      rescue StandardError
        @observer_errors += 1
      ensure
        Road.set_observing(false)
      end
    end

    def notify_request_finish(sink, status, outcome)
      return if Road.observing?

      Road.set_observing(true)
      begin
        sink.request_finish(status, outcome)
      rescue StandardError
        @observer_errors += 1
      ensure
        Road.set_observing(false)
      end
    end

    def notify_phase_start(sink, name)
      return if Road.observing?

      Road.set_observing(true)
      begin
        sink.phase_start(name.to_s)
      rescue StandardError
        @observer_errors += 1
      ensure
        Road.set_observing(false)
      end
    end

    def notify_phase_finish(sink, outcome)
      return if Road.observing?

      Road.set_observing(true)
      begin
        sink.phase_finish(outcome)
      rescue StandardError
        @observer_errors += 1
      ensure
        Road.set_observing(false)
      end
    end

    def any_covers?(filters, path)
      filters.each { |filter| return true if filter.covers?(path) }
      false
    end

    def mark_halted
      ctx = CURRENT
      ctx.request_outcome = "halted" if ctx.request_outcome == "ok"
    end

    def now
      clock = @clock
      clock ? clock.call : Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # One line per request on stdout, flushed: "GET /posts/1 200 0.215ms". When
    # request_ids is enabled, appends " request_id=<id>". The duration is whole
    # microseconds, printed as milliseconds with three decimals.
    def log(req, res, start)
      us = ((now - start) * 1_000_000).round
      rid = CURRENT.request_id
      if rid
        $stdout.puts "#{req.method} #{req.path} #{res.status} #{us / 1000}.#{(us % 1000).to_s.rjust(3, "0")}ms request_id=#{rid}"
      else
        $stdout.puts "#{req.method} #{req.path} #{res.status} #{us / 1000}.#{(us % 1000).to_s.rjust(3, "0")}ms"
      end
      # A native binary block-buffers stdout into a pipe (journald, podman logs): without the
      # flush, lines show up only when the buffer fills or the process exits.
      $stdout.flush
    end

    def resolve_request_id(req)
      if @request_id_trust_mode != 0
        inbound = req.header(@request_id_header)
        return inbound if inbound && trusted_proxy_request?(req) && Road.valid_request_id?(inbound)
      end
      next_request_id
    end

    def trusted_proxy_request?(req)
      mode = @request_id_trust_mode
      return false if mode == 0
      return true if mode == 1

      remote = req.remote_addr
      return false if remote.nil? || remote.empty?
      return Road.proxy_address?(remote) if mode == 2

      @request_id_trusted_proxies.include?(remote.strip.downcase)
    end

    def next_request_id
      gen = @request_id_generator
      if gen
        val = @request_id_lock.synchronize { gen.call }
        raise ArgumentError, "request_id generator returned invalid value: #{val.inspect}" unless Road.valid_request_id?(val)

        return val
      end
      @request_id_lock.lock
      begin
        pid = Process.pid
        if @request_id_pid != pid
          @request_id_pid = pid
          @request_id_seq = 0
          @request_id_prefix = Road.random_hex8
        end
        @request_id_seq += 1
        "#{@request_id_prefix}-#{@request_id_seq.to_s(16)}"
      ensure
        @request_id_lock.unlock
      end
    end

    public

    # The around blocks from index on that cover the path, each wrapping the next; inside
    # the last, the before filters, the route (or 404/405) and the after filters. A block
    # that never calls its Next answers by itself (halt, or by writing the response): the
    # route and the after filters do not run. halt and errors in a block are answered as
    # in a route. Returns the Response.
    def wrapped(index, req, res, node, route, values)
      around = @around
      i = index
      i += 1 while i < around.length && !around[i].covers?(req.path)
      if i >= around.length
        handle(node, route, req, res, values)
        run_after(req, res) unless @after.empty?
        return res
      end
      begin
        sink = index == 0 ? CURRENT.observer : nil
        if sink.nil?
          around[i].wrap(req, Next.new(self, req, res, node, route, values, i + 1))
        else
          observe_phase(sink, "around") do
            around[i].wrap(req, Next.new(self, req, res, node, route, values, i + 1))
          end
        end
      rescue Halt => e
        mark_halted
        e.apply(res)
        protect(req, res) { missing(res) } if e.not_found?
      rescue StandardError => e
        failed(req, res, e)
      end
      res
    end

    private

    def run_after(req, res)
      sink = CURRENT.observer
      if sink.nil?
        protect(req, res) { @after.each { |filter| filter.call(req.path) } }
      elsif any_covers?(@after, req.path)
        protect(req, res) do
          observe_phase(sink, "after") { @after.each { |filter| filter.call(req.path) } }
        end
      end
    end

    # Before filters, then the route, 405 or 404. halt stops here; an error answers 500
    # (logged to stderr, the process keeps serving) or whatever the error handler says.
    def handle(node, route, req, res, values)
      sink = CURRENT.observer
      if sink.nil?
        @before.each { |filter| filter.call(req.path) } unless @before.empty?
        if route
          answer(route, req, res, values)
        elsif node
          res.status = 405
          res["allow"] = node.allow
        else
          missing(res)
        end
      else
        observe_phase(sink, "before") { @before.each { |filter| filter.call(req.path) } } if !@before.empty? && any_covers?(@before, req.path)
        if route
          observe_phase(sink, "handler") { answer(route, req, res, values) }
        elsif node
          res.status = 405
          res["allow"] = node.allow
        else
          missing(res)
        end
      end
    rescue Halt => e
      mark_halted
      e.apply(res)
      protect(req, res) { missing(res) } if e.not_found?
    rescue StandardError => e
      failed(req, res, e)
    end

    # HEAD falls back to the GET route.
    def route_for(node, method)
      return nil unless node

      route = node.routes[method]
      return route if route || method != "HEAD"

      node.routes["GET"]
    end

    def match_route(method, target)
      q = target.index("?")
      path = q ? target[0, q] : target
      values = []
      route_for(find(path, values), method)
    end

    def missing(res)
      res.status = 404
      return if @not_found.empty?

      sink = CURRENT.observer
      if sink.nil?
        returned(res, @not_found.last.call)
      else
        observe_phase(sink, "not_found") { returned(res, @not_found.last.call) }
      end
    end

    def answer(route, req, res, values)
      value = route.call(req, values)
      warn_unsent(route, res, value) unless RUBY_ENGINE == "spinel"
      returned(res, value)
    end

    # Sinatra sends a String that a route returns. Road doesn't, as it may be no answer at all
    # (session["token"] = token), so it says so, once for each route and without the String.
    # Not for a helper's own result, such as set_header's.
    def warn_unsent(route, res, value)
      return unless value.is_a?(String) && !value.empty? && res.status == 200 && res.body.empty?
      return unless res.file_path.nil? && res.stream_block.nil? && res.events_block.nil? && res.cookies.empty?
      return if res.headers.value?(value)

      name = "#{route.method} #{route.declared_pattern}"
      @unsent ||= {}
      return if @unsent[name]

      @unsent[name] = true
      warn "road: #{name} returned a String, which is not sent: use text(...) or html(...), or status 204 for an empty answer"
    end

    # A route, not_found or error block that returns a Hash or Array and wrote no body
    # answers it as JSON, like Roda's json plugin. Other return values are ignored.
    def returned(res, value)
      return unless value.is_a?(Hash) || value.is_a?(Array)

      return unless res.body.empty? && res.file_path.nil? && res.stream_block.nil? && res.events_block.nil?

      res.json(JSON.generate(value))
    end

    # Runs a handler or after filter: halt applies, an error goes to failed.
    def protect(req, res)
      yield
    rescue Halt => e
      mark_halted
      e.apply(res)
    rescue StandardError => e
      failed(req, res, e)
    end

    def failed(req, res, error)
      CURRENT.request_outcome = "error"
      rid = CURRENT.request_id
      if rid
        warn "#{req.method} #{req.path}: #{error.message} (#{error.class}) request_id=#{rid}"
      else
        warn "#{req.method} #{req.path}: #{error.message} (#{error.class})"
      end
      res.reset
      defaults(res) unless @default_headers.empty?
      res.headers[@request_id_header] = rid if rid
      res.status = 500
      return res.text("Internal Server Error") if @error.empty?

      sink = CURRENT.observer
      if sink.nil?
        returned(res, @error.last.call(error))
      else
        observe_phase(sink, "error") { returned(res, @error.last.call(error)) }
      end
    rescue Halt => e
      e.apply(res)
    rescue StandardError => e
      if rid
        warn "#{req.method} #{req.path}: error handler: #{e.message} (#{e.class}) request_id=#{rid}"
      else
        warn "#{req.method} #{req.path}: error handler: #{e.message} (#{e.class})"
      end
      res.reset
      defaults(res) unless @default_headers.empty?
      res.headers[@request_id_header] = rid if rid
      res.status = 500
      res.text "Internal Server Error"
    end

    # The default_headers, before anything else writes the response, so a route can
    # still change them. failed puts them back after it resets the response.
    def defaults(res)
      headers = res.headers
      @default_headers.each { |name, value| headers[name] = value }
    end

    def find(path, values)
      return nil unless path.start_with?("/")

      segments = path == "/" ? [] : path[1..].split("/", -1)
      return @root if segments.empty? && @root.routes?
      return splat(@root, segments, 0, values) if segments.empty?

      match(@root, segments, 0, values)
    end

    # Static first, then :name(int) for digits, then :param, then *splat; a branch
    # that dead-ends gives its captured values back and the next kind is tried.
    def match(node, segments, i, values)
      return (node.routes? ? node : nil) if i == segments.length

      segment = segments[i]
      if (static = node.children[segment]) && (found = match(static, segments, i + 1, values))
        return found
      end

      if node.int_child && Road.digits?(segment)
        values << segment
        found = match(node.int_child, segments, i + 1, values)
        return found if found

        values.pop
      end
      if (ext = node.ext_node) && segment.include?(".")
        found = match_ext(ext, segment, segments, i, values)
        return found if found
      end
      if node.param_child && !segment.empty?
        values << Road.unescape_path(segment)
        found = match(node.param_child, segments, i + 1, values)
        return found if found

        values.pop
      end
      splat(node, segments, i, values)
    end

    def match_ext(ext, segment, segments, i, values)
      dot = segment.rindex(".")
      return nil if dot.nil? || dot == 0 || dot == segment.length - 1

      stem = segment[0, dot]
      suffix = Road.unescape_path(segment[dot + 1, segment.length - dot - 1])
      return nil if suffix.empty?

      if (static = ext.children[stem])
        values << suffix
        found = match(static, segments, i + 1, values)
        return found if found

        values.pop
      end
      if ext.int_child && Road.digits?(stem)
        values << stem
        values << suffix
        found = match(ext.int_child, segments, i + 1, values)
        return found if found

        values.pop
        values.pop
      end
      if ext.param_child && !stem.empty?
        values << Road.unescape_path(stem)
        values << suffix
        found = match(ext.param_child, segments, i + 1, values)
        return found if found

        values.pop
        values.pop
      end
      nil
    end

    def splat(node, segments, i, values)
      rest = node.splat_child
      return nil unless rest&.routes?

      values << Road.unescape_path(segments[i..].join("/"))
      rest
    end
  end

  # Where session data lives between requests. Road keeps only this hook, so an app
  # without sessions links no crypto; lib/road/session.rb has the signed-cookie store.
  # load_session returns the session Hash (String keys and values) for the request in
  # flight and save_session writes it back into the response.
  #
  # This base class is the store of an app without sessions: session raises. The store
  # is never nil, because Spinel binds a call on a nil-only receiver to any method of
  # that name in the program (store.load once became OpenSSL::X509::Certificate.load).
  # The hooks were load and save until 0.5.3: a program with sessions and spin-off's
  # SQLite still bound store.load(ctx) to X509's load and refused to compile, so their
  # names are now Road's own.
  class SessionStore
    def load_session(_ctx) = raise(ArgumentError, "sessions are off: call sessions(secret: ...) in the app")
    def save_session(_ctx) = nil
  end

  NO_SESSIONS = SessionStore.new

  # Strategy for HTML form method_override. Apps without method_override keep
  # NO_METHOD_OVERRIDE, so Spinel never compiles req.form or multipart parsing
  # into apps that do not enable it.
  class MethodOverrideStrategy
    def override_enabled? = false
    def rewrite_method(_req) = nil
  end

  class FormMethodOverride < MethodOverrideStrategy
    def override_enabled? = true

    def rewrite_method(req)
      return unless req.form?

      raw = req.form["_method"].to_s
      # casecmp, as upcase raises on invalid UTF-8.
      method = OVERRIDABLE_METHODS.find { |name| raw.casecmp(name) == 0 }
      req.override_method(method) if method
    end
  end

  NO_METHOD_OVERRIDE = MethodOverrideStrategy.new

  def self.commit_flash(_ctx) = nil
  def self.current_csrf_token = nil
  def self.expand_route_patterns(_pattern) = nil

  # The request in flight and its response; the helpers below reach it through
  # CURRENT without a receiver. A native worker is a single-threaded event loop that
  # serves one request at a time, so there CURRENT is one context per process.
  class Context
    # session_id and session_account belong to server-side stores (road/server_sessions):
    # the cookie's identifier and the account the session was logged in to, "" for none.
    # session_issued_at belongs to signed cookies. A negative value means no timestamp.
    attr_accessor :req, :res, :store, :session, :session_json, :session_issued_at, :session_id, :session_account,
      :observer, :observer_router, :request_outcome, :outer, :flash, :locale, :request_id, :memo

    def initialize
      @req = Request.new
      @res = Response.new
      @cached_req = Request.new
      @cached_res = Response.new
      @store = NO_SESSIONS
      @session = nil
      @session_json = ""
      @session_issued_at = -1
      @session_id = ""
      @session_account = ""
      @observer = nil
      @observer_router = nil
      @request_outcome = "ok"
      @outer = nil
      @flash = nil
      @locale = nil
      @request_id = nil
      @memo = nil
    end
  end

  # CURRENT delegates to the active request's Context. In single-threaded native builds
  # current returns @shared with no Thread reference; on CRuby (and natively when
  # road/threads is required) current reads Thread.current[:road_context].
  class ThreadContext
    def initialize = @shared = Context.new

    if RUBY_ENGINE == "spinel"
      #: () -> Context
      def current = @shared
    else
      def current = Thread.current[:road_context] || @shared
    end

    def req = current.req

    def req=(value)
      current.req = value
    end

    def res = current.res

    def res=(value)
      current.res = value
    end

    def store = current.store

    def store=(value)
      current.store = value
    end

    def session = current.session

    def session=(value)
      current.session = value
    end

    def session_json = current.session_json

    def session_json=(value)
      current.session_json = value
    end

    def session_issued_at = current.session_issued_at

    def session_issued_at=(value)
      current.session_issued_at = value
    end

    def session_id = current.session_id

    def session_id=(value)
      current.session_id = value
    end

    def session_account = current.session_account

    def session_account=(value)
      current.session_account = value
    end

    def observer = current.observer

    def observer=(value)
      current.observer = value
    end

    def observer_router = current.observer_router

    def observer_router=(value)
      current.observer_router = value
    end

    def request_outcome = current.request_outcome

    def request_outcome=(value)
      current.request_outcome = value
    end

    def outer = current.outer

    def outer=(value)
      current.outer = value
    end

    def flash = current.flash

    def flash=(value)
      current.flash = value
    end

    def locale = current.locale

    def locale=(value)
      current.locale = value
    end

    def request_id = current.request_id

    def request_id=(value)
      current.request_id = value
    end

    def memo = current.memo

    def memo=(value)
      current.memo = value
    end
  end

  CURRENT = ThreadContext.new

  # Route blocks are written in the app's class body, so self in them is the app
  # class: these class methods are what a block calls as params, json, halt...
  class << self
    def router = @router ||= Router.new

    # Routes: get "/posts/:id" do |id| ... end. Inside on, patterns are relative to
    # its prefix, and an empty pattern is the prefix itself. max_body: bytes this route
    # accepts in a request body, instead of the server's default (MAX_BODY natively,
    # none under Rack): post "/upload", max_body: 3 * 1024 * 1024 do ... end. A larger
    # body is answered 413 before any filter or the route runs, on both runtimes.
    # With road/controllers, to: "books#index" takes the place of the block.
    def get(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("GET", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def post(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("POST", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def put(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("PUT", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def patch(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("PATCH", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    # Registers both PATCH and PUT for the same handler.
    def update(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      patch(pattern, to:, max_body:, as:, on:, &action)
      put(pattern, to:, max_body:, on:, &action)
    end

    def delete(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("DELETE", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def head(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("HEAD", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    def options(pattern = "", to: nil, max_body: nil, as: nil, on: nil, &action)
      router.add("OPTIONS", scoped(pattern), routed(pattern, to, action), Road.body_limit(max_body), as, nil, nil, nil, Road.on_loop(on))
    end

    # Nesting, resolved at boot into plain patterns:
    #   on "/posts" do
    #     get do ... end            # GET /posts
    #     get ":id" do |id| ... end # GET /posts/:id
    #   end
    def on(prefix)
      outer = @prefix || ""
      @prefix = scoped(prefix).delete_suffix("/")
      yield
      @prefix = outer
      nil
    end

    # Adds another Road app's routes and filters under prefix. Its not_found and
    # error handlers are not used: the mounting app's handle every request.
    def mount(prefix, app)
      base = scoped(prefix).delete_suffix("/")
      outer = base.split("/").select { |segment| segment.start_with?(":") }
      outer_ints = outer.each_index.select { |i| outer[i].end_with?("(int)") }
      app.router.table.each do |route|
        src = if route.source_pattern
                Road.join(base, route.source_pattern == "/" ? "" : route.source_pattern)
              end
        # A route with optional parts knows its values by position: the prefix's come first.
        slots = route.slots && (outer.each_index.to_a + route.slots.map { |i| i < 0 ? i : i + outer.size })
        ints = route.slots && (outer_ints + route.ints.map { |i| i + outer.size })
        router.add(route.method, Road.join(base, route.pattern == "/" ? "" : route.pattern), route.action,
          route.max_body, route.name, slots, ints, src)
      end
      app.router.around.each { |filter| router.around << filter.under(base) }
      app.router.before.each { |filter| router.before << filter.under(base) }
      app.router.after.each { |filter| router.after << filter.under(base) }
      nil
    end

    # Filters and handlers. before/after run in declaration order for every request
    # under prefix (inside on, under its prefix), 404s included; after runs even when
    # the route halted or failed. not_found and error: the last one registered is used.
    # around wraps them: around "/api" do |req, rest| res = rest.call; res["x"] = "1"; res end
    # (see Router#wrapped). The first registered is the outermost.
    def around(prefix = "", &action) = router.around << AroundFilter.new(scoped(prefix), action)
    def before(prefix = "", &action) = router.before << Filter.new(scoped(prefix), action)
    def after(prefix = "", &action) = router.after << Filter.new(scoped(prefix), action)
    def not_found(&action) = router.not_found << action

    # Headers every response starts with, 404, 405 and 500 included. Road sets two itself:
    # x-frame-options: SAMEORIGIN and x-content-type-options: nosniff.
    #   default_headers "x-frame-options" => "DENY", "referrer-policy" => "same-origin"
    # A route, filter or handler may overwrite or delete them. Calling it again adds to
    # (or replaces) earlier ones, and nil removes one: "x-frame-options" => nil.
    # A mounted app's default_headers are not used.
    def default_headers(headers)
      defaults = router.default_headers
      headers.each do |name, value|
        key = Response.header_safe(name).downcase
        if value.nil?
          defaults.delete(key)
        else
          defaults[key] = Response.header_safe(value.to_s)
        end
      end
      nil
    end

    # The content-security-policy header, one of the default_headers:
    #   content_security_policy default_src: :self, img_src: [:self, "data:", "https:"]
    # A Symbol is a keyword (:unsafe_inline is 'unsafe-inline', :none is 'none') and a String
    # stays as written: a scheme, a host, a nonce or several sources with spaces between. An
    # empty Array gives a directive without sources. Calling it again replaces the policy.
    def content_security_policy(**directives)
      policy = directives.map do |name, sources|
        parts = [name.to_s.tr("_", "-")]
        (sources.is_a?(Array) ? sources : [sources]).each do |source|
          parts << (source.is_a?(Symbol) ? "'#{source.to_s.tr("_", "-")}'" : source.to_s)
        end
        directive = parts.join(" ")
        raise ArgumentError, "\";\" or a line break in a CSP directive: #{directive.inspect}" if directive.match?(/[;\r\n]/)

        directive
      end
      default_headers "content-security-policy" => policy.join("; ")
    end

    # Serves the files under root at prefix: static "/assets", "public" answers
    # GET /assets/app.css from public/app.css (HEAD too). Use "/" or "" for the
    # root URL. Only regular files; a path
    # with a "..", "." or empty segment, a backslash or a NUL is a 404, and so are
    # dotfiles. Content-Type comes from the extension (MIME_TYPES, else
    # application/octet-stream). Behind a proxy or CDN, let that serve them instead.
    def static(prefix, root, cache_control: "public, max-age=3600")
      dir = root.delete_suffix("/")
      get(Road.join(prefix == "/" ? "" : prefix, "*file")) { |file| send_file(dir, file, cache_control) }
    end

    # The response for one file under dir, or not_found!.
    def send_file(dir, file, cache_control)
      not_found! unless Road.safe_path?(file)
      full = "#{dir}/#{file}"
      not_found! unless File.file?(full)
      res = CURRENT.res
      res["cache-control"] = cache_control if cache_control
      res.send_path(Road.content_type_for(file), full) # streamed from disk
    end

    def error(&action) = router.error << action

    # Turns on per-request IDs: generates once per request (or accepts an inbound header
    # when allowed by trust_proxy: and valid), exposes it on X-Request-Id (ordinary and
    # error paths), makes it available via request_id / req.request_id, and appends
    # request_id=... to request and error logs. Off by default.
    #
    #   request_ids                                   # always generate fresh IDs
    #   request_ids trust_proxy: true                 # accept valid inbound X-Request-Id behind a trusted proxy
    #   request_ids trust_proxy: :private             # accept only when REMOTE_ADDR is private/loopback
    #   request_ids trust_proxy: ["127.0.0.1", "::1"] # accept only from listed proxy peers
    #   request_ids header: "X-Correlation-Id"        # custom header name
    #   request_ids { next_id }                       # injectable deterministic generator
    def request_ids(header: "X-Request-Id", trust_proxy: false, &generator) = router.configure_request_ids(header:, trust_proxy:, generator:)

    # Turns on HTML form method override: POST requests with a urlencoded or multipart
    # form body carrying _method=PUT, PATCH or DELETE are dispatched under that method
    # before filters, observers and request logs run. Off by default.
    def method_override(enabled = true)
      router.method_override = enabled ? FormMethodOverride.new : NO_METHOD_OVERRIDE
      nil
    end

    UNSAFE_METHODS = %w[POST PUT PATCH DELETE].freeze

    # Refuses cross-site POST/PUT/PATCH/DELETE requests using Sec-Fetch-Site (and Origin
    # for older browsers). Requests carrying neither pass so SameSite=Lax cookies and
    # non-browser API clients still work. Your other subdomains pass too, unless
    # subdomains: false, which accepts only this exact origin, as Rails does.
    def same_origin_writes(subdomains: true)
      sites = subdomains ? %w[same-origin same-site] : %w[same-origin]
      before do
        next unless UNSAFE_METHODS.include?(request_method)

        site = header("sec-fetch-site").to_s
        origin = header("origin").to_s
        allowed = site.empty? ? (origin.empty? || origin == base_url) : sites.include?(site)
        halt 422, { error: "cross_site" } unless allowed
      end
      nil
    end

    # Logs one line per request to stdout, after the response is complete:
    #   GET /posts/1 200 0.215ms
    # Off by default. The optional block replaces the monotonic clock (seconds as a
    # Float), which makes the durations reproducible in tests.
    def log_requests(&clock)
      router.log_requests = true
      router.clock = clock
      nil
    end

    # Optional per-app instrumentation observer (default nil). No dependency on
    # spin-profiler: any object implementing hello, request_start, request_finish,
    # phase_start and phase_finish works.
    def observer = router.observer

    def observer=(sink)
      router.observer = sink
    end

    def observer_errors = router.observer_errors
    def reset_after_fork = router.reset_after_fork

    # Explicit optional app phase span for work Road cannot see on its own
    # (for example precompiled view rendering or app-level auth). Zero cost when
    # no observer is attached.
    def phase(name)
      ctx = CURRENT
      sink = ctx.observer
      if sink.nil?
        return yield if Road.dispatching?

        r = router
        sink = r.active_observer
        return yield if sink.nil?

        r.observe_phase(sink, name) { yield }
      else
        ctx.observer_router.observe_phase(sink, name) { yield }
      end
    end

    # Entries: serve for tests and the native path, call for Rack, handler for Road::Server.
    def serve(method, path, query, head, body, out, body_path = nil, http_version = "HTTP/1.1", remote_addr = nil)
      router.serve(method, path, query, head, body, out, body_path, http_version, remote_addr)
    end

    def call(env) = router.call(env)
    def handler = router

    # The request in flight.
    def req = CURRENT.req
    def request_id = CURRENT.request_id
    def params = CURRENT.req.params

    # The block's value, worked out once per request: memo(:user) { Users.find(id) }
    # runs the block the first time and returns that value for the rest of the request,
    # nil and false included. Each worker thread has its own, emptied for every request.
    def memo(key)
      memos = CURRENT.memo
      if memos.nil?
        memos = {}
        CURRENT.memo = memos
      end
      return memos[key] if memos.key?(key)

      memos[key] = yield
    end

    # The body parsed as JSON. Malformed JSON halts with 400, or runs the block, which can
    # answer in the app's own format; without a halt, the block's value is returned:
    #   data = json_body { halt 400, {error: "invalid JSON"} }
    def json_body
      JSON.parse(CURRENT.req.body)
    rescue JSON::ParserError
      raise Halt.new(400, "Malformed JSON body") unless block_given?

      yield
    end

    def cookie(name) = CURRENT.req.cookie(name)
    def cookies = CURRENT.req.cookies
    def query = CURRENT.req.query
    def form = CURRENT.req.form
    # A file from a multipart form (Road::Upload: filename, content_type, path, data, save_as), or nil.
    def upload(name) = CURRENT.req.uploads[name]
    def uploads = CURRENT.req.uploads
    def body = CURRENT.req.body
    def header(name) = CURRENT.req.header(name)
    def path = CURRENT.req.path
    def host = CURRENT.req.host
    def ip = CURRENT.req.ip

    # Direct socket peer unless it is a trusted private/loopback proxy, in which case
    # X-Forwarded-For / X-Real-IP (ip) wins, falling back to the peer. Returns "" when
    # the peer is unknown, never trusting unverified forwarding headers.
    def client_ip
      peer = CURRENT.req.remote_addr.to_s
      return "" if peer.empty?
      return peer unless Road.proxy_address?(peer)

      forwarded = CURRENT.req.ip.to_s
      forwarded.empty? ? peer : forwarded
    end

    # Request origin ("https://host" or "http://host"), honoring X-Forwarded-Proto.
    def base_url
      scheme = header("x-forwarded-proto").to_s == "https" ? "https" : "http"
      "#{scheme}://#{header("host")}"
    end

    # True when value is a safe same-site relative path (no protocol-relative "//", backslash, or control chars).
    def local_path?(value, max_bytes: 1000)
      value.bytesize <= max_bytes && value.valid_encoding? && value.start_with?("/") &&
        !value.start_with?("//") && !value.include?("\\") && !value.match?(/[\x00-\x1f\x7f]/)
    end

    # All values for a repeated form/query parameter such as "user_ids[]".
    def param_values(name)
      values = []
      "#{CURRENT.req.body}&#{CURRENT.req.query_string}".split("&").each do |pair|
        key, value = pair.split("=", 2)
        values << Road.unescape(value.to_s) if Road.unescape(key.to_s) == name
      end
      values
    end

    # The session Hash (String keys and values), loaded on first use. Needs a store:
    # require lib/road/session.rb and call sessions(secret: ...) in the app.
    def session
      ctx = CURRENT
      current = ctx.session
      return current if current

      sink = ctx.observer
      ctx.session = if sink.nil?
                      ctx.store.load_session(ctx)
                    else
                      ctx.observer_router.observe_phase(sink, "session.load") { ctx.store.load_session(ctx) }
                    end
    end

    def request_method = CURRENT.req.method

    # Its response.
    def res = CURRENT.res
    def text(body) = CURRENT.res.text(body)
    def html(body) = CURRENT.res.html(body)
    # A String is sent as already-encoded JSON; anything else goes through JSON.generate.
    def json(value) = CURRENT.res.json(value.is_a?(String) ? value : JSON.generate(value))
    def status(code) = CURRENT.res.status = code
    def content_type(type) = CURRENT.res["content-type"] = type
    def set_header(name, value) = CURRENT.res[name] = value
    def stream(content_type = nil, &block) = CURRENT.res.stream(content_type, &Road.in_request(block))

    def set_cookie(name, value, path: "/", domain: nil, max_age: nil, http_only: true, same_site: "Lax", secure: false)
      CURRENT.res.set_cookie(name, value, path:, domain:, max_age:,
        http_only:, same_site:, secure:)
    end

    def delete_cookie(name, path: "/", domain: nil, http_only: true, same_site: "Lax", secure: false)
      CURRENT.res.delete_cookie(name, path:, domain:,
        http_only:, same_site:, secure:)
    end

    # Stopping early: the response is sent as it stands, after filters still run.
    def halt(status = nil, body = nil) = raise(Halt.new(status, body))
    def not_found! = raise(Halt.new(404, nil, true))

    def redirect(location, status = 302)
      CURRENT.res.redirect(location, status)
      raise Halt.new(nil, nil)
    end

    private

    def scoped(pattern) = Road.join(@prefix || "", pattern)

    # What a route runs. road/controllers has one that finds the action of to:.
    def routed(_pattern, target, block)
      raise ArgumentError, "to: #{target.inspect} needs require \"road/controllers\" at the top of app.rb" unless target.nil?

      block
    end
  end
end

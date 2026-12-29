# frozen_string_literal: true

# Road page cache: rendered HTML pages kept in each worker's memory, gzipped once for
# the clients that take gzip, and dropped all at once when the app's data changes.
#
#   require "road/page_cache"
#   require "road/sqlite"                         # only for Road::SQLiteVersion
#
#   class App < Road
#     DATA = Road::SQLiteVersion.new("app.sqlite3")
#     page_cache(megabytes: 64) { DATA.version }  # an Integer that changes with the data
#
#     get "/rooms/:id(int)" do |id|
#       halt 404 unless member?(id)               # access checks stay outside
#       cached_page(etag: true, vary: ["turbo-frame"]) do
#         html render_room(id)                    # queries and rendering go inside
#       end
#     end
#   end
#
# A page is kept per request: GET or HEAD, path and query, Cookie, Accept, Host,
# X-Forwarded-Proto, whether the client takes gzip, and the request headers named in
# vary:. A hit replays the body and its content-type, cache-control, vary,
# content-language and content-encoding, skipping the block. A page is kept only when
# the block answers 200 text/html, sets no cookie and leaves the session as it was.
# The version block runs before each lookup and again before a page is kept, so a
# change committed while the page rendered is never kept. etag: true adds a weak ETag
# of the HTML and answers 304 to a matching If-None-Match, cached or not. Each worker
# keeps at most megabytes of pages (oldest dropped first) and pages of at most 1 MB;
# megabytes: 0, or no page_cache call, renders every time.
#
# #serve_cached answers a kept page from the event loop, through
# Road::Server#cached_get, skipping routing, filters and session loading. Its lookup
# must repeat the route's access check and pass the same vary: names.
require_relative "../road"
require_relative "conditional_get"
require_relative "gzip"
require_relative "page_parts"
require "openssl"

class Road
  class Response
    def cookie_count = @cookies.length
  end

  class PageCache
    MAX_ENTRY_BYTES = 1_048_576
    MAX_KEY_BYTES = 4096
    MAX_ENTRIES = 4096
    ENTRY_OVERHEAD = 1024
    MAX_HEADER_SETS = 64
    KEPT_HEADERS = %w[content-type cache-control vary content-language].freeze

    class Entry
      attr_reader :body, :headers, :etag, :size

      def initialize(body, headers, etag, size)
        @body = body
        @headers = headers
        @etag = etag
        @size = size
      end
    end

    attr_reader :budget, :parts

    def initialize(megabytes, version, entries = MAX_ENTRIES)
      raise ArgumentError, "page_cache megabytes must be a non-negative Integer" unless megabytes.is_a?(Integer) && megabytes >= 0
      raise ArgumentError, "page_cache entries must be a positive Integer" unless entries.is_a?(Integer) && entries > 0

      @budget = megabytes * 1_048_576
      @max_entries = entries
      @version = version
      @lock = Road::Lock.new
      @entries = {}
      @header_sets = {}
      @bytes = 0
      @pid = 0
      @seen = -1
      parts_budget = @budget / 8
      parts_budget = PageParts::Store::DEFAULT_BUDGET if parts_budget > PageParts::Store::DEFAULT_BUDGET
      @parts = PageParts::Store.new(parts_budget)
    end

    def enabled? = @budget > 0

    # Interns small repeated header arrays so cached entries share them instead of allocating per entry.
    def intern_headers(pairs)
      key = +""
      pairs.each { |pair| key << pair[0] << "\x00" << pair[1] << "\x01" }
      @lock.synchronize do
        existing = @header_sets[key]
        return existing unless existing.nil?

        @header_sets.clear if @header_sets.length >= MAX_HEADER_SETS
        @header_sets[key] = pairs.freeze
      end
    end

    # The app's data version now.
    def version
      now = @version.call
      raise TypeError, "page_cache version must be an Integer" unless now.is_a?(Integer)

      now
    end

    def read(key, version)
      @lock.lock
      begin
        settle(version)
        @entries[key]
      ensure
        @lock.unlock
      end
    end

    # Keeps entry when the data did not change between before (read before rendering)
    # and after (read once the page was rendered).
    def write(key, before, after, entry)
      size = key.bytesize + entry.size + ENTRY_OVERHEAD
      @lock.synchronize do
        settle(after)
        return false if before != after || @entries.key?(key)
        return false if key.bytesize > MAX_KEY_BYTES || size > MAX_ENTRY_BYTES || size > @budget

        while !@entries.empty? && (@entries.length >= @max_entries || @bytes + size > @budget)
          oldest, dropped = @entries.shift
          @bytes -= dropped.size + oldest.bytesize + ENTRY_OVERHEAD
        end
        @entries[key] = entry
        @bytes += size
        true
      end
    end

    def count = @lock.synchronize { @entries.length }
    def bytes = @lock.synchronize { @bytes }

    # The event loop's lookup, for Road::Server#cached_get: writes a kept page straight
    # into response and answers true, or answers false for a miss. It runs before every
    # filter, so the caller must have verified access itself, and must pass the same
    # vary: names the route's cached_page uses or the key will not match.
    #
    #   server.cached_get("/rooms/") do |request, response|
    #     App.member?(request) && App::CACHE.serve_cached(request, response, vary: App::PAGE_VARY)
    #   end
    # version: the data version the caller has already read. Reading it means a locked
    # SQLite pragma, and a lookup that checks access first has read it anyway, so pass
    # it in: on the event loop, with a thread pool also reading it, repeating the call
    # costs far more than the lookup saves.
    def serve_cached(request, response, vary: [], version: nil)
      return false unless enabled?

      version = self.version if version.nil?
      gzip = Gzip.accepted?(request.header("accept-encoding"))
      entry = read(PageCache.key_for(request, gzip, vary), version)
      return false if entry.nil?

      response.html(entry.body)
      entry.headers.each { |pair| response[pair[0]] = pair[1] }
      response["content-encoding"] = "gzip" if gzip
      response["etag"] = "W/\"#{entry.etag}\"" unless entry.etag.empty?
      true
    end

    # The cache key for a request. One parsed header hash, not a lookup per name: each
    # Request#header scans the whole header block, and a key needs six names plus vary:,
    # which on a loop miss is thrown away. cached_page_key builds the same bytes.
    def self.key_for(request, gzip, vary)
      head = request.headers
      key = "#{request.path}\n#{request.query_string}\n#{head["cookie"]}\n" \
             "#{head["accept"]}\n#{head["host"]}\n" \
             "#{head["x-forwarded-proto"]}\n#{gzip ? "gzip" : "identity"}"
      vary.each { |name| key << "\n" << head[name].to_s }
      key
    end

    private

    # Under the lock: a forked worker starts empty, and a new version empties the cache.
    def settle(version)
      if @pid != Process.pid
        @entries = {}
        @bytes = 0
        @pid = Process.pid
        @seen = -1
      end
      return if version == @seen

      @entries = {}
      @bytes = 0
      @seen = version
    end
  end

  class Router
    attr_accessor :page_cache
  end

  class << self
    # Turns on the page cache for this app's cached_page calls. The block returns an
    # Integer that changes whenever any cached page may change; see the top of this file.
    def page_cache(megabytes: 64, entries: PageCache::MAX_ENTRIES, &version)
      raise ArgumentError, "page_cache needs a block that returns the data version" if version.nil?

      router.page_cache = PageCache.new(megabytes, version, entries)
      nil
    end

    # Serves the page the block renders from the page cache, or renders and keeps it.
    # version: the data version, when this request has read it already for its access check,
    # so that a kept page costs one read and not two. Read it in this request, before the
    # check: an older one only misses, and the page is then not kept.
    def cached_page(etag: false, vary: [], version: nil)
      cache = router.page_cache
      method = request_method
      if cache.nil? || !cache.enabled? || (method != "GET" && method != "HEAD")
        yield
        return cached_page_finish(etag, vary, etag ? cached_page_tag(res.body) : "")
      end

      gzip = Gzip.accepted?(header("accept-encoding"))
      key = cached_page_key(gzip, vary)
      before = version.nil? ? cache.version : version
      entry = cache.read(key, before)
      unless entry.nil?
        cached_page_replay(entry, gzip)
        return cached_page_finish(etag, vary, entry.etag)
      end

      cookies_before = res.cookie_count
      ctx = CURRENT.current
      has_sessions = ctx.store != NO_SESSIONS
      session_before = has_sessions ? session.dup : nil
      previous_parts = ctx.page_parts
      collector = PageParts::Collector.new
      ctx.page_parts = collector
      expanded = false
      begin
        yield
        response = res
        html = response.body
        session_unchanged = !has_sessions || session == session_before
        keep = response.status == 200 && response.headers["content-type"].to_s.start_with?("text/html") && !html.empty? &&
               response.cookie_count == cookies_before && session_unchanged && response.file_path.nil? &&
               response.stream_block.nil? && response.events_block.nil? && !response.headers.key?("content-encoding")
        unless keep
          unless collector.empty?
            response.body = PageParts.expand(html, collector)
            html = response.body
          end
          expanded = true
          return cached_page_finish(etag, vary, etag ? cached_page_tag(html) : "")
        end

        assembled = if collector.empty?
                      cache.parts.whole(html, gzip)
                    else
                      cache.parts.assemble(html, collector, gzip)
                    end
        body = gzip ? assembled.gzip : PageParts.expand(html, collector)
        tag = assembled.etag
        if body.nil? || body.empty?
          unless collector.empty?
            response.body = PageParts.expand(html, collector)
            html = response.body
          end
          expanded = true
          return cached_page_finish(etag, vary, etag ? cached_page_tag(html) : "")
        end
        expanded = true
        cached_page_vary(vary)
        kept = []
        size = body.bytesize
        PageCache::KEPT_HEADERS.each do |name|
          value = response.headers[name]
          next if value.nil?

          kept << [name, value]
          size += name.bytesize + value.bytesize
        end
        entry = PageCache::Entry.new(body, cache.intern_headers(kept), tag, size)
        cache.write(key, before, cache.version, entry)
        cached_page_replay(entry, gzip)
        cached_page_finish(etag, [], entry.etag)
      ensure
        ctx.page_parts = previous_parts
        if !expanded && !collector.empty?
          response = res
          response.body = PageParts.expand(response.body, collector) unless response.body.empty?
        end
      end
    end

    # The response for a kept page: its body, headers and encoding.
    def cached_page_replay(entry, gzip)
      response = res
      response.html(entry.body)
      entry.headers.each { |pair| response[pair[0]] = pair[1] }
      response["content-encoding"] = "gzip" if gzip
      nil
    end

    def cached_page_key(gzip, vary) = PageCache.key_for(req, gzip, vary)

    # Adds the vary: headers and Accept-Encoding to the response's Vary.
    def cached_page_vary(vary)
      names = []
      res.headers["vary"].to_s.split(",").each do |name|
        name = name.strip.downcase
        names << name unless name.empty? || names.include?(name)
      end
      (vary + ["accept-encoding"]).each do |name|
        name = name.downcase
        names << name unless names.include?(name)
      end
      res["vary"] = names.join(", ")
      nil
    end

    def cached_page_tag(html) = html.empty? ? "" : OpenSSL::Digest::SHA256.hexdigest(html)[0, 32]

    def cached_page_finish(etag, vary, tag)
      cached_page_vary(vary) unless vary.empty?
      etag(tag, weak: true) if etag && !tag.empty?
      nil
    end
  end
end

# Road::PageParts: spliced gzip and ETag computation for pages built from reusable
# fragments, so cached_page misses do not recompress or rehash unchanged pieces.
#
# While cached_page renders a miss, Road.page_part(key, html) records the fragment and
# returns a short marker carrying a per-boot random token. When the block finishes:
#
# - Gzip clients get a single RFC 1952 gzip member spliced from cached raw-deflate blocks:
#   consecutive fragments form a run (cached whole, and built from 32 KiB dictionary-chained
#   per-fragment pieces on a run miss so shifting a room only recompresses affected items),
#   and the literal HTML around them is cached per distinct segment.
# - Identity clients get the expanded HTML with the same part-based ETag.
# - Unfragmented pages up to MAX_WHOLE_BYTES reuse their whole-page gzip and ETag by body.
# - Every response path expands markers before leaving cached_page, so markers never leak.
require "openssl"
require "securerandom"
require_relative "../road"
require_relative "gzip"

class Road
  class Context
    attr_accessor :page_parts
  end

  module PageParts
    TOKEN = SecureRandom.hex(16).freeze
    PREFIX = "\x01#{TOKEN}:".b.freeze
    SUFFIX = "\x02".b.freeze
    MAX_GLUE = 256
    WINDOW = Gzip::WINDOW
    MAX_SEGMENT_BYTES = 131_072
    MAX_WHOLE_BYTES = 131_072
    ENTRY_OVERHEAD = 128

    Part = Struct.new(:key, :html)
    Block = Struct.new(:deflated, :crc, :bytesize, :digest)
    Whole = Struct.new(:gzip, :etag)
    Run = Struct.new(:parts, :glues)

    # Two-generation byte-bounded map: O(1) lookup and rotation, no whole-table scans.
    class Generations
      def initialize(budget)
        @half = budget / 2
        @max_entry = budget / 16
        @young = {}
        @old = {}
        @cost = 0
      end

      def get(key)
        entry = @young[key]
        return entry[0] unless entry.nil?

        entry = @old.delete(key)
        return nil if entry.nil?

        put_entry(key, entry)
        entry[0]
      end

      def put(key, value, cost)
        return value if cost > @max_entry || @young.key?(key)

        put_entry(key, [value, cost])
        value
      end

      def clear
        @young = {}
        @old = {}
        @cost = 0
      end

      private

      def put_entry(key, entry)
        if @cost + entry[1] > @half
          @old = @young
          @young = {}
          @cost = 0
        end
        @young[key] = entry
        @cost += entry[1]
      end
    end

    # Collects fragments emitted by Road.page_part during one cached_page render.
    class Collector
      def initialize
        @parts = []
      end

      def empty? = @parts.empty?

      def add(key, html)
        index = @parts.length
        @parts << Part.new(key, html)
        "\x01#{TOKEN}:#{index}\x02"
      end

      def at(index) = @parts[index]
    end

    # Per-worker bounded caches for compressed runs, pieces, literal segments and whole pages.
    class Store
      DEFAULT_BUDGET = 4 * 1_048_576
      MIN_BUDGET = 262_144

      def initialize(budget = DEFAULT_BUDGET)
        scaled = budget < MIN_BUDGET ? MIN_BUDGET : budget
        @lock = Road::Lock.new
        @pid = Process.pid
        @runs = Generations.new(scaled)
        @pieces = Generations.new(scaled)
        @segments = Generations.new(scaled)
        @whole = Generations.new(scaled)
        @assembled = Generations.new(scaled)
        @digests = Generations.new(scaled / 4)
      end

      # Cached whole-page gzip and weak-ETag hash for an unfragmented HTML page.
      def whole(html, need_gzip)
        bytes = html.b
        if bytes.bytesize > MAX_WHOLE_BYTES
          gz = need_gzip ? Gzip.compress(html) : nil
          tag = html.empty? ? "" : OpenSSL::Digest::SHA256.hexdigest(html)[0, 32]
          return Whole.new(gz, tag)
        end

        found = read_cache(@whole, bytes)
        return found unless found.nil?

        tag = html.empty? ? "" : OpenSSL::Digest::SHA256.hexdigest(html)[0, 32].freeze
        return Whole.new(nil, tag) unless need_gzip

        gz = Gzip.compress(html)
        return Whole.new("", tag) if gz.empty?

        entry = Whole.new(gz.freeze, tag)
        write_cache(@whole, bytes, entry, bytes.bytesize + gz.bytesize + ENTRY_OVERHEAD)
        entry
      end

      # Spliced gzip (when need_gzip is true) and part-based ETag for a marked page.
      def assemble(marked, collector, need_gzip)
        items = PageParts.parse(marked, collector)
        return whole(marked, need_gzip) if items.nil?

        digests = +"".b
        blocks = need_gzip ? [] : nil

        items.each do |item|
          if item.is_a?(Run)
            if need_gzip
              block = run_block(item)
              return Whole.new("", "") if block.nil?
              blocks << block
              digests << block.digest
            else
              digests << run_digest(item)
            end
          else
            if need_gzip
              block = segment_block(item)
              return Whole.new("", "") if block.nil?
              blocks << block
              digests << block.digest
            else
              digests << segment_digest(item)
            end
          end
        end

        unless need_gzip
          found = read_cache(@assembled, digests)
          return Whole.new(nil, found.etag) unless found.nil?
          return Whole.new(nil, OpenSSL::Digest::SHA256.hexdigest(digests)[0, 32])
        end

        found = read_cache(@assembled, digests)
        return found unless found.nil?

        chunks = [Gzip::HEADER]
        crc = 0
        total = 0
        blocks.each do |block|
          chunks << block.deflated
          crc = Gzip.crc32_combine(crc, block.crc, block.bytesize)
          total += block.bytesize
        end
        chunks << Gzip::FINAL_BLOCK << Gzip.trailer(crc, total)
        out = chunks.join.freeze
        tag = OpenSSL::Digest::SHA256.hexdigest(digests)[0, 32].freeze
        entry = Whole.new(out, tag)
        write_cache(@assembled, digests, entry, digests.bytesize + out.bytesize + ENTRY_OVERHEAD)
        entry
      end

      private

      def settle_pid
        return if @pid == Process.pid

        @pid = Process.pid
        @runs.clear
        @pieces.clear
        @segments.clear
        @whole.clear
        @assembled.clear
        @digests.clear
      end

      def read_cache(cache, key)
        @lock.lock
        begin
          settle_pid
          cache.get(key)
        ensure
          @lock.unlock
        end
      end

      def write_cache(cache, key, value, cost)
        @lock.lock
        begin
          settle_pid
          cache.put(key, value, cost)
        ensure
          @lock.unlock
        end
      end

      def part_digest(part)
        found = read_cache(@digests, part.key)
        return found unless found.nil?

        digest = OpenSSL::Digest::SHA256.digest(part.html.b)
        write_cache(@digests, part.key, digest, part.key.bytesize + 32 + ENTRY_OVERHEAD)
        digest
      end

      def segment_digest(seg)
        if seg.bytesize <= MAX_SEGMENT_BYTES
          found = read_cache(@segments, seg)
          return found.digest unless found.nil?
        end
        OpenSSL::Digest::SHA256.digest(seg)
      end

      def segment_block(seg)
        if seg.bytesize <= MAX_SEGMENT_BYTES
          found = read_cache(@segments, seg)
          return found unless found.nil?
        end

        deflated = Gzip.deflate_block(seg)
        return nil if deflated.empty? && !seg.empty?

        block = Block.new(deflated, Gzip.crc32(seg), seg.bytesize, OpenSSL::Digest::SHA256.digest(seg))
        if seg.bytesize <= MAX_SEGMENT_BYTES
          write_cache(@segments, seg, block, seg.bytesize + deflated.bytesize + ENTRY_OVERHEAD)
        end
        block
      end

      def run_key(run)
        buf = +"".b
        parts = run.parts
        glues = run.glues
        i = 0
        while i < parts.length
          buf << "\x00" if i > 0
          buf << glues[i] << "\x01" << parts[i].key.b
          i += 1
        end
        buf
      end

      def run_digest(run)
        key = run_key(run)
        found = read_cache(@runs, key)
        return found.digest unless found.nil?

        buf = +"".b
        parts = run.parts
        glues = run.glues
        i = 0
        while i < parts.length
          buf << glues[i] << part_digest(parts[i])
          i += 1
        end
        OpenSSL::Digest::SHA256.digest(buf)
      end

      def run_block(run)
        key = run_key(run)
        found = read_cache(@runs, key)
        return found unless found.nil?

        parts = run.parts
        glues = run.glues
        out = +"".b
        digests = +"".b
        crc = 0
        total = 0
        win_keys = []
        win_data = []
        win_bytes = 0

        i = 0
        while i < parts.length
          part = parts[i]
          glue = glues[i]
          piece = piece_block(part, glue, win_keys, win_data)
          return nil if piece.nil?

          out << piece.deflated
          crc = Gzip.crc32_combine(crc, piece.crc, piece.bytesize)
          total += piece.bytesize
          digests << glue << piece.digest

          data = glue.empty? ? part.html.b : (glue + part.html.b)
          win_keys << (glue.empty? ? part.key.b : (glue + "\x01".b + part.key.b))
          win_data << data
          win_bytes += data.bytesize
          while win_data.length > 1 && win_bytes - win_data[0].bytesize >= WINDOW
            win_bytes -= win_data.shift.bytesize
            win_keys.shift
          end
          i += 1
        end

        block = Block.new(out, crc, total, OpenSSL::Digest::SHA256.digest(digests))
        write_cache(@runs, key, block, key.bytesize + out.bytesize + ENTRY_OVERHEAD)
        block
      end

      def piece_block(part, glue, win_keys, win_data)
        pkey = +"".b
        pkey << part.key.b << "\x00" << glue
        j = 0
        while j < win_keys.length
          pkey << "\x02" << win_keys[j]
          j += 1
        end

        found = read_cache(@pieces, pkey)
        return found unless found.nil?

        data = glue.empty? ? part.html.b : (glue + part.html.b)
        dict = build_dict(win_data)
        deflated = Gzip.deflate_block(data, dict)
        return nil if deflated.empty? && !data.empty?

        block = Block.new(deflated, Gzip.crc32(data), data.bytesize, part_digest(part))
        write_cache(@pieces, pkey, block, pkey.bytesize + deflated.bytesize + ENTRY_OVERHEAD)
        block
      end

      def build_dict(win_data)
        return nil if win_data.empty?

        joined = win_data.length == 1 ? win_data[0] : win_data.join
        joined.bytesize > WINDOW ? joined.byteslice(joined.bytesize - WINDOW, WINDOW) : joined
      end
    end

    # Expands markers in marked into full HTML using collector.
    def self.expand(marked, collector)
      return marked if collector.nil? || collector.empty? || marked.empty?

      raw = marked.b
      first = raw.index(PREFIX)
      return marked if first.nil?

      out = +"".b
      pos = 0
      at = first
      prefix_len = PREFIX.bytesize
      while !at.nil?
        out << raw.byteslice(pos, at - pos) if at > pos
        num_start = at + prefix_len
        end_at = raw.index(SUFFIX, num_start)
        if end_at.nil?
          out << raw.byteslice(at, raw.bytesize - at)
          pos = raw.bytesize
          break
        end
        idx = raw.byteslice(num_start, end_at - num_start).to_i
        part = collector.at(idx)
        out << (part.nil? ? raw.byteslice(at, end_at + 1 - at) : part.html.b)
        pos = end_at + 1
        at = raw.index(PREFIX, pos)
      end
      out << raw.byteslice(pos, raw.bytesize - pos) if pos < raw.bytesize
      out.force_encoding(marked.encoding)
    end

    # Splits marked on collector's markers into literal binary Strings and Run objects.
    # Returns nil when no markers appear in marked.
    def self.parse(marked, collector)
      return nil if collector.nil? || collector.empty? || marked.empty?

      raw = marked.b
      first = raw.index(PREFIX)
      return nil if first.nil?

      items = []
      run_parts = []
      run_glues = []
      pos = 0
      at = first
      prefix_len = PREFIX.bytesize

      while !at.nil?
        seg = at > pos ? raw.byteslice(pos, at - pos) : "".b
        num_start = at + prefix_len
        end_at = raw.index(SUFFIX, num_start)
        break if end_at.nil?

        idx = raw.byteslice(num_start, end_at - num_start).to_i
        part = collector.at(idx)
        if part.nil?
          pos = end_at + 1
          at = raw.index(PREFIX, pos)
          next
        end

        if !run_parts.empty? && glue?(seg)
          run_parts << part
          run_glues << seg
        else
          unless run_parts.empty?
            items << Run.new(run_parts, run_glues)
            run_parts = []
            run_glues = []
          end
          items << seg unless seg.empty?
          run_parts << part
          run_glues << "".b
        end
        pos = end_at + 1
        at = raw.index(PREFIX, pos)
      end

      items << Run.new(run_parts, run_glues) unless run_parts.empty?
      items << raw.byteslice(pos, raw.bytesize - pos) if pos < raw.bytesize
      items.empty? ? nil : items
    end

    def self.glue?(seg)
      len = seg.bytesize
      return true if len == 0
      return false if len > MAX_GLUE

      i = 0
      while i < len
        b = seg.getbyte(i)
        return false unless b == 32 || b == 10 || b == 13 || b == 9
        i += 1
      end
      true
    end
  end

  class << self
    # Marks html as a reusable page part under key when rendering inside cached_page.
    # Outside cached_page (or when the page cache is off), returns html unchanged.
    def page_part(key, html)
      collector = CURRENT.current.page_parts
      return html if collector.nil?

      collector.add(key.to_s, html.to_s)
    end
  end
end

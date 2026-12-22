# Road::Gzip: gzip bytes for response bodies, the same bytes on both runtimes.
#
#   require "road/gzip"
#   Road::Gzip.compress(html)                        # => gzip bytes ("" if zlib fails)
#   Road::Gzip.accepted?(header("accept-encoding"))  # => true when the client takes gzip
#
# Natively it calls zlib through Spinel's FFI (link libz); CRuby uses Zlib. Both write
# the same fixed header (no name, mtime 0, Unix) around a raw deflate stream at zlib's
# default level, so the output does not depend on the runtime or the operating system.
require_relative "../road"

if RUBY_ENGINE == "spinel"
  module RoadZlib
    ffi_lib "z"
    # Fields of zlib's own z_stream. Its layout and their types come from zlib.h.
    ffi_struct :z_stream, [[:avail_in, :uint32], [:avail_out, :uint32]], "zlib.h"
    ffi_source <<~C
      #include <zlib.h>
      int road_z_init(void *z, int level, int window) {
        return deflateInit2((z_stream *)z, level, Z_DEFLATED, window, 8, Z_DEFAULT_STRATEGY);
      }
      long road_z_bound(void *z, long len) { return deflateBound(z, len); }
      int road_z_dict(void *z, const char *dict, long len) { return deflateSetDictionary(z, (const Bytef *)dict, len); }
      /* zlib holds both addresses only during this call. */
      int road_z_deflate(void *z, const char *src, void *out, int flush) {
        z_stream *s = z;
        s->next_in = (Bytef *)src;
        s->next_out = out;
        int rc = deflate(s, flush);
        s->next_in = s->next_out = NULL;
        return rc;
      }
      int road_z_end(void *z) { return deflateEnd(z); }
      long road_crc32(const char *src, long len) { return crc32(0, (const Bytef *)src, len); }
      long road_crc32_combine(long crc1, long crc2, long len2) { return crc32_combine(crc1, crc2, len2); }
    C
    ffi_func :free, [:ptr], :void
    ffi_func :road_z_init, [:ptr, :int, :int], :int
    ffi_func :road_z_bound, [:ptr, :long], :long
    ffi_func :road_z_dict, [:ptr, :binstr, :long], :int
    ffi_func :road_z_deflate, [:ptr, :binstr, :ptr, :int], :int
    ffi_func :road_z_end, [:ptr], :int
    ffi_func :road_crc32, [:binstr, :long], :long
    ffi_func :road_crc32_combine, [:long, :long, :long], :long

    OK = 0
    STREAM_END = 1
    SYNC_FLUSH = 2
    FINISH = 4
    RAW = -15  # window bits: deflate alone
    GZIP = 31  # window bits: zlib adds the gzip header and trailer
    MAX = 0xffffffff
    UNIX = 3

    # A whole gzip member, or "" when zlib fails.
    def self.gzip(text, level) = deflate(text, nil, level, GZIP, FINISH, STREAM_END)

    # A raw block that ends on a byte, primed with dict, or "" when zlib fails.
    def self.block(text, dict, level) = deflate(text, dict, level, RAW, SYNC_FLUSH, OK)

    def self.deflate(text, dict, level, window, flush, done)
      return "" if text.bytesize > MAX
      stream = RoadZlib.z_stream_new
      open = false
      begin
        return "" unless RoadZlib.road_z_init(stream, level, window) == OK
        open = true
        return "" if dict && !dict.empty? && RoadZlib.road_z_dict(stream, dict, dict.bytesize) != OK
        room = RoadZlib.road_z_bound(stream, text.bytesize) + 16 # the flush marker
        return "" if room > MAX
        out = IO::Buffer.new(room)
        RoadZlib.z_stream_set_avail_in(stream, text.bytesize)
        RoadZlib.z_stream_set_avail_out(stream, room)
        # Spinel copies text for each native call, so it goes to zlib once.
        rc = RoadZlib.road_z_deflate(stream, text, out, flush)
        return "" unless rc == done && RoadZlib.z_stream_get_avail_in(stream) == 0
        out.set_value(:U8, 9, UNIX) if window == GZIP # the same system byte everywhere, as in HEADER
        out.get_string(0, room - RoadZlib.z_stream_get_avail_out(stream))
      ensure
        out.free if out
        RoadZlib.road_z_end(stream) if open
        RoadZlib.free(stream)
      end
    end
  end
else
  require "zlib"
end

class Road
  module Gzip
    LEVEL = 6 # zlib's default
    WINDOW = 32_768
    HEADER = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03".b.freeze
    FINAL_BLOCK = "\x03\x00".b.freeze

    # The gzip bytes of text, or "" when zlib fails.
    def self.compress(text)
      if RUBY_ENGINE == "spinel"
        RoadZlib.gzip(text, LEVEL)
      else
        deflater = Zlib::Deflate.new(LEVEL, -Zlib::MAX_WBITS, 8, Zlib::DEFAULT_STRATEGY)
        raw = deflater.deflate(text, Zlib::FINISH)
        deflater.close
        HEADER + raw + [Zlib.crc32(text), text.bytesize & 0xffffffff].pack("VV")
      end
    end

    # A raw deflate block for text, byte-aligned on a non-final SYNC_FLUSH boundary.
    # Pass dict (up to the preceding 32 KiB of uncompressed bytes) so back-references
    # reach into what comes right before this block in the spliced stream.
    def self.deflate_block(text, dict = nil)
      return "".b if text.empty?
      if RUBY_ENGINE == "spinel"
        dict = dict.byteslice(dict.bytesize - WINDOW, WINDOW) if dict && dict.bytesize > WINDOW
        RoadZlib.block(text, dict, LEVEL)
      else
        deflater = Zlib::Deflate.new(LEVEL, -Zlib::MAX_WBITS, 8, Zlib::DEFAULT_STRATEGY)
        if dict && !dict.empty?
          d = dict.bytesize > WINDOW ? dict.byteslice(dict.bytesize - WINDOW, WINDOW) : dict
          deflater.set_dictionary(d)
        end
        raw = deflater.deflate(text, Zlib::SYNC_FLUSH)
        deflater.close
        raw
      end
    end

    # Unsigned 32-bit CRC-32 of text.
    def self.crc32(text)
      return 0 if text.empty?
      if RUBY_ENGINE == "spinel"
        RoadZlib.road_crc32(text, text.bytesize)
      else
        Zlib.crc32(text)
      end
    end

    # Combines crc1 and crc2 where crc2 covers len2 bytes following crc1's bytes.
    def self.crc32_combine(crc1, crc2, len2)
      return crc1 if len2 <= 0
      if RUBY_ENGINE == "spinel"
        RoadZlib.road_crc32_combine(crc1, crc2, len2)
      else
        Zlib.crc32_combine(crc1, crc2, len2)
      end
    end

    # The 8-byte gzip trailer (CRC-32 and uncompressed size mod 2^32).
    def self.trailer(crc, size)
      [crc & 0xffffffff, size & 0xffffffff].pack("VV")
    end

    # Whether an Accept-Encoding field takes gzip: named, or "*", without q=0. A named
    # gzip decides over "*".
    def self.accepted?(field)
      star = false
      field.to_s.split(",").each do |part|
        pieces = part.split(";")
        name = pieces.first.to_s.strip.downcase
        next unless name == "gzip" || name == "*"
        wanted = true
        pieces.drop(1).each do |param|
          param = param.strip
          wanted = param.delete_prefix("q=").to_f > 0 if param.start_with?("q=")
        end
        return wanted if name == "gzip"
        star = wanted
      end
      star
    end
  end
end

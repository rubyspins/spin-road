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
    ffi_source <<~C
      #include <stdlib.h>
      #include <string.h>
      #include <zlib.h>
      /* One growing buffer per thread; Spinel copies a :binstr result into a String. */
      static __thread unsigned char *road_gz_buf = NULL;
      static __thread size_t road_gz_cap = 0;
      const char *road_gzip(const char *src, long len, int level) {
        static const unsigned char head[10] = {0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3};
        z_stream z;
        memset(&z, 0, sizeof z);
        sp_ffi_bin_len = 0;
        if (len < 0 || deflateInit2(&z, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) return "";
        size_t need = 18 + deflateBound(&z, (uLong)len);
        if (need > road_gz_cap) {
          unsigned char *grown = realloc(road_gz_buf, need);
          if (!grown) { deflateEnd(&z); return ""; }
          road_gz_buf = grown;
          road_gz_cap = need;
        }
        memcpy(road_gz_buf, head, 10);
        z.next_in = (Bytef *)src;
        z.avail_in = (uInt)len;
        z.next_out = road_gz_buf + 10;
        z.avail_out = (uInt)(road_gz_cap - 18);
        int rc = deflate(&z, Z_FINISH);
        size_t out = 10 + z.total_out;
        deflateEnd(&z);
        if (rc != Z_STREAM_END) return "";
        uLong crc = crc32(crc32(0L, Z_NULL, 0), (const Bytef *)src, (uInt)len);
        uLong size = (uLong)len;
        for (int i = 0; i < 4; i++) road_gz_buf[out++] = (unsigned char)(crc >> (8 * i));
        for (int i = 0; i < 4; i++) road_gz_buf[out++] = (unsigned char)(size >> (8 * i));
        sp_ffi_bin_len = (int)out;
        return (const char *)road_gz_buf;
      }
    C
    ffi_func :road_gzip, [:binstr, :long, :int], :binstr
  end
else
  require "zlib"
end

class Road
  module Gzip
    LEVEL = 6 # zlib's default
    HEADER = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03".b

    # The gzip bytes of text, or "" when zlib fails.
    def self.compress(text)
      if RUBY_ENGINE == "spinel"
        RoadZlib.road_gzip(text, text.bytesize, LEVEL)
      else
        deflater = Zlib::Deflate.new(LEVEL, -Zlib::MAX_WBITS, 8, Zlib::DEFAULT_STRATEGY)
        raw = deflater.deflate(text, Zlib::FINISH)
        deflater.close
        HEADER + raw + [Zlib.crc32(text), text.bytesize & 0xffffffff].pack("VV")
      end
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

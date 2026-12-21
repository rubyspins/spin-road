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
      const char *road_deflate_block(const char *src, long len, const char *dict, long dict_len, int level) {
        z_stream z;
        memset(&z, 0, sizeof z);
        sp_ffi_bin_len = 0;
        if (len <= 0 || deflateInit2(&z, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY) != Z_OK) return "";
        if (dict_len > 0) {
          if (dict_len > 32768) {
            dict += dict_len - 32768;
            dict_len = 32768;
          }
          if (deflateSetDictionary(&z, (const Bytef *)dict, (uInt)dict_len) != Z_OK) {
            deflateEnd(&z);
            return "";
          }
        }
        size_t need = deflateBound(&z, (uLong)len) + 64;
        if (need > road_gz_cap) {
          unsigned char *grown = realloc(road_gz_buf, need);
          if (!grown) { deflateEnd(&z); return ""; }
          road_gz_buf = grown;
          road_gz_cap = need;
        }
        z.next_in = (Bytef *)src;
        z.avail_in = (uInt)len;
        z.next_out = road_gz_buf;
        z.avail_out = (uInt)road_gz_cap;
        int rc = deflate(&z, Z_SYNC_FLUSH);
        size_t out = z.total_out;
        deflateEnd(&z);
        if (rc != Z_OK || z.avail_in != 0) return "";
        sp_ffi_bin_len = (int)out;
        return (const char *)road_gz_buf;
      }
      long road_crc32(const char *src, long len) {
        if (len <= 0) return 0;
        return (long)crc32(crc32(0L, Z_NULL, 0), (const Bytef *)src, (uInt)len);
      }
      long road_crc32_combine(long crc1, long crc2, long len2) {
        if (len2 <= 0) return crc1;
        return (long)crc32_combine((uLong)crc1, (uLong)crc2, (z_off_t)len2);
      }
    C
    ffi_func :road_gzip, [:binstr, :long, :int], :binstr
    ffi_func :road_deflate_block, [:binstr, :long, :binstr, :long, :int], :binstr
    ffi_func :road_crc32, [:binstr, :long], :long
    ffi_func :road_crc32_combine, [:long, :long, :long], :long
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
        RoadZlib.road_gzip(text, text.bytesize, LEVEL)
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
        if dict.nil? || dict.empty?
          RoadZlib.road_deflate_block(text, text.bytesize, "", 0, LEVEL)
        else
          RoadZlib.road_deflate_block(text, text.bytesize, dict, dict.bytesize, LEVEL)
        end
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

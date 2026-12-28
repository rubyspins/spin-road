# frozen_string_literal: true

# Isolated Argon2id backend for Road::Password.
#
# Delegates all cryptography to OpenSSL 3.2+ (`EVP_KDF_fetch("ARGON2ID")` via
# `OSSL_PARAM_BLD`, with zero OpenSSL header or struct-layout dependencies so builds
# succeed on OpenSSL 3.0 and LibreSSL too). On CRuby, falls back to the optional
# `argon2` gem when the system libcrypto lacks ARGON2ID (e.g. Ubuntu 24.04 OpenSSL 3.0).
#
# Kept in its own small module so native derivation can swap cleanly to an upstream
# Spinel `OpenSSL::KDF` method if Spinel adds Argon2id later.
require "openssl"

class Road
  module Argon2
    VERSION = 0x13 # Argon2 v=19 (RFC 9106)
    MAX_KEY_LEN = 128

    if RUBY_ENGINE == "spinel"
      module Native
        ffi_source <<~C
          #include <dlfcn.h>
          #include <stdint.h>
          #include <stddef.h>
          #include <string.h>

          typedef void *(*road_kdf_fetch_fn)(void *, const char *, const char *);
          typedef void  (*road_free_fn)(void *);
          typedef void *(*road_kdf_ctx_new_fn)(void *);
          typedef int   (*road_kdf_derive_fn)(void *, unsigned char *, size_t, const void *);
          typedef void *(*road_bld_new_fn)(void);
          typedef int   (*road_bld_oct_fn)(void *, const char *, const void *, size_t);
          typedef int   (*road_bld_u32_fn)(void *, const char *, uint32_t);
          typedef void *(*road_bld_to_fn)(void *);
          typedef void  (*road_err_clear_fn)(void);

          typedef struct {
            road_kdf_fetch_fn fetch;
            road_free_fn kfree;
            road_kdf_ctx_new_fn cnew;
            road_free_fn cfree;
            road_kdf_derive_fn derive;
            road_bld_new_fn bnew;
            road_free_fn bfree;
            road_bld_oct_fn boct;
            road_bld_u32_fn bu32;
            road_bld_to_fn bto;
            road_free_fn pfree;
            road_err_clear_fn clear_err;
            int ready;
          } road_argon2_syms_t;

          static road_argon2_syms_t road_a2_syms;
          static int road_a2_state = 0; /* 0=uninit, 1=loading, 2=ready */
          static _Thread_local unsigned char road_argon2_buf[128];

          static int road_argon2_load_syms(void) {
            if (__atomic_load_n(&road_a2_state, __ATOMIC_ACQUIRE) == 2)
              return road_a2_syms.ready;
            int expected = 0;
            if (__atomic_compare_exchange_n(&road_a2_state, &expected, 1, 0,
                                            __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
              road_a2_syms.fetch = (road_kdf_fetch_fn)dlsym(RTLD_DEFAULT, "EVP_KDF_fetch");
              road_a2_syms.kfree = (road_free_fn)dlsym(RTLD_DEFAULT, "EVP_KDF_free");
              road_a2_syms.cnew = (road_kdf_ctx_new_fn)dlsym(RTLD_DEFAULT, "EVP_KDF_CTX_new");
              road_a2_syms.cfree = (road_free_fn)dlsym(RTLD_DEFAULT, "EVP_KDF_CTX_free");
              road_a2_syms.derive = (road_kdf_derive_fn)dlsym(RTLD_DEFAULT, "EVP_KDF_derive");
              road_a2_syms.bnew = (road_bld_new_fn)dlsym(RTLD_DEFAULT, "OSSL_PARAM_BLD_new");
              road_a2_syms.bfree = (road_free_fn)dlsym(RTLD_DEFAULT, "OSSL_PARAM_BLD_free");
              road_a2_syms.boct = (road_bld_oct_fn)dlsym(RTLD_DEFAULT, "OSSL_PARAM_BLD_push_octet_string");
              road_a2_syms.bu32 = (road_bld_u32_fn)dlsym(RTLD_DEFAULT, "OSSL_PARAM_BLD_push_uint32");
              road_a2_syms.bto = (road_bld_to_fn)dlsym(RTLD_DEFAULT, "OSSL_PARAM_BLD_to_param");
              road_a2_syms.pfree = (road_free_fn)dlsym(RTLD_DEFAULT, "OSSL_PARAM_free");
              road_a2_syms.clear_err = (road_err_clear_fn)dlsym(RTLD_DEFAULT, "ERR_clear_error");
              road_a2_syms.ready = (road_a2_syms.fetch && road_a2_syms.kfree &&
                                    road_a2_syms.cnew && road_a2_syms.cfree &&
                                    road_a2_syms.derive && road_a2_syms.bnew &&
                                    road_a2_syms.bfree && road_a2_syms.boct &&
                                    road_a2_syms.bu32 && road_a2_syms.bto &&
                                    road_a2_syms.pfree) ? 1 : 0;
              __atomic_store_n(&road_a2_state, 2, __ATOMIC_RELEASE);
              return road_a2_syms.ready;
            }
            while (__atomic_load_n(&road_a2_state, __ATOMIC_ACQUIRE) != 2) { }
            return road_a2_syms.ready;
          }

          static void road_argon2_clear_err(void) {
            if (road_a2_syms.clear_err) road_a2_syms.clear_err();
          }

          int road_argon2_available(void) {
            if (!road_argon2_load_syms()) return 0;
            void *kdf = road_a2_syms.fetch(NULL, "ARGON2ID", NULL);
            if (!kdf) {
              road_argon2_clear_err();
              return 0;
            }
            road_a2_syms.kfree(kdf);
            return 1;
          }

          const char *road_argon2_derive(const char *pass, long pass_len,
                                         const char *salt, long salt_len,
                                         long m_kib, long t_iter, long lanes, long out_len) {
            sp_ffi_bin_len = 0;
            if (out_len <= 0 || out_len > (long)sizeof(road_argon2_buf)) return "";
            if (!road_argon2_load_syms()) return "";

            void *kdf = road_a2_syms.fetch(NULL, "ARGON2ID", NULL);
            if (!kdf) {
              road_argon2_clear_err();
              return "";
            }
            void *ctx = road_a2_syms.cnew(kdf);
            road_a2_syms.kfree(kdf);
            if (!ctx) {
              road_argon2_clear_err();
              return "";
            }

            void *bld = road_a2_syms.bnew();
            if (!bld) {
              road_a2_syms.cfree(ctx);
              road_argon2_clear_err();
              return "";
            }
            int ok = road_a2_syms.boct(bld, "pass", pass, (size_t)pass_len) == 1 &&
                     road_a2_syms.boct(bld, "salt", salt, (size_t)salt_len) == 1 &&
                     road_a2_syms.bu32(bld, "threads", (uint32_t)1) == 1 &&
                     road_a2_syms.bu32(bld, "lanes", (uint32_t)lanes) == 1 &&
                     road_a2_syms.bu32(bld, "memcost", (uint32_t)m_kib) == 1 &&
                     road_a2_syms.bu32(bld, "iter", (uint32_t)t_iter) == 1 &&
                     road_a2_syms.bu32(bld, "version", (uint32_t)0x13) == 1;
            void *params = ok ? road_a2_syms.bto(bld) : NULL;
            road_a2_syms.bfree(bld);
            if (!params) {
              road_a2_syms.cfree(ctx);
              road_argon2_clear_err();
              return "";
            }

            ok = road_a2_syms.derive(ctx, road_argon2_buf, (size_t)out_len, params) == 1;
            road_a2_syms.pfree(params);
            road_a2_syms.cfree(ctx);
            if (!ok) {
              memset(road_argon2_buf, 0, sizeof(road_argon2_buf));
              road_argon2_clear_err();
              return "";
            }
            sp_ffi_bin_len = (int)out_len;
            return (const char *)road_argon2_buf;
          }
        C

        ffi_func :road_argon2_available, [], :int
        ffi_func :road_argon2_derive, %i[binstr long binstr long long long long long], :binstr, blocking: true
      end

      def self.available?
        OpenSSL::Digest.digest("SHA256", "") # ensure libcrypto stays linked under --as-needed
        Native.road_argon2_available == 1
      end

      def self.backend = available? ? :openssl : :none

      def self.derive(password, salt, memory_kib, iterations, parallelism, key_length)
        OpenSSL::Digest.digest("SHA256", "")
        out = Native.road_argon2_derive(password, password.bytesize, salt, salt.bytesize,
          memory_kib, iterations, parallelism, key_length)
        raise "OpenSSL Argon2id derivation failed" if out.bytesize != key_length

        out
      end
    else
      class OpenSSLBackend
        LIB_CANDIDATES = [nil, "libcrypto.so.3", "libcrypto.3.dylib", "libcrypto.dylib"].freeze

        def self.detect
          require "fiddle"
          LIB_CANDIDATES.each do |name|
            handle = name.nil? ? Fiddle::Handle::DEFAULT : Fiddle.dlopen(name)
            backend = build(handle)
            return backend if backend
          rescue Fiddle::DLError
            next
          end
          nil
        rescue LoadError
          nil
        end

        def self.build(handle)
          fetch = fn(handle, "EVP_KDF_fetch", [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOIDP)
          kfree = fn(handle, "EVP_KDF_free", [Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOID)
          cnew = fn(handle, "EVP_KDF_CTX_new", [Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOIDP)
          cfree = fn(handle, "EVP_KDF_CTX_free", [Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOID)
          derive = fn(handle, "EVP_KDF_derive", [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT)
          bnew = fn(handle, "OSSL_PARAM_BLD_new", [], Fiddle::TYPE_VOIDP)
          bfree = fn(handle, "OSSL_PARAM_BLD_free", [Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOID)
          boct = fn(handle, "OSSL_PARAM_BLD_push_octet_string", [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_SIZE_T], Fiddle::TYPE_INT)
          bu32 = fn(handle, "OSSL_PARAM_BLD_push_uint32", [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_UINT32_T], Fiddle::TYPE_INT)
          bto = fn(handle, "OSSL_PARAM_BLD_to_param", [Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOIDP)
          pfree = fn(handle, "OSSL_PARAM_free", [Fiddle::TYPE_VOIDP], Fiddle::TYPE_VOID)
          clear_err = begin
            fn(handle, "ERR_clear_error", [], Fiddle::TYPE_VOID)
          rescue Fiddle::DLError
            nil
          end

          kdf = fetch.call(nil, "ARGON2ID", nil)
          if kdf.nil? || kdf.null?
            clear_err&.call
            return nil
          end
          kfree.call(kdf)
          new(fetch, kfree, cnew, cfree, derive, bnew, bfree, boct, bu32, bto, pfree, clear_err)
        rescue Fiddle::DLError
          nil
        end

        def self.fn(handle, sym, args, ret) = Fiddle::Function.new(handle[sym], args, ret)

        def initialize(fetch, kfree, cnew, cfree, derive, bnew, bfree, boct, bu32, bto, pfree, clear_err)
          @fetch = fetch
          @kfree = kfree
          @cnew = cnew
          @cfree = cfree
          @derive = derive
          @bnew = bnew
          @bfree = bfree
          @boct = boct
          @bu32 = bu32
          @bto = bto
          @pfree = pfree
          @clear_err = clear_err
        end

        def available?
          kdf = @fetch.call(nil, "ARGON2ID", nil)
          if kdf.nil? || kdf.null?
            @clear_err&.call
            return false
          end
          @kfree.call(kdf)
          true
        end

        def derive(password, salt, memory_kib, iterations, parallelism, key_length)
          kdf = @fetch.call(nil, "ARGON2ID", nil)
          if kdf.nil? || kdf.null?
            @clear_err&.call
            raise "OpenSSL ARGON2ID unavailable"
          end
          ctx = @cnew.call(kdf)
          @kfree.call(kdf)
          if ctx.nil? || ctx.null?
            @clear_err&.call
            raise "OpenSSL EVP_KDF_CTX_new failed"
          end

          params = nil
          begin
            bld = @bnew.call
            raise "OpenSSL OSSL_PARAM_BLD_new failed" if bld.nil? || bld.null?

            begin
              ok = @boct.call(bld, "pass", password, password.bytesize) == 1 &&
                   @boct.call(bld, "salt", salt, salt.bytesize) == 1 &&
                   @bu32.call(bld, "threads", 1) == 1 &&
                   @bu32.call(bld, "lanes", parallelism) == 1 &&
                   @bu32.call(bld, "memcost", memory_kib) == 1 &&
                   @bu32.call(bld, "iter", iterations) == 1 &&
                   @bu32.call(bld, "version", VERSION) == 1
              params = ok ? @bto.call(bld) : nil
            ensure
              @bfree.call(bld)
            end
            raise "OpenSSL Argon2id parameters failed" if params.nil? || params.null?

            out = String.new("\0" * key_length, encoding: Encoding::BINARY)
            res = @derive.call(ctx, out, key_length, params)
            unless res == 1
              @clear_err&.call
              raise "OpenSSL Argon2id derivation failed"
            end
            out
          ensure
            @pfree.call(params) if params && !params.null?
            @cfree.call(ctx)
          end
        end
      end

      class GemBackend
        def self.detect
          require "argon2"
          return nil unless defined?(::Argon2::Ext) && ::Argon2::Ext.respond_to?(:argon2id_hash_raw)

          new
        rescue LoadError
          nil
        end

        def available? = true

        def derive(password, salt, memory_kib, iterations, parallelism, key_length)
          out = nil
          ::FFI::MemoryPointer.new(:char, key_length) do |buffer|
            ret = ::Argon2::Ext.argon2id_hash_raw(iterations, memory_kib, parallelism,
              password, password.bytesize,
              salt, salt.bytesize,
              buffer, key_length)
            raise "argon2 gem derivation failed (code #{ret})" unless ret == 0

            out = buffer.read_string(key_length).b
          end
          out
        end
      end

      @detect_lock = Mutex.new
      @resolved = false
      @openssl_backend = nil
      @gem_backend = nil

      def self.resolve_backend
        return if @resolved

        @detect_lock.synchronize do
          return if @resolved

          @openssl_backend = OpenSSLBackend.detect
          @gem_backend = GemBackend.detect unless @openssl_backend
          @resolved = true
        end
      end

      def self.available?
        resolve_backend
        return @openssl_backend.available? if @openssl_backend

        !@gem_backend.nil?
      end

      def self.backend
        resolve_backend
        return :openssl if @openssl_backend
        return :argon2_gem if @gem_backend

        :none
      end

      def self.derive(password, salt, memory_kib, iterations, parallelism, key_length)
        resolve_backend
        return @openssl_backend.derive(password, salt, memory_kib, iterations, parallelism, key_length) if @openssl_backend
        return @gem_backend.derive(password, salt, memory_kib, iterations, parallelism, key_length) if @gem_backend

        raise "Argon2id is unavailable"
      end
    end
  end
end

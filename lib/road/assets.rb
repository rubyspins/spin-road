# frozen_string_literal: true

require_relative "../road"
require_relative "conditional_get"

class Road
  # Serves built frontend assets identically on Rack (CRuby) and natively (Spinel),
  # with strict path confinement, MIME types, long-lived caching for fingerprinted
  # assets, ETag revalidation (304 Not Modified) for HTML and unhashed files, and
  # optional SPA HTML fallback that keeps API errors separate.
  #
  #   require "road/assets"
  #
  #   class App < Road
  #     on "/items" do
  #       ...
  #     end
  #
  #     assets name: "bookstore", fallback: "index.html", exclude_fallback: ["/items"]
  #   end
  module Assets
    DEFAULT_IMMUTABLE_CACHE = "public, max-age=31536000, immutable"
    DEFAULT_REVALIDATE_CACHE = "no-cache"
    DEFAULT_EXCLUDE_EXTENSIONS = ["map"].freeze
    FINGERPRINT = /[.-][A-Za-z0-9_-]{8,}\.[A-Za-z0-9]+\z/

    class Handler
      def initialize(app, dir: nil, name: nil, env_var: "ROAD_ASSETS_DIR",
                     immutable_prefix: "/assets/",
                     immutable_cache: DEFAULT_IMMUTABLE_CACHE,
                     revalidate_cache: DEFAULT_REVALIDATE_CACHE,
                     fallback: "index.html",
                     exclude_fallback: [],
                     exclude_extensions: DEFAULT_EXCLUDE_EXTENSIONS)
        @app = app
        @explicit_dir = dir ? dir.to_s.delete_suffix("/") : nil
        @env_var = env_var
        @search_dirs = build_search_dirs(name)
        @immutable_prefix = normalize_prefix(immutable_prefix)
        @immutable_dir = @immutable_prefix.delete_prefix("/")
        @immutable_cache = immutable_cache
        @revalidate_cache = revalidate_cache
        @fallback = fallback ? fallback.to_s.delete_prefix("/") : nil
        @exclude_fallback = exclude_fallback.map { |p| normalize_exclude(p) }.reject(&:empty?)
        @exclude_extensions = exclude_extensions.map { |e| e.to_s.downcase.delete_prefix(".") }
        @etag_lock = Road::Lock.new
        @etag_cache = {}
      end

      def call(req, rest)
        method = req.method
        return rest.call unless method == "GET" || method == "HEAD"

        path = req.path
        return rest.call if @app.router.path_matched?(path)

        root = resolve_root
        return rest.call if root.nil?

        return serve_index(root, req, rest, vary_accept: false) if path == "/"

        served = serve_exact(root, path, req)
        return served if served

        return serve_index(root, req, rest, vary_accept: true) if fallback_allowed?(path, req)

        rest.call
      end

      def resolve_root
        if @env_var
          env_dir = ENV[@env_var]
          return real_dir(env_dir) if env_dir && !env_dir.empty?
        end
        return real_dir(@explicit_dir) if @explicit_dir

        sibling = "#{File.expand_path($0)}.assets"
        found = real_dir(sibling)
        return found if found

        @search_dirs.each do |candidate|
          found = real_dir(candidate)
          return found if found
        end
        nil
      end

      private

      def build_search_dirs(name)
        dirs = []
        if name && !name.to_s.empty?
          clean = name.to_s
          dirs << "build/#{clean}.assets"
          dirs << "#{clean}.assets"
        end
        dirs << "public"
        dirs << "frontend/dist"
        dirs
      end

      def normalize_prefix(prefix)
        return "" if prefix.nil? || prefix.empty?

        p = prefix.start_with?("/") ? prefix : "/#{prefix}"
        p.end_with?("/") ? p : "#{p}/"
      end

      def normalize_exclude(prefix)
        p = prefix.to_s.delete_suffix("/")
        return "" if p.empty?

        p.start_with?("/") ? p : "/#{p}"
      end

      def real_dir(path)
        return nil unless File.directory?(path)

        File.realpath(path)
      rescue SystemCallError
        nil
      end

      def serve_exact(root, path, req)
        raw_rel = path.delete_prefix("/")
        return nil unless Road.safe_path?(raw_rel)

        rel = Road.unescape_path(raw_rel)
        return nil unless Road.safe_path?(rel)

        full = confined_file(root, rel)
        return nil unless full
        return nil if excluded_extension?(rel)

        cache = fingerprinted?(rel) ? @immutable_cache : @revalidate_cache
        send_asset(full, rel, cache, req, vary_accept: false)
      end

      def serve_index(root, req, rest, vary_accept:)
        return rest.call unless @fallback && Road.safe_path?(@fallback)

        full = confined_file(root, @fallback)
        return rest.call unless full

        send_asset(full, @fallback, @revalidate_cache, req, vary_accept:)
      end

      def confined_file(root, rel)
        candidate = "#{root}/#{rel}"
        return nil unless File.file?(candidate)

        real = File.realpath(candidate)
        return nil unless real.start_with?("#{root}/")

        real
      rescue SystemCallError
        nil
      end

      def excluded_extension?(rel)
        return false if @exclude_extensions.empty?

        ext = extension_of(rel)
        !ext.empty? && @exclude_extensions.include?(ext)
      end

      def extension_of(rel)
        base = File.basename(rel)
        dot = base.rindex(".")
        return "" if dot.nil? || dot == 0 || dot == base.length - 1

        base[dot + 1, base.length - dot - 1].downcase
      end

      def fingerprinted?(rel)
        return false if @immutable_dir.empty?
        return false unless rel.start_with?(@immutable_dir)

        File.basename(rel).match?(FINGERPRINT)
      end

      def fallback_allowed?(path, req)
        return false unless @fallback
        return false unless accepts_html?(req)
        return false if excluded_prefix?(path)
        return false if !@immutable_prefix.empty? && path.start_with?(@immutable_prefix)

        raw_rel = path.delete_prefix("/")
        return false unless Road.safe_path?(raw_rel)

        rel = Road.unescape_path(raw_rel)
        return false unless Road.safe_path?(rel)
        return false if File.basename(rel).include?(".")

        true
      end

      def excluded_prefix?(path)
        @exclude_fallback.each do |prefix|
          return true if path == prefix || path.start_with?("#{prefix}/")
        end
        false
      end

      def accepts_html?(req)
        accept = req.header("accept")
        return false if accept.nil? || accept.empty?

        lower = accept.downcase
        return false unless lower.include?("text/html")

        !lower.match?(%r{text/html\s*;\s*q=0(?:\.0+)?(?:\s*,|\s*\z)})
      end

      def send_asset(real_path, rel, cache_control, req, vary_accept:)
        res = Road::CURRENT.res
        tag = file_etag(real_path)
        quoted_tag = "\"#{tag}\""
        res["etag"] = quoted_tag
        res["cache-control"] = cache_control if cache_control
        res["vary"] = "Accept" if vary_accept

        inm = req.if_none_match
        if inm && Road::ConditionalGet.matches?(inm, quoted_tag)
          res.status = 304
          res.headers.delete("content-length")
          return res
        end

        mime = Road::MIME_TYPES[extension_of(rel)] || "application/octet-stream"
        res.send_path(mime, real_path)
        res
      end

      # Deterministic 64-bit content digest (two 32-bit FNV-1a lanes) streamed in CHUNK
      # slices: stays within signed 64-bit Fixnums on Spinel with no OpenSSL dependency.
      def file_etag(real_path)
        st = File.stat(real_path)
        size = st.size
        mtime = st.mtime.to_i * 1_000_000_000 + st.mtime.nsec
        cached = @etag_lock.synchronize { @etag_cache[real_path] }
        return cached[2] if cached && cached[0] == size && cached[1] == mtime

        h1 = 2_166_136_261
        h2 = 33_554_467
        File.open(real_path, "rb") do |io|
          while (chunk = io.read(Road::CHUNK))
            i = 0
            len = chunk.bytesize
            while i < len
              b = chunk.getbyte(i)
              h1 = ((h1 ^ b) * 16_777_619) & 0xffffffff
              h2 = ((h2 ^ ((b + i) & 0xff)) * 16_777_619) & 0xffffffff
              i += 1
            end
          end
        end
        tag = "#{size.to_s(16)}-#{h1.to_s(16).rjust(8, "0")}#{h2.to_s(16).rjust(8, "0")}"
        @etag_lock.synchronize { @etag_cache[real_path] = [size, mtime, tag] }
        tag
      end
    end
  end

  class << self
    # Mounts built frontend assets on this Road app (both Rack and native).
    # Unmatched GET/HEAD requests look up regular files inside the asset root,
    # with immutable caching on fingerprinted /assets/* files, ETag/304 revalidation
    # on HTML and unhashed files, and optional SPA fallback to index.html for
    # browser navigation requests outside exclude_fallback prefixes.
    def assets(dir = nil, name: nil, env_var: "ROAD_ASSETS_DIR",
               immutable_prefix: "/assets/",
               immutable_cache: Assets::DEFAULT_IMMUTABLE_CACHE,
               revalidate_cache: Assets::DEFAULT_REVALIDATE_CACHE,
               fallback: "index.html",
               exclude_fallback: [],
               exclude_extensions: Assets::DEFAULT_EXCLUDE_EXTENSIONS)
      handler = Assets::Handler.new(
        self,
        dir:,
        name:,
        env_var:,
        immutable_prefix:,
        immutable_cache:,
        revalidate_cache:,
        fallback:,
        exclude_fallback:,
        exclude_extensions:
      )
      around("") { |req, rest| handler.call(req, rest) }
      nil
    end
  end
end

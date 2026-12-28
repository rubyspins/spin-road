# frozen_string_literal: true

# Road static cache: fingerprinted files served from each worker's memory, read once
# and gzipped once.
#
#   require "road/static_cache"
#
#   class App < Road
#     cached_static "/assets", "public/assets"     # megabytes: 32, entries: 1024
#   end
#
# Like static, it answers GET and HEAD for regular files under root, and the same paths
# are 404s. The first request for a file reads it; later ones answer from memory without
# touching the disk, so files must not change while the app runs: give them a content
# hash in their name. Answers carry cache_control (a year, immutable, by default). A
# file that gzip makes smaller is kept both ways and answered with
# vary: accept-encoding, gzipped for clients that take gzip. Range requests, files over
# 1 MB and files that no longer fit are sent from disk as static does. Each worker keeps
# at most megabytes of files and entries files, oldest dropped first.
require_relative "../road"
require_relative "gzip"

class Road
  class StaticCache
    IMMUTABLE = "public, max-age=31536000, immutable"
    MAX_FILE_BYTES = 1_048_576

    class Entry
      attr_reader :body, :gzip, :content_type, :size

      def initialize(body, gzip, content_type)
        @body = body
        @gzip = gzip
        @content_type = content_type
        @size = body.bytesize + gzip.bytesize
      end
    end

    attr_reader :root

    def initialize(root, megabytes, entries, cache_control = IMMUTABLE)
      @cache_control = cache_control
      raise ArgumentError, "cached_static megabytes must be a non-negative Integer" unless megabytes.is_a?(Integer) && megabytes >= 0
      raise ArgumentError, "cached_static entries must be a positive Integer" unless entries.is_a?(Integer) && entries >= 1

      @root = root.delete_suffix("/")
      @budget = megabytes * 1_048_576
      @limit = entries
      @lock = Road::Lock.new
      @entries = {}
      @bytes = 0
    end

    def read(file)
      @lock.lock
      begin
        @entries[file]
      ensure
        @lock.unlock
      end
    end

    # Reads full and keeps it under file, or nil when it is too big to keep.
    def load(file, full, content_type)
      size = File.size(full)
      return nil if size > MAX_FILE_BYTES || size > @budget

      body = File.binread(full)
      gzip = Gzip.compress(body)
      gzip = "" if gzip.bytesize >= body.bytesize
      entry = Entry.new(body, gzip, content_type)
      return nil if entry.size > @budget

      @lock.synchronize do
        kept = @entries[file]
        return kept unless kept.nil?

        while !@entries.empty? && (@entries.length >= @limit || @bytes + entry.size > @budget)
          oldest = @entries.keys.first
          @bytes -= @entries.delete(oldest).size
        end
        @entries[file] = entry
        @bytes += entry.size
      end
      entry
    end

    # Memory only. The regular route populates the cache on a miss.
    def serve_cached(file, request, response)
      return false if request.header("range")

      entry = read(file)
      return false unless entry

      write_entry(entry, request, response)
      true
    end

    def write_entry(entry, request, response)
      response["cache-control"] = @cache_control if @cache_control
      if entry.gzip.empty?
        response.file(entry.content_type, entry.body)
      else
        response["vary"] = "accept-encoding"
        if Gzip.accepted?(request.header("accept-encoding"))
          response["content-encoding"] = "gzip"
          response.file(entry.content_type, entry.gzip)
        else
          response.file(entry.content_type, entry.body)
        end
      end
    end

    def count = @lock.synchronize { @entries.length }
    def bytes = @lock.synchronize { @bytes }
  end

  class << self
    # Serves files from memory at prefix. Use "/" or "" for the root URL.
    def cached_static(prefix, root, cache_control: StaticCache::IMMUTABLE, megabytes: 32, entries: 1024)
      cache = StaticCache.new(root, megabytes, entries, cache_control)
      get(Road.join(prefix == "/" ? "" : prefix, "*file")) { |file| cached_static_file(cache, file, cache_control) }
      cache
    end

    # The response for one file of cache, from memory when it can be.
    def cached_static_file(cache, file, cache_control)
      not_found! unless Road.safe_path?(file)
      ranged = !header("range").to_s.empty?
      entry = ranged ? nil : cache.read(file)
      if entry.nil?
        full = "#{cache.root}/#{file}"
        not_found! unless File.file?(full)
        entry = cache.load(file, full, Road.content_type_for(file)) unless ranged
        return send_file(cache.root, file, cache_control) if entry.nil?
      end
      cache.write_entry(entry, req, res)
      nil
    end
  end
end

# frozen_string_literal: true

# Opt-in one-time flash messages for Road apps, stored in the active session
# (works with both signed cookie sessions and server-side sessions).
#
#   require "road/session"      # or "road/server_sessions"
#   require "road/flash"
#
#   class App < Road
#     sessions secret: ENV.fetch("SESSION_SECRET")
#
#     post "/posts" do
#       flash["notice"] = "Saved"
#       redirect "/posts", 303
#     end
#
#     get "/posts" do
#       text flash["notice"] || ""
#     end
#   end
#
# A flash entry survives one redirect and is cleared after the next non-5xx request
# that touches flash. A 5xx response skips committing flash and saving the session, so
# the message is preserved for the retry. Routes that never call flash pay nothing and
# do not consume pending messages.
require "json"
require_relative "../road"

class Road
  FLASH_KEY = "_flash"

  def self.commit_flash(ctx)
    f = ctx.flash
    f.commit(ctx) if f
  end

  class Flash
    class Now
      def initialize(store) = @store = store

      def [](key) = @store[key.to_s]

      def []=(key, value)
        k = key.to_s
        if value.nil?
          @store.delete(k)
          nil
        else
          @store[k] = value.to_s
        end
      end

      def key?(key) = @store.key?(key.to_s)
      def empty? = @store.empty?
      def to_h = @store.dup
    end

    def initialize(incoming)
      @now = incoming
      @next = {}
      @now_proxy = nil
    end

    def [](key)
      k = key.to_s
      @next.key?(k) ? @next[k] : @now[k]
    end

    def []=(key, value)
      k = key.to_s
      if value.nil?
        @next.delete(k)
        @now.delete(k)
        nil
      else
        @next[k] = value.to_s
      end
    end

    def now = @now_proxy ||= Now.new(@now)

    def keep(key = nil)
      if key.nil?
        @now.each { |k, v| @next[k] = v unless @next.key?(k) }
      else
        k = key.to_s
        @next[k] = @now[k] if @now.key?(k) && !@next.key?(k)
      end
      self
    end

    def discard(key = nil)
      if key.nil?
        @next.clear
      else
        @next.delete(key.to_s)
      end
      self
    end

    def key?(key)
      k = key.to_s
      @next.key?(k) || @now.key?(k)
    end

    def empty? = @now.empty? && @next.empty?

    def to_h
      merged = @now.dup
      @next.each { |k, v| merged[k] = v }
      merged
    end

    def each(&) = to_h.each(&)

    def commit(ctx)
      sess = ctx.session
      return unless sess

      if @next.empty?
        sess.delete(FLASH_KEY)
      else
        sess[FLASH_KEY] = JSON.generate(@next)
      end
      nil
    end

    # Parses the stored JSON safely; malformed or non-String entries are ignored.
    def self.parse(raw)
      return {} unless raw.is_a?(String) && !raw.empty?

      data = JSON.parse(raw)
      return {} unless data.is_a?(Hash)

      clean = {}
      data.each { |k, v| clean[k] = v if k.is_a?(String) && v.is_a?(String) }
      clean
    rescue JSON::ParserError
      {}
    end
  end

  class << self
    def flash
      ctx = CURRENT
      existing = ctx.flash
      return existing if existing

      incoming = Flash.parse(session[FLASH_KEY])
      ctx.flash = Flash.new(incoming)
    end
  end
end

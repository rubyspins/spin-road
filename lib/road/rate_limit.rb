# frozen_string_literal: true

# Opt-in in-memory per-process rate limiting for Road routes and before filters.
#
#   require "road/rate_limit"
#
#   class App < Road
#     post "/login" do
#       rate_limit "login", to: 10, within: 180
#       # ...
#     end
#
#     post "/custom" do
#       rate_limit("login", to: 10, within: 180) do |retry_after|
#         flash["alert"] = "Too many attempts. Try again in #{retry_after} seconds."
#         redirect "/login", 303
#       end
#     end
#
#     before "/api" do
#       rate_limit "api", to: 100, within: 60, by: current_user_id
#     end
#   end
#
# Counts live in each server process's memory: with WORKERS=4, a visitor can reach up to
# four times the limit across workers. For a strict cross-process limit, enforce it at
# the reverse proxy in front.
require_relative "../road"

class Road
  class RateLimiter
    DEFAULT_MAX_KEYS = 10_000
    MAX_KEY_BYTES = 200 # a longer key is counted by its hash, so the size of the table stays bounded

    # What one visitor holds: an IPv4 address, or an IPv6 /64, since one connection
    # usually comes with all the addresses in it.
    def self.network(address)
      ip = Road.plain_ip(address.downcase)
      return ip unless ip.include?(":")
      left, right = ip.split("::", 2)
      groups = left.to_s.split(":")
      unless right.nil?
        tail = right.split(":")
        missing = 8 - groups.length - tail.length
        missing.times { groups << "0" } if missing > 0
        groups.concat(tail)
      end
      "#{groups.first(4).map { |group| group.to_i(16).to_s(16) }.join(":")}::/64"
    end

    class Entry
      attr_accessor :count, :reset_at, :limit

      def initialize(count, reset_at, limit)
        @count = count
        @reset_at = reset_at
        @limit = limit
      end
    end

    attr_reader :max_keys

    def initialize(max_keys: DEFAULT_MAX_KEYS, clock: nil)
      unless max_keys.is_a?(Integer) && max_keys >= 1
        raise ArgumentError, "max_keys must be a positive Integer (got #{max_keys.inspect})"
      end
      @max_keys = max_keys
      @clock = clock
      @lock = Road::Lock.new
      @entries = {} # "name\0key" => Entry
    end

    def size
      @lock.synchronize { @entries.length }
    end

    def clear
      @lock.synchronize { @entries.clear }
      nil
    end

    # Records one hit for (name, key) under a fixed window of `within` seconds with
    # limit `to`. Returns 0 when allowed, or retry_after (Integer >= 1) when over limit.
    def check(name, key, to:, within:)
      unless name.is_a?(String) && !name.empty?
        raise ArgumentError, "rate_limit name must be a non-empty String (got #{name.inspect})"
      end
      unless to.is_a?(Integer) && to >= 1
        raise ArgumentError, "rate_limit to: must be a positive Integer (got #{to.inspect})"
      end
      unless within.is_a?(Numeric) && within > 0
        raise ArgumentError, "rate_limit within: must be a positive number of seconds (got #{within.inspect})"
      end

      now = current_time
      window = within.to_f
      key = "#{key.bytesize}:#{key.hash}" if key.bytesize > MAX_KEY_BYTES
      composite = "#{name}\0#{key}"

      @lock.synchronize do
        entry = @entries[composite]
        if entry && entry.reset_at > now
          if entry.count >= to
            entry.limit = to if entry.limit != to
            return seconds_until(entry.reset_at, now)
          end
          entry.count += 1
          entry.limit = to
          return 0
        end

        make_room(now) if entry.nil? && @entries.length >= @max_keys

        if entry
          entry.count = 1
          entry.reset_at = now + window
          entry.limit = to
        else
          @entries[composite] = Entry.new(1, now + window, to)
        end
        0
      end
    end

    private

    def current_time
      clk = @clock
      clk ? clk.call.to_f : Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def seconds_until(reset_at, now)
      rem = (reset_at - now).ceil
      rem < 1 ? 1 : rem
    end

    # Drops what has expired. If that is not enough, drops 1% of the entries: those with the
    # fewest hits first, and entries at their limit last, the soonest to end first. So a flood
    # of new keys does not reset a blocked visitor, and a flood of blocked keys (cheap with
    # `to: 1` and a key the visitor chooses) does not lock out everyone else.
    def make_room(now)
      @entries.delete_if { |_k, entry| entry.reset_at <= now }
      return if @entries.length < @max_keys

      drop = @max_keys / 100
      drop = 1 if drop < 1
      ranked = @entries.keys.sort_by do |k|
        entry = @entries[k]
        [entry.count >= entry.limit ? Float::INFINITY : entry.count.to_f, entry.reset_at]
      end
      ranked.first(drop).each { |k| @entries.delete(k) }
    end
  end

  RATE_LIMITER_LOCK = Lock.new
  private_constant :RATE_LIMITER_LOCK

  class << self
    # Locked: threads that make the first requests at once must share one limiter, or the
    # hits counted by the others are lost.
    def rate_limiter
      RATE_LIMITER_LOCK.synchronize { @rate_limiter ||= RateLimiter.new }
    end

    # Configures the per-app in-memory rate limiter (max_keys: and optional clock: for tests).
    def rate_limits(max_keys: RateLimiter::DEFAULT_MAX_KEYS, clock: nil)
      @rate_limiter = RateLimiter.new(max_keys: max_keys, clock: clock)
    end

    # Enforces a fixed-window rate limit for `name` (to: requests within: seconds,
    # keyed by client_ip, an IPv6 one by its /64, unless by: is given). When over the limit, sets Retry-After
    # and halts with 429, or yields retry_after (seconds) to the block without halting
    # (returning false if the block does not halt). Returns true when allowed.
    def rate_limit(name, to:, within:, by: nil)
      key = by.nil? ? RateLimiter.network(client_ip) : by.to_s
      retry_after = rate_limiter.check(name.to_s, key, to: to, within: within)
      return true if retry_after == 0
      if block_given?
        yield retry_after
        return false
      end
      CURRENT.res["retry-after"] = retry_after.to_s
      raise Halt.new(429, "Too Many Requests")
    end
  end
end

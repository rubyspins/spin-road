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

        if entry.nil? && @entries.length >= @max_keys
          make_room(now)
          if @entries.length >= @max_keys
            # Every slot holds an active at-limit/blocked entry: fail closed instead of
            # evicting a blocked visitor.
            return earliest_retry_after(now)
          end
        end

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

    # Sweeps expired entries first; if still at capacity, evicts a batch of the lowest-count
    # non-blocked entries (`count < limit`) so flooding with new keys cannot evict or reset
    # an already-blocked visitor.
    def make_room(now)
      @entries.delete_if { |_k, entry| entry.reset_at <= now }
      return if @entries.length < @max_keys

      target = @max_keys / 10
      target = 1 if target < 1
      removed = 0
      while removed < target && @entries.length >= @max_keys
        min_count = nil
        @entries.each_value do |entry|
          c = entry.count
          next if c >= entry.limit
          min_count = c if min_count.nil? || c < min_count
        end
        break if min_count.nil?

        victims = []
        @entries.each do |k, entry|
          next unless entry.count == min_count && entry.count < entry.limit
          victims << k
          break if removed + victims.length >= target
        end
        break if victims.empty?
        victims.each { |k| @entries.delete(k) }
        removed += victims.length
      end
    end

    def earliest_retry_after(now)
      soonest = nil
      @entries.each_value do |entry|
        t = entry.reset_at
        soonest = t if soonest.nil? || t < soonest
      end
      soonest ? seconds_until(soonest, now) : 1
    end
  end

  class << self
    def rate_limiter
      @rate_limiter ||= RateLimiter.new
    end

    # Configures the per-app in-memory rate limiter (max_keys: and optional clock: for tests).
    def rate_limits(max_keys: RateLimiter::DEFAULT_MAX_KEYS, clock: nil)
      @rate_limiter = RateLimiter.new(max_keys: max_keys, clock: clock)
    end

    # Enforces a fixed-window rate limit for `name` (to: requests within: seconds,
    # keyed by client_ip unless by: is given). When over the limit, sets Retry-After
    # and halts with 429, or yields retry_after (seconds) to the block without halting
    # (returning false if the block does not halt). Returns true when allowed.
    def rate_limit(name, to:, within:, by: nil)
      key = by.nil? ? client_ip : by.to_s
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

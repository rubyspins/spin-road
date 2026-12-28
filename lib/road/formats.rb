# frozen_string_literal: true

# Opt-in HTTP Accept content negotiation for Road routes (RFC 9110 section 12.5.1).
#
#   require "road/formats"
#
#   class App < Road
#     get "/posts/:id(int)" do |id|
#       case accepts(:html, :json)
#       when :html then html "<h1>Post #{id}</h1>"
#       when :json then json({id: id})
#       end
#     end
#   end
#
# Parses quality values (q=0..1) and media-range specificity, adds Vary: Accept
# (preserving existing Vary tokens), and halts with 406 Not Acceptable when none of
# the offered formats is acceptable.
require_relative "../road"

class Road
  module Formats
    TYPES = {
      "html" => "text/html",
      "json" => "application/json",
      "text" => "text/plain",
      "xml" => "application/xml"
    }.freeze

    TOKEN = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/
    QVALUE = /\A(?:0(?:\.\d{1,3})?|1(?:\.0{1,3})?)\z/
    MAX_RANGES = 64

    class RangeItem
      attr_reader :type, :subtype, :q, :specificity

      def initialize(type, subtype, q, specificity)
        @type = type
        @subtype = subtype
        @q = q
        @specificity = specificity
      end
    end

    # Resolves a format symbol/name (:html, :json) or explicit MIME string ("text/csv").
    def self.media_type(format)
      str = format.to_s.strip.downcase
      TYPES[str] || str
    end

    # Parses an Accept header into RangeItems. Malformed entries are ignored.
    def self.parse_accept(header)
      ranges = []
      count = 0
      header.split(",").each do |raw|
        break if count >= MAX_RANGES

        count += 1
        item = parse_range(raw)
        ranges << item if item
      end
      ranges
    end

    def self.parse_range(raw)
      parts = raw.split(";")
      media = parts[0].to_s.strip.downcase
      slash = media.index("/")
      return nil unless slash

      type = media[0, slash]
      subtype = media[slash + 1, media.length - slash - 1]
      return nil unless valid_part?(type) && valid_part?(subtype)
      return nil if type == "*" && subtype != "*"

      q = 1.0
      extra_params = 0
      seen_q = false
      i = 1
      while i < parts.length
        param = parts[i].strip
        i += 1
        next if param.empty?

        eq = param.index("=")
        return nil unless eq

        k = param[0, eq].strip.downcase
        v = param[eq + 1, param.length - eq - 1].strip
        if k == "q"
          return nil if seen_q || !QVALUE.match?(v)

          seen_q = true
          q = v.to_f
        elsif !seen_q
          return nil unless TOKEN.match?(k) && !v.empty?

          extra_params += 1
        end
      end

      spec = if type == "*" then 0
             elsif subtype == "*" then 1
             else 2 + extra_params
             end
      RangeItem.new(type, subtype, q, spec)
    end

    def self.valid_part?(part) = part == "*" || TOKEN.match?(part)

    # Picks the best offered format for accept_header, or nil when none is acceptable.
    def self.negotiate(accept_header, offered)
      raise ArgumentError, "accepts requires at least one format" if offered.empty?
      return offered.first if accept_header.nil? || accept_header.strip.empty?

      ranges = parse_accept(accept_header)
      return nil if ranges.empty?

      best_fmt = nil
      best_q = 0.0
      offered.each do |fmt|
        mime = media_type(fmt)
        slash = mime.index("/")
        next unless slash

        o_type = mime[0, slash]
        o_sub = mime[slash + 1, mime.length - slash - 1]
        matched_spec = -1
        matched_q = 0.0
        ranges.each do |r|
          next unless (r.type == "*" || r.type == o_type) && (r.subtype == "*" || r.subtype == o_sub)

          if r.specificity > matched_spec || (r.specificity == matched_spec && r.q > matched_q)
            matched_spec = r.specificity
            matched_q = r.q
          end
        end
        next if matched_spec < 0 || matched_q <= 0.0

        if matched_q > best_q
          best_q = matched_q
          best_fmt = fmt
        end
      end
      best_fmt
    end

    # Adds "Accept" to a Vary header value without duplicating tokens.
    def self.merge_vary(existing)
      return "Accept" if existing.nil? || existing.strip.empty?
      return "*" if existing.strip == "*"

      tokens = existing.split(",").map(&:strip).reject(&:empty?)
      return existing if tokens.any? { |t| t.downcase == "accept" }

      "#{tokens.join(", ")}, Accept"
    end
  end

  class << self
    def accepts(*offered)
      res["vary"] = Formats.merge_vary(res["vary"])
      chosen = Formats.negotiate(header("accept"), offered)
      halt 406, "Not Acceptable" if chosen.nil?
      chosen
    end
  end
end

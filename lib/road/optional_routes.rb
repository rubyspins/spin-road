# frozen_string_literal: true

# Opt-in optional route segments and `.format` suffixes, expanded into plain segment-tree
# routes at boot so runtime route matching stays just as fast.
#
#   require "road/optional_routes"
#
#   class App < Road
#     get "/posts(.:format)" do |format|
#       format == "json" ? json(posts) : html(render(posts))
#     end
#
#     get "/posts/:id(int)(.:format)" do |id, format| ... end
#     get "/archive(/:year(int)(/:month(int)))" do |year, month| ... end
#   end
require_relative "../road"

class Road
  class ExpandedPattern
    attr_reader :pattern, :slots, :ints

    def initialize(pattern, slots, ints)
      @pattern = pattern
      @slots = slots
      @ints = ints
    end
  end

  module OptionalRoutes
    MAX_GROUPS = 6

    class TextPart
      attr_reader :text

      def initialize(text) = @text = text
    end

    class ParamPart
      attr_reader :raw, :slot, :is_int

      def initialize(raw, slot, is_int)
        @raw = raw
        @slot = slot
        @is_int = is_int
      end
    end

    class GroupPart
      attr_reader :parts

      def initialize(parts) = @parts = parts
    end

    # Expands pattern if it contains optional `(...)` groups; returns nil for plain routes.
    def self.expand(pattern)
      return nil unless has_optional_group?(pattern)

      slot_counter = [0]
      ints = []
      group_count = [0]
      parts, end_pos = parse_parts(pattern, 0, false, slot_counter, ints, group_count)
      raise ArgumentError, "unbalanced ')' in route pattern #{pattern.inspect}" if end_pos != pattern.length

      total_slots = slot_counter[0]
      raw_combos = combinations(parts)
      seen = {}
      expanded = []
      raw_combos.each do |combo|
        text = +""
        present_slots = []
        combo.each do |item|
          if item.is_a?(ParamPart)
            text << item.raw
            present_slots << item.slot
          else
            text << item.text
          end
        end
        text = "/" if text.empty?
        next if seen.key?(text)

        seen[text] = true
        slots = nil
        if total_slots > 0
          slots = Array.new(total_slots, -1)
          present_slots.each_with_index { |slot_idx, val_idx| slots[slot_idx] = val_idx }
        end
        expanded << ExpandedPattern.new(text, slots, ints.dup)
      end
      expanded
    end

    # True if pattern has any "(" or ")" outside typed `:name(int)` constraints.
    def self.has_optional_group?(pattern)
      return false unless pattern.include?("(") || pattern.include?(")")

      stripped = pattern.gsub(/:[A-Za-z0-9_]+\(int\)/, ":x")
      stripped.include?("(") || stripped.include?(")")
    end

    def self.parse_parts(pattern, pos, in_group, slot_counter, ints, group_count)
      parts = []
      buf = +""
      len = pattern.length
      while pos < len
        ch = pattern[pos]
        if ch == "("
          parts << TextPart.new(buf) unless buf.empty?
          buf = +""
          group_count[0] += 1
          raise ArgumentError, "too many optional groups in #{pattern.inspect} (max #{MAX_GROUPS})" if group_count[0] > MAX_GROUPS

          inner, next_pos = parse_parts(pattern, pos + 1, true, slot_counter, ints, group_count)
          raise ArgumentError, "empty optional group '()' in #{pattern.inspect}" if inner.empty?

          parts << GroupPart.new(inner)
          pos = next_pos
        elsif ch == ")"
          raise ArgumentError, "unbalanced ')' in route pattern #{pattern.inspect}" unless in_group

          parts << TextPart.new(buf) unless buf.empty?
          return [parts, pos + 1]
        elsif ch == ":"
          raw = pattern[pos, len - pos][/\A:[A-Za-z0-9_]+(?:\(int\))?/]
          if raw
            parts << TextPart.new(buf) unless buf.empty?
            buf = +""
            slot = slot_counter[0]
            slot_counter[0] += 1
            is_int = raw.end_with?("(int)")
            ints << slot if is_int
            parts << ParamPart.new(raw, slot, is_int)
            pos += raw.length
          else
            buf << ch
            pos += 1
          end
        else
          buf << ch
          pos += 1
        end
      end
      raise ArgumentError, "unclosed '(' in route pattern #{pattern.inspect}" if in_group

      parts << TextPart.new(buf) unless buf.empty?
      [parts, pos]
    end

    def self.combinations(parts)
      results = [[]]
      parts.each do |part|
        if part.is_a?(GroupPart)
          inner_combos = combinations(part.parts)
          next_results = []
          results.each do |prefix|
            next_results << prefix
            inner_combos.each { |ic| next_results << (prefix + ic) }
          end
          results = next_results
        else
          results = results.map { |prefix| prefix + [part] }
        end
      end
      results
    end
  end

  def self.expand_route_patterns(pattern) = OptionalRoutes.expand(pattern)
end

# frozen_string_literal: true

# Text for pages and email: "3 hours ago", counted words, shortened and wrapped text.
#
#   require "road/text"
#
#   Road::Text.time_ago(post.created_at)          # => "3 hours ago"
#   Road::Text.pluralize(2, "person", "people")   # => "2 people"
#   Road::Text.truncate("A long title", 7)        # => "A long…"
#   Road::Text.word_wrap("one two three", 7)      # => "one two\nthree"
#
# The results are plain text: a view escapes them like any other.
require_relative "i18n"

class Road
  module Text
    SECONDS = { "year" => 31_536_000, "month" => 2_592_000, "day" => 86_400, "hour" => 3600, "minute" => 60 }.freeze

    # Per language: what to say within a minute, about the past and the future, and each unit by plural category.
    NOW = { "en" => "just now", "ja" => "たった今", "uk" => "щойно" }.freeze
    PAST = { "en" => "%s ago", "ja" => "%s前", "uk" => "%s тому" }.freeze
    FUTURE = { "en" => "in %s", "ja" => "%s後", "uk" => "через %s" }.freeze
    UNITS = {
      "en one" => { "year" => " year", "month" => " month", "day" => " day", "hour" => " hour", "minute" => " minute" },
      "en other" => { "year" => " years", "month" => " months", "day" => " days", "hour" => " hours", "minute" => " minutes" },
      "ja other" => { "year" => "年", "month" => "か月", "day" => "日", "hour" => "時間", "minute" => "分" },
      "uk one" => { "year" => " рік", "month" => " місяць", "day" => " день", "hour" => " годину", "minute" => " хвилину" },
      "uk few" => { "year" => " роки", "month" => " місяці", "day" => " дні", "hour" => " години", "minute" => " хвилини" },
      "uk many" => { "year" => " років", "month" => " місяців", "day" => " днів", "hour" => " годин", "minute" => " хвилин" }
    }.freeze

    # How long ago time was, or how soon it comes, in whole units: a month is 30 days and a year 365.
    # Speaks English, Japanese and Ukrainian; any other locale gets English.
    def self.time_ago(time, now: Time.now, locale: "en")
      language = locale.to_s.downcase.split(/[-_]/, 2).first.to_s
      language = "en" unless NOW.key?(language)
      seconds = now.to_i - time.to_i
      count, unit = whole_units(seconds.abs)
      return NOW.fetch(language) if count == 0

      words = "#{count}#{UNITS.fetch("#{language} #{I18n.plural_category(language, count)}").fetch(unit)}"
      (seconds < 0 ? FUTURE : PAST).fetch(language).sub("%s", words)
    end

    # The count with the word that fits it, in English. For other languages, use translations (road/i18n).
    def self.pluralize(count, one, many) = "#{count} #{count == 1 ? one : many}"

    # At most length characters, the ending included.
    def self.truncate(text, length, ending: "…")
      return text if text.length <= length
      return ending[0, length].to_s if length <= ending.length

      "#{text[0, length - ending.length].to_s.rstrip}#{ending}"
    end

    # Lines of at most width characters, broken at spaces. A longer word is cut.
    def self.word_wrap(text, width)
      raise ArgumentError, "width must be 1 or more" if width < 1

      text.split("\n", -1).map { |line| wrap_line(line, width) }.join("\n")
    end

    def self.whole_units(seconds)
      SECONDS.each do |unit, size|
        next if seconds < size

        count = seconds / size
        return [unit == "month" && count > 11 ? 11 : count, unit]
      end
      [0, "minute"]
    end
    private_class_method :whole_units

    def self.wrap_line(line, width)
      lines = [""]
      line.split.flat_map { |word| word.scan(/.{1,#{width}}/) }.each do |piece|
        longer = lines.last.empty? ? piece : "#{lines.last} #{piece}"
        longer.length <= width ? lines[-1] = longer : lines << piece
      end
      lines.join("\n")
    end
    private_class_method :wrap_line
  end
end

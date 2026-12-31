# docs/time-and-text.md: one time zone without a zone database (its code), and road/text.
require_relative "../../lib/road/text"

# US Central time, by the daylight saving rule in force since 2007.
module CentralTime
  # A UTC Time whose fields read as Central time, to format.
  def self.local(time) = Time.at(time.to_i + offset(time)).utc

  def self.offset(time) = summer?(time) ? -5 * 3600 : -6 * 3600

  # From 2:00 on the second Sunday of March to 2:00 on the first Sunday of November.
  def self.summer?(time)
    seconds = time.to_i
    year = Time.at(seconds).utc.year
    seconds >= Time.utc(year, 3, first_sunday(year, 3) + 7, 8).to_i && seconds < Time.utc(year, 11, first_sunday(year, 11), 7).to_i
  end

  def self.first_sunday(year, month) = 1 + ((7 - Time.utc(year, month, 1).wday) % 7)

  def self.format(time, pattern) = local(time).strftime(pattern)

  # The start of a local day as a UTC Time, for queries such as "posted today".
  def self.midnight(year, month, day)
    guess = Time.utc(year, month, day).to_i
    near = Time.at(guess - offset(Time.at(guess)))
    Time.at(guess - offset(near)).utc
  end
end

def central(label, time) = puts("#{label}: #{CentralTime.format(time, "%Y-%m-%d %H:%M:%S")} #{CentralTime.summer?(time)}")

central "winter", Time.utc(2026, 1, 15, 12)
central "summer", Time.utc(2026, 7, 15, 12)
central "last winter second", Time.utc(2026, 3, 8, 7, 59, 59)
central "first summer second", Time.utc(2026, 3, 8, 8)
central "last summer second", Time.utc(2026, 11, 1, 6, 59, 59)
central "first winter second", Time.utc(2026, 11, 1, 7)
central "new year in UTC only", Time.utc(2027, 1, 1, 3)
central "months that start on a Sunday", Time.utc(2009, 3, 8, 8)
[[2026, 1, 1], [2026, 3, 8], [2026, 3, 9], [2026, 7, 1], [2026, 11, 1], [2026, 11, 2]].each do |year, month, day|
  midnight = CentralTime.midnight(year, month, day)
  puts "midnight #{midnight.strftime("%Y-%m-%dT%H:%MZ")} reads #{CentralTime.format(midnight, "%Y-%m-%d %H:%M")}"
end

[0, 1, 2, 21].each { |n| puts Road::Text.pluralize(n, "person", "people") }

p Road::Text.truncate("short", 5)
p Road::Text.truncate("shorter", 5)
p Road::Text.truncate("one two three", 5)
p Road::Text.truncate("日本語の長い文章", 5)
p Road::Text.truncate("Привіт, світе", 7, ending: "...")
p Road::Text.truncate("abcdef", 0)

p Road::Text.word_wrap("aaa bbb ccc\n\nddd", 7)
p Road::Text.word_wrap("exactly ten", 7)
p Road::Text.word_wrap("a unbreakable word", 5)
p Road::Text.word_wrap("unbreakable", 5)
p Road::Text.word_wrap("", 5)
p Road::Text.word_wrap("ends with a break\n", 40)
p Road::Text.word_wrap("日本 語の 文章", 5)
begin
  Road::Text.word_wrap("a", 0)
rescue ArgumentError => e
  puts e.message
end

NOW = Time.utc(2026, 7, 1, 12)
LOCALES = %w[en ja uk].freeze
minute = 60
hour = 60 * minute
day = 24 * hour
[0, 59, 60, 119, 2 * minute, hour - 1, hour, 5 * hour, day - 1, day, 21 * day, 30 * day - 1, 30 * day,
 364 * day, 365 * day, 730 * day].each do |seconds|
  words = LOCALES.map { |locale| Road::Text.time_ago(Time.at(NOW.to_i - seconds), now: NOW, locale:) }
  puts "#{seconds}: #{words.join(" | ")}"
end
LOCALES.each { |locale| puts Road::Text.time_ago(Time.at(NOW.to_i + (3 * hour)), now: NOW, locale:) }
puts Road::Text.time_ago(Time.at(NOW.to_i + 59), now: NOW)
["uk-UA", "JA_jp", "fr", ""].each { |locale| puts Road::Text.time_ago(Time.at(NOW.to_i - day), now: NOW, locale:) }
puts Road::Text.time_ago(Time.now)

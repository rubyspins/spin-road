# The code of docs/time-and-text.md: one time zone without a zone database.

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

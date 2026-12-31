# Time zones and text

Rails has `config.time_zone`, `time_ago_in_words`, `truncate`, `pluralize` and `word_wrap`. Road has none of them built
in. This guide shows what to use instead, with code you can copy. It gives the same answers on Ruby and in a native program.

## Time zones

Keep every time in UTC. Then choose who turns it into local time.

### Let the browser do it

This suits most pages: each reader sees their own time, and the server needs no time zone at all. Write the UTC time in a
`<time>` tag:

```erb
<time datetime="<%= post.created_at.utc.strftime("%Y-%m-%dT%H:%M:%SZ") %>"><%= post.created_at.utc.strftime("%Y-%m-%d %H:%M UTC") %></time>
```

and let a few lines of JavaScript rewrite it:

```js
const format = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" })
for (const time of document.querySelectorAll("time[datetime]")) time.textContent = format.format(new Date(time.dateTime))
```

Without JavaScript, people still see the time in UTC.

### One zone on the server

Email, feeds, exports and "posted today" have no browser to help. If your app lives in one zone, write down that zone's rule.
This is US Central time:

```ruby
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
```

`CentralTime.format(post.created_at, "%b %-d, %H:%M")` shows a time, and `CentralTime.midnight(2026, 7, 1)` is where that day
starts, to compare with the times in your database.

For another US zone, change the two offsets and the two UTC hours, `8` and `7`. The European Union changes its clocks at 1:00 UTC on
the last Sundays of March and October. Japan has no daylight saving, so its offset is always `9 * 3600`.

The rule is only as good as the law behind it: this one is right from 2007 on, and a new law means a new release of your app.

### A zone for each person

Prefer the browser here too. Road has no list of time zones, so a server that must send email in every reader's zone
needs a rule for each of them.

### "3 hours ago"

Add [spin-span](https://github.com/rubyspins/spin-span) 0.2 or later to your Gemfile:

```ruby
require "spin_span"

"#{SpinSpan.between(post.created_at, Time.now).in_words} ago" # => "3 hours ago"
```

It counts whole units, so its wording is simpler than Rails' "about 3 hours". On a page you cache, show the date instead,
because "3 hours ago" goes stale. To translate it, use the span's `count` and `unit`.

## Text

Copy the methods you need:

```ruby
module TextHelpers
  def self.pluralize(count, one, many) = "#{count} #{count == 1 ? one : many}"

  # At most length characters, the ending included.
  def self.truncate(text, length, ending: "…")
    return text if text.length <= length

    return ending[0, length] if length <= ending.length

    "#{text[0, length - ending.length].rstrip}#{ending}"
  end

  # Lines of at most width characters, broken at spaces. A longer word is cut.
  def self.word_wrap(text, width) = text.split("\n", -1).map { |line| wrap_line(line, width) }.join("\n")

  def self.wrap_line(line, width)
    lines = [""]
    line.split.flat_map { |word| word.scan(/.{1,#{width}}/) }.each do |piece|
      longer = lines.last.empty? ? piece : "#{lines.last} #{piece}"
      longer.length <= width ? lines[-1] = longer : lines << piece
    end
    lines.join("\n")
  end
end
```

- `truncate` counts characters, not bytes, so it is safe for Japanese or Ukrainian. Escape the result like any
  other text.
- `word_wrap` is for plain-text email. In HTML, let CSS wrap the lines.
- `pluralize` takes both words because it knows no grammar. For more than one language, use
  [translations](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views), which pick the right plural form for English, Japanese and Ukrainian.

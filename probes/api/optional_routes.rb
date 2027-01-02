# Parity probe for road/optional_routes: optional segments, nested optionals, static
# (.json) and dynamic (.:format) extensions, typed :id(int)(.:format), mounting, and
# hostile/invalid patterns and paths.
require_relative "../../lib/road"
require_relative "../../lib/road/optional_routes"
require_relative "../../lib/road/testing"

class SubOptionalApp < Road
  get "/items(.:format)" do |format|
    text "sub format=#{format.inspect}"
  end
end

class LogApp < Road
  get "/log(/:year(int))(/by/:name)" do |*values|
    text "#{values.inspect} year=#{params["year"].inspect} name=#{params["name"].inspect}"
  end
end

class OptionalApp < Road
  get "/posts(.:format)" do |format|
    if format == "json"
      json({ posts: [1, 2] })
    else
      text "posts fmt=#{format.inspect} p=#{params["format"].inspect}"
    end
  end

  get "/posts/:id(int)(.:format)" do |id, format|
    text "post id=#{id}(#{id.class}) fmt=#{format.inspect}"
  end

  get "/feed(.json)" do
    text "feed path=#{path}"
  end

  get "/archive(/:year(int)(/:month(int)))(.:format)" do |year, month, format|
    text "archive y=#{year.inspect} m=#{month.inspect} fmt=#{format.inspect}"
  end

  get "/docs/:slug(.:format)" do |slug, format|
    text "doc slug=#{slug} fmt=#{format.inspect}"
  end

  mount "/v1", SubOptionalApp
  mount "/shops/:shop_id(int)/:area", LogApp
end

client = Road::Testing::Client.new(OptionalApp)

[
  "/shops/3/north/log",
  "/shops/3/north/log/2026",
  "/shops/3/north/log/by/ada",
  "/shops/3/north/log/2026/by/ada",
  "/posts",
  "/posts.json",
  "/posts.xml",
  "/posts.",
  "/.json",
  "/posts/42",
  "/posts/42.json",
  "/posts/abc.json",
  "/feed",
  "/feed.json",
  "/feed.xml",
  "/archive",
  "/archive.json",
  "/archive/2026",
  "/archive/2026.json",
  "/archive/2026/12",
  "/archive/2026/12.json",
  "/archive/nope",
  "/docs/hello",
  "/docs/hello.md",
  "/docs/a.b.json",
  "/docs/hello.json%2F..",
  "/v1/items",
  "/v1/items.json"
].each do |url|
  res = client.get(url)
  puts "#{url}: #{res.status} #{res.body}"
end

# Invalid patterns rejected at boot
[
  ["unclosed", "/posts(.:format"],
  ["extra close", "/posts.:format)"],
  ["empty group", "/posts()"],
  ["too many groups", "/a(/:b)(/:c)(/:d)(/:e)(/:f)(/:g)(/:h)"]
].each do |label, pat|
  Road::OptionalRoutes.expand(pat)
  puts "bad #{label}: UNEXPECTED PASS"
rescue ArgumentError => e
  puts "bad #{label}: #{e.message}"
end

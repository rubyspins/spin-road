# Parity probe for road/paths: generated path helper methods (no runtime define_method),
# Road.query_component encoding on path segments, splats, and queries, hostile input
# safety, route round-trips, and generator conflict checks.
require_relative "../../lib/road"
require_relative "../../lib/road/paths"
require_relative "../../lib/road/optional_routes"
require_relative "../../lib/road/testing"

class PathsApp < Road
  get "/workshops", as: :workshops do
    text "list q=#{query["q"]} page=#{query["page"]}"
  end

  post "/workshops", as: :workshops do
    text "create"
  end

  on "/workshops" do
    get "/:id(int)", as: :workshop do |id|
      text "show #{id}"
    end

    get "/:id(int)/edit", as: :edit_workshop do |id|
      text "edit #{id}"
    end
  end

  get "/tags/:slug", as: :tag do |slug|
    text "tag #{slug}"
  end

  get "/files/*path", as: :file do |path|
    text "file #{path}"
  end

  get "/posts/:id(int)(.:format)", as: :post do |id, format|
    text "post #{id} fmt=#{format.inspect}"
  end

  get "/archive(/:year(int)(/:month(int)))(.:format)", as: :archive do |year, month, format|
    text "archive y=#{year.inspect} m=#{month.inspect} fmt=#{format.inspect}"
  end
end

# Generated output shape (matches what `road paths` emits; compiles natively with Spinel).
module Paths
  # /archive(/:year(int)(/:month(int)))(.:format)
  def self.archive_path(year = nil, month = nil, format = nil, query = nil)
    __path = "/archive#{year.nil? ? "" : "/#{Road::PathHelpers.segment(year)}#{month.nil? ? "" : "/#{Road::PathHelpers.segment(month)}"}"}#{format.nil? ? "" : ".#{Road::PathHelpers.segment(format)}"}"
    query ? Road::PathHelpers.with_query(__path, query) : __path
  end

  # /workshops/:id(int)/edit
  def self.edit_workshop_path(id, query = nil)
    __path = "/workshops/#{Road::PathHelpers.segment(id)}/edit"
    query ? Road::PathHelpers.with_query(__path, query) : __path
  end

  # /files/*path
  def self.file_path(path, query = nil)
    __path = "/files/#{Road::PathHelpers.splat(path)}"
    query ? Road::PathHelpers.with_query(__path, query) : __path
  end

  # /posts/:id(int)(.:format)
  def self.post_path(id, format = nil, query = nil)
    __path = "/posts/#{Road::PathHelpers.segment(id)}#{format.nil? ? "" : ".#{Road::PathHelpers.segment(format)}"}"
    query ? Road::PathHelpers.with_query(__path, query) : __path
  end

  # /tags/:slug
  def self.tag_path(slug, query = nil)
    __path = "/tags/#{Road::PathHelpers.segment(slug)}"
    query ? Road::PathHelpers.with_query(__path, query) : __path
  end

  # /workshops/:id(int)
  def self.workshop_path(id, query = nil)
    __path = "/workshops/#{Road::PathHelpers.segment(id)}"
    query ? Road::PathHelpers.with_query(__path, query) : __path
  end

  # /workshops
  def self.workshops_path(query = nil)
    __path = "/workshops"
    query ? Road::PathHelpers.with_query(__path, query) : __path
  end
end

module PathViews
  def self.workshop_link(id)
    "<a href=\"#{Road.h(Paths.workshop_path(id))}\">#{id}</a>"
  end
end

class MountedPathsRoutes < Road
  get "/jump/:id(int)" do |id|
    text "mounted=#{Paths.workshop_path(id)} rooted=#{::Paths.edit_workshop_path(id)}"
  end
end

class UnqualifiedPathsApp < Road
  before "/checked" do
    set_header "x-before-path", Paths.workshops_path
  end

  get "/checked/:id(int)" do |id|
    text "route=#{Paths.workshop_path(id)} rooted=#{::Paths.workshop_path(id)} view=#{PathViews.workshop_link(id)}"
  end

  mount "/sub", MountedPathsRoutes
end

puts "=== generated ==="
puts Road::PathHelpers.generate(PathsApp.router, "Paths")
puts "=== calls ==="
puts "workshops: #{Paths.workshops_path}"
puts "workshops query: #{Paths.workshops_path("q" => "a+b &雪", "page" => 2, "empty" => nil)}"
puts "workshop: #{Paths.workshop_path(42)}"
puts "edit: #{Paths.edit_workshop_path(42)}"
puts "tag hostile: #{Paths.tag_path("../admin?x=1#frag")}"
puts "file splat: #{Paths.file_path("docs/a b/c+d.txt")}"

# Round-trip generated URLs through the router
client = Road::Testing::Client.new(PathsApp)
[
  Paths.workshops_path("q" => "a+b &雪", "page" => 2),
  Paths.workshop_path(42),
  Paths.edit_workshop_path(42),
  Paths.tag_path("a+b &雪"),
  Paths.file_path("docs/a b/c+d.txt"),
  Paths.post_path(42),
  Paths.post_path(42, "json"),
  Paths.archive_path,
  Paths.archive_path(2026),
  Paths.archive_path(2026, 12, "json")
].each do |url|
  res = client.get(url)
  puts "round-trip #{url}: #{res.status} #{res.body}"
end

# Plain `Paths` and `::Paths` inside a Road subclass: route block, before filter, mounted class, and view
puts "=== unqualified Paths ==="
uclient = Road::Testing::Client.new(UnqualifiedPathsApp)
ures = uclient.get("/checked/42")
puts "checked: #{ures.status} header=#{ures.header("x-before-path")} #{ures.body}"
mres = uclient.get("/sub/jump/42")
puts "mounted: #{mres.status} #{mres.body}"

# Refusals on empty/nil segments and conflicting names
[
  ["empty segment", -> { Road::PathHelpers.segment("") }],
  ["nil segment", -> { Road::PathHelpers.segment(nil) }],
  ["empty splat part", -> { Road::PathHelpers.splat("a//b") }],
  ["bad module", -> { Road::PathHelpers.generate(PathsApp.router, "bad") }]
].each do |label, fn|
  begin
    fn.call
    puts "#{label}: UNEXPECTED PASS"
  rescue ArgumentError => e
    puts "#{label}: #{e.message}"
  end
end

class ClashApp < Road
  get "/a", as: :dup do text "a" end
  get "/b", as: :dup do text "b" end
end

begin
  Road::PathHelpers.generate(ClashApp.router)
rescue ArgumentError => e
  puts "clash: #{e.message}"
end

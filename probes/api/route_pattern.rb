# frozen_string_literal: true

# req.route_pattern: the matched route as the app wrote it, nil without one.
require_relative "../../lib/road"
require_relative "../../lib/road/optional_routes"
require_relative "support"

class PatternApp < Road
  before "/filtered" do
    halt 403, req.route_pattern.to_s
  end

  get("/") { text req.route_pattern }
  get("/posts/:id(int)") { |_id| text req.route_pattern }
  get("/filtered/:name") { |_name| text "never" }
  get("/files/*rest") { |_rest| text req.route_pattern }
  get("/feed(.:format)") { |_format| text req.route_pattern }
  on "/admin" do
    get("/users/:id") { |_id| raise ArgumentError, "boom" }
  end
  error { |_e| text "error #{req.route_pattern}" }
  not_found { text "none #{req.route_pattern.inspect}" }
end

["/", "/posts/7", "/filtered/token", "/files/a/b", "/feed", "/feed.xml", "/admin/users/9", "/nope", "/posts/x"].each do |path|
  show PatternApp, path, "GET", path
end
show PatternApp, "head", "HEAD", "/posts/7"
show PatternApp, "wrong method", "DELETE", "/posts/7"

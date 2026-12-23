# content_security_policy: keywords, Strings, order and refusals, natively and through Rack.
require_relative "../../lib/road"

HASHES = "'sha256-3s7gQWfXoZ5Wl0LiVsVwPRvUX1nU7R8mFfGqkq0bC0E=' 'sha256-b1Uo+/pZ0m1v0sJ8yQ4hV0m5iI2rJH6c3sW1xQ7dT8k='"
# What an app wrote by hand (Campfire's policy), to be produced byte for byte.
WRITTEN = "default-src 'self'; script-src 'self' #{HASHES}; style-src 'self' 'unsafe-inline'; " \
          "img-src 'self' data: blob: https:; media-src 'self' blob:; connect-src 'self'; frame-ancestors 'none'; " \
          "base-uri 'none'; form-action 'self'"

class PolicyApp < Road
  content_security_policy default_src: :self, script_src: [:self, HASHES], style_src: [:self, :unsafe_inline],
                          img_src: [:self, "data:", "blob:", "https:"], media_src: [:self, "blob:"], connect_src: :self,
                          frame_ancestors: :none, base_uri: :none, form_action: :self

  get "/" do
    text "home"
  end

  get "/embed" do
    set_header "content-security-policy", "frame-ancestors *"
    text "embeddable"
  end

  get "/boom" do
    raise ArgumentError, "boom"
  end
end

class SmallApp < Road
  default_headers "x-frame-options" => "DENY"
  content_security_policy default_src: :none
  content_security_policy img_src: "https://img.example.com/a_b", upgrade_insecure_requests: [], script_src: [:strict_dynamic, "'nonce-a_b'"]
end

def policy(app, path)
  raw = app.serve("GET", path, "", "", "", +"")
  line = raw.split("\r\n").find { |text| text.start_with?("content-security-policy: ") }
  line.to_s.delete_prefix("content-security-policy: ")
end

puts policy(PolicyApp, "/")
puts "as written: #{policy(PolicyApp, "/") == WRITTEN}"
puts "404: #{policy(PolicyApp, "/missing") == WRITTEN}"
puts "500: #{policy(PolicyApp, "/boom") == WRITTEN}"
puts "route: #{policy(PolicyApp, "/embed")}"
_status, headers, _parts = PolicyApp.call({"REQUEST_METHOD" => "GET", "PATH_INFO" => "/", "QUERY_STRING" => ""})
puts "rack: #{headers["content-security-policy"] == WRITTEN}"
puts "replaced: #{policy(SmallApp, "/")}"
puts "x-frame-options kept: #{SmallApp.serve("GET", "/", "", "", "", +"").include?("x-frame-options: DENY\r\n")}"

["https://a.example; script-src *", "a\r\nset-cookie: x=1", "a\nb", "a\rb"].each do |value|
  begin
    SmallApp.content_security_policy(img_src: [:self, value])
    puts "accepted #{value.inspect}"
  rescue ArgumentError => e
    puts "refused: #{e.message}"
  end
end
puts "unchanged: #{policy(SmallApp, "/")}"

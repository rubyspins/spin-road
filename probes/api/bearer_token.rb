# bearer_token: the Authorization header's Bearer token, or nil, natively and through Rack.
require_relative "../../lib/road"
require_relative "../../lib/road/jwt"
require_relative "support"

class BearerApp < Road
  SECRET = "a-shared-secret-of-32-bytes-or-so"

  get "/token" do
    token = bearer_token
    text token.nil? ? "nil" : "[#{token}]"
  end

  get "/me" do
    token = bearer_token or halt 401, { error: "missing token" }
    begin
      claims = Road::JWT.decode(token, SECRET, now: 0)
    rescue Road::JWT::Error
      halt 401, { error: "bad token" }
    end
    { sub: claims["sub"] }
  end
end

show BearerApp, "missing", "GET", "/token"
["Bearer a.b-c_d", "bearer abc", "BEARER   abc  ", "Bearer abc=", "Bearer", "Bearer ", "Bearerabc", "Bearer a b",
 "Basic YTpi", "Basic Bearer abc", ""].each do |value|
  show BearerApp, value.inspect, "GET", "/token", "Host: x\r\nAuthorization: #{value}"
  _status, _headers, parts = BearerApp.call({ "REQUEST_METHOD" => "GET", "PATH_INFO" => "/token", "QUERY_STRING" => "",
                                             "HTTP_AUTHORIZATION" => value })
  body = +""
  parts.each { |part| body << part }
  puts "rack #{value.inspect}: #{body}"
end

token = Road::JWT.encode({ "sub" => "olena" }, BearerApp::SECRET)
show BearerApp, "signed in", "GET", "/me", "Authorization: Bearer #{token}"
show BearerApp, "tampered", "GET", "/me", "Authorization: Bearer #{token}x"
show BearerApp, "signed out", "GET", "/me"

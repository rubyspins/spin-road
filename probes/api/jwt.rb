# Road::JWT: HS256 tokens, the same bytes and the same refusals on both runtimes.
require_relative "../../lib/road"
require_relative "../../lib/road/jwt"

SECRET = "a-shared-secret-of-32-bytes-or-so"
NOW = 1_900_000_000

# Claims as name=value pairs: Hash#inspect changed format in Ruby 3.4, and the probe must
# print the same bytes on every supported CRuby.
def check(label, token, secret = SECRET)
  claims = Road::JWT.decode(token, secret, now: NOW)
  puts "#{label}: #{claims.map { |k, v| "#{k}=#{v}" }.join(" ")}"
rescue Road::JWT::Error => e
  puts "#{label}: refused, #{e.message}"
end

def forge(header, payload)
  signed = "#{Road.base64url(header)}.#{Road.base64url(payload)}"
  "#{signed}.#{Road.base64url(Road::JWT.sign(signed, SECRET))}"
end

token = Road::JWT.encode({ "sub" => "Олена", "pid" => 7, "exp" => NOW + 60 }, SECRET)
puts token
check "valid", token
check "no exp", Road::JWT.encode({ "sub" => "a" }, SECRET)
check "other secret", token, "another-secret"
check "tampered", token.sub(".", ".x")
check "expired", Road::JWT.encode({ "exp" => NOW }, SECRET)
check "not yet", Road::JWT.encode({ "nbf" => NOW + 1 }, SECRET)
check "exp is text", Road::JWT.encode({ "exp" => "soon" }, SECRET)
check "alg none", forge("{\"alg\":\"none\"}", "{\"sub\":\"a\"}")
check "alg RS256", forge("{\"alg\":\"RS256\"}", "{\"sub\":\"a\"}")
check "not an object", forge("{\"alg\":\"HS256\"}", "[1]")
check "not json", forge("{\"alg\":\"HS256\"}", "{")
check "two parts", "a.b"
check "empty", ""
# A token ruby-jwt 3 made, as the games app does.
check "ruby-jwt", "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJvbGVuYSJ9.1M7qAJLrCv2fI4W_wLVZ8mRu-5umA2qzisAeFcpuUbE"
begin
  Road::JWT.encode({ "sub" => "a" }, "")
rescue ArgumentError => e
  puts "empty secret: #{e.message}"
end

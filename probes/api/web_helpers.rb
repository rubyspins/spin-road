# Web helpers: update (PATCH/PUT), same_origin_writes, client_ip, base_url, local_path?,
# param_values, Road::Signed and Road::UserAgent.
require_relative "../../lib/road"
require_relative "../../lib/road/signed"
require_relative "../../lib/road/testing"
require_relative "../../lib/road/user_agent"

class WebHelpersApp < Road
  same_origin_writes

  get "/info" do
    text "#{base_url} ip=#{client_ip} ids=#{param_values("user_ids[]").join(",")}"
  end

  update "/items/:id(int)" do |id|
    text "#{request_method} #{id} ids=#{param_values("user_ids[]").join(",")}"
  end
end

client = Road::Testing::Client.new(WebHelpersApp)

r1 = client.get("/info?user_ids[]=1&user_ids[]=2",
  headers: { "host" => "chat.example", "x-forwarded-proto" => "https", "x-forwarded-for" => "198.51.100.7" })
puts "info: #{r1.status} #{r1.body}"

r2 = client.request("PATCH", "/items/9", body: "user_ids[]=3&user_ids[]=4", headers: { "host" => "chat.example", "sec-fetch-site" => "same-origin" })
puts "patch: #{r2.status} #{r2.body}"

r3 = client.request("PUT", "/items/9", body: "user_ids[]=5", headers: { "host" => "chat.example", "origin" => "http://chat.example" })
puts "put: #{r3.status} #{r3.body}"

r4 = client.request("PATCH", "/items/9", headers: { "host" => "chat.example", "sec-fetch-site" => "cross-site" })
puts "cross_site_fetch: #{r4.status} #{r4.body}"

r5 = client.request("PUT", "/items/9", headers: { "host" => "chat.example", "origin" => "https://evil.example" })
puts "cross_site_origin: #{r5.status} #{r5.body}"

https = { "host" => "chat.example", "origin" => "https://chat.example" }
[
  ["other_subdomain", "PUT", { "host" => "chat.example", "sec-fetch-site" => "same-site", "origin" => "https://blog.example" }],
  ["neither_header", "PUT", { "host" => "chat.example" }],
  ["null_origin", "PUT", { "host" => "chat.example", "origin" => "null" }],
  ["https_proxy", "PUT", https.merge("x-forwarded-proto" => "https")],
  ["https_proxy_unnamed", "PUT", https],
  ["cross_site_read", "GET", { "host" => "chat.example", "sec-fetch-site" => "cross-site" }]
].each do |name, verb, headers|
  puts "#{name}: #{client.request(verb, verb == "GET" ? "/info" : "/items/9", headers:).status}"
end

class OneOriginApp < Road
  same_origin_writes subdomains: false

  post("/items") { text "saved" }
end

one_origin = Road::Testing::Client.new(OneOriginApp)
[
  ["same_origin", { "sec-fetch-site" => "same-origin" }],
  ["other_subdomain", { "sec-fetch-site" => "same-site" }],
  ["cross_site", { "sec-fetch-site" => "cross-site" }],
  ["own_origin_header", { "origin" => "http://chat.example" }],
  ["subdomain_origin_header", { "origin" => "http://blog.chat.example" }],
  ["neither_header", {}]
].each do |name, headers|
  puts "subdomains_false #{name}: #{one_origin.request("POST", "/items", headers: headers.merge("host" => "chat.example")).status}"
end

puts "local_path: #{%W[/ /rooms/1 //evil /\\evil /a\nb].map { |p| Road.local_path?(p) }.join(",")}"

signer = Road::Signed.new("test-secret-key", salt: "app.signed.v1")
tok = signer.generate("42", "avatar")
puts "signed_ok: #{signer.verify(tok, "avatar")}"
puts "signed_wrong_purpose: #{signer.verify(tok, "transfer").inspect}"
exp = signer.generate("7", "transfer", 1000)
puts "signed_before_exp: #{signer.verify(exp, "transfer", now: 999)}"
puts "signed_at_exp: #{signer.verify(exp, "transfer", now: 1000).inspect}"
puts "decode64: #{signer.decode64("aGVsbG8")}"

ua = Road::UserAgent.new("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36")
puts "ua_chrome: #{ua.label} os=#{ua.operating_system} desktop=#{ua.desktop?} chrome=#{ua.chrome?}"
ios = Road::UserAgent.new("Mozilla/5.0 (iPhone; CPU iPhone OS 17_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.2 Mobile/15E148 Safari/604.1")
puts "ua_ios: #{ios.label} os=#{ios.operating_system} ios=#{ios.ios?} safari=#{ios.safari?}"

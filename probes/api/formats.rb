# Parity probe for road/formats: Accept quality parsing, specificity, q=0 exclusion,
# Vary: Accept merging, 406 Not Acceptable, and hostile/malformed Accept headers.
require_relative "../../lib/road"
require_relative "../../lib/road/formats"
require_relative "../../lib/road/testing"

class FormatsApp < Road
  get "/items/:id(int)" do |id|
    case accepts(:html, :json)
    when :html then html "<p>item #{id}</p>"
    when :json then json({ id: })
    end
  end

  get "/vary-merge" do
    set_header "vary", "Origin"
    case accepts(:json, :text)
    when :json then json({ ok: true })
    when :text then text "ok"
    end
  end

  get "/plain" do
    text "no negotiation"
  end
end

client = Road::Testing::Client.new(FormatsApp)

[
  ["missing accept", nil],
  ["browser accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"],
  ["json preferred", "text/html;q=0.5, application/json;q=0.9"],
  ["tie keeps server order", "application/json;q=0.8, text/html;q=0.8"],
  ["wildcard", "*/*"],
  ["type wildcard", "application/*"],
  ["q=0 excludes html despite wildcard", "text/html;q=0, */*;q=0.5"],
  ["q=0 excludes all", "text/html;q=0, application/json;q=0"],
  ["only unsupported type", "image/png"],
  ["malformed header", ";;;bad, text/html;q=1.5, */bad"],
  ["valid beside malformed", "bogus;q=99, application/json;q=0.7"],
  ["extra param specificity", "text/html;level=1;q=0.9, text/html;q=0.4, application/json;q=0.6"],
  ["hostile huge header", (["image/png"] * 70 + ["application/json"]).join(", ")]
].each do |label, accept|
  hdrs = accept ? { "Accept" => accept } : {}
  res = client.request("GET", "/items/7", headers: hdrs)
  puts "#{label}: #{res.status} ct=#{res.header("content-type")} vary=#{res.header("vary")} body=#{res.body}"
end

r_merge = client.request("GET", "/vary-merge", headers: { "Accept" => "text/plain" })
puts "vary merge: #{r_merge.status} vary=#{r_merge.header("vary")} body=#{r_merge.body}"

r_plain = client.get("/plain")
puts "plain route: #{r_plain.status} vary=#{r_plain.header("vary").inspect} body=#{r_plain.body}"

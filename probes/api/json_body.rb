# json_body and its block for malformed JSON, with non-ASCII bodies, natively and through Rack.
require "stringio"
require_relative "../../lib/road"
require_relative "support"

class JSONBodyApp < Road
  post "/plain" do
    data = json_body
    name = data["name"]
    { name:, chars: name.length, encoding: name.encoding.to_s, valid: name.valid_encoding?, same: name == "Олена 雪" }
  end

  post "/halt" do
    data = json_body { halt 400, { error: "invalid JSON" } }
    { name: data["name"] }
  end

  post "/fallback" do
    data = json_body { { "name" => "nobody" } }
    { name: data["name"] }
  end

  post "/list" do
    json(json_body { [] })
  end
end

def show_rack(path, body)
  env = { "REQUEST_METHOD" => "POST", "PATH_INFO" => path, "QUERY_STRING" => "",
         "CONTENT_LENGTH" => body.bytesize.to_s, "rack.input" => StringIO.new(body.b) }
  status, headers, parts = JSONBodyApp.call(env)
  out = +""
  parts.each { |part| out << part }
  puts "rack #{path}: #{status} #{headers["content-type"]} #{out}"
end

UTF8 = "{\"name\":\"Олена 雪\"}"
[["/plain", UTF8], ["/halt", UTF8], ["/fallback", UTF8], ["/list", "[\"é\",1]"],
 ["/plain", "{\"name\":\"Олена"], ["/halt", "{\"name\":\"Олена"], ["/fallback", "{\"name\":\"Олена"], ["/list", "Олена"],
 ["/plain", ""], ["/halt", ""], ["/fallback", ""]].each do |path, body|
  show JSONBodyApp, path, "POST", path, "", body
  show_rack path, body
end
# As Road::Server's buffer holds it: bytes with no encoding of their own.
show JSONBodyApp, "binary body", "POST", "/plain", "", UTF8.b

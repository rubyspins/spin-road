# What AGENTS.md of a new app says is different from Rails and Sinatra.
require_relative "../../lib/road"
require_relative "../../lib/road/testing"

class HabitsApp < Road
  get "/string" do
    set_header "x-trace", "hello" # so that Ruby doesn't warn; probes/tools/unsent_string.rb has the warning
    "hello"
  end
  get("/text") { text "hello" }
  get("/html") { html "<p>hello</p>" }

  post "/books" do
    title = json_body["title"]
    refuse if title.nil?
    status 201
    { title: }
  end

  delete("/books/:id(int)") { |_id| status 204 }
  get("/books/:id(int)") { |id| { next: id + 1, param: params["id"] + "1" } }

  def self.refuse = halt(422, { error: "invalid" })
end

client = Road::Testing::Client.new(HabitsApp)
show = lambda do |label, res|
  puts "#{label}: #{res.status} #{res.body.inspect}"
end
json = { "content-type" => "application/json" }
show.call("a returned String", client.get("/string"))
show.call("text", client.get("/text"))
show.call("html", client.get("/html"))
show.call("status 201 and a Hash", client.request("POST", "/books", body: '{"title":"Dune"}', headers: json))
show.call("halt in a helper", client.request("POST", "/books", body: "{}", headers: json))
show.call("malformed JSON", client.request("POST", "/books", body: "{", headers: json))
show.call("status 204", client.request("DELETE", "/books/1"))
show.call("path parameters", client.get("/books/41"))

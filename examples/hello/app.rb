# Road web app. Needs db.rb (Spinoff) and an `items` table in app.sqlite3.
require "road"

class App < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  get "/items/:id(int)" do |id|
    item = DB[:items].where(id:).first
    halt 404, { error: "not_found" } unless item
    { id: item["id"], name: item["name"] }
  end
end

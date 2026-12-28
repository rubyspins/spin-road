# The benchmark scenario in Road (docs/benchmarks.md): GET /up and GET /items/:id over the same
# SQLite table, answering the same JSON bytes as the other framework apps.
require "json"
require_relative "../../../lib/road"
require_relative "../../../lib/road/sqlite"

class Items
  def initialize(path)
    @path = path
    @db = nil
    @find = nil
    @pid = 0
  end

  # One row as JSON text, or nil. Built from a Hash.
  def find_json(id)
    connection
    st = @find.reset.bind_int(1, id)
    out = nil
    if st.step
      out = JSON.generate({ "id" => st.int(0), "name" => st.text(1), "description" => st.text(2),
                           "price" => st.int(3), "status" => st.text(4) })
    end
    st.reset
    out
  end

  private

  def connection
    return @db if @db && @pid == Process.pid

    db = Road::SQLite.new(@path)
    db.exec("PRAGMA journal_mode=WAL")
    db.exec("PRAGMA busy_timeout=5000")
    @find = db.prepare("SELECT id, name, description, price, status FROM items WHERE id = ?")
    @db = db
    @pid = Process.pid
    db
  end
end

class ItemsApp < Road
  ITEMS = Items.new(ENV.fetch("DATABASE_PATH", "items.sqlite3"))

  get "/up" do
    json "{\"status\":\"ok\"}"
  end

  get "/items/:id" do |id|
    item = ITEMS.find_json(id.to_i)
    if item
      json item
    else
      status 404
      json ""
    end
  end
end

# The scenario's one data access, shared by the CRuby framework apps: a prepared
# SELECT by id over the sqlite3 gem, one connection per process, encoded with
# JSON.generate. Road's own apps use Road::SQLite (road/app.rb), which wraps the same
# gem on CRuby.
require "json"
require "sqlite3"

module BenchItems
  UP = JSON.generate({ "status" => "ok" })

  def self.find_json(id)
    connect
    row = @find.execute(id).next
    @find.reset!
    return nil unless row

    JSON.generate({ "id" => row[0], "name" => row[1], "description" => row[2], "price" => row[3], "status" => row[4] })
  end

  def self.connect
    return if @db && @pid == Process.pid

    @db = SQLite3::Database.new(ENV.fetch("DATABASE_PATH", "items.sqlite3"))
    @db.execute("PRAGMA journal_mode=WAL")
    @db.execute("PRAGMA busy_timeout=5000")
    @find = @db.prepare("SELECT id, name, description, price, status FROM items WHERE id = ?")
    @pid = Process.pid
  end
end

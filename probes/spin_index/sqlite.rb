# frozen_string_literal: true

require "road/sqlite"
require "road/sqlite_sessions"

db = Road::SQLite.new(":memory:")
begin
  db.exec("CREATE TABLE names (name TEXT NOT NULL)")
  stmt = db.prepare("INSERT INTO names (name) VALUES (?)")
  stmt.bind_text(1, "ルビー")
  stmt.step
  stmt.close
  query = db.prepare("SELECT name FROM names")
  puts query.text(0) if query.step
  query.close
ensure
  db.close
end

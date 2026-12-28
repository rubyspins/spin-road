# Road::SQLite on both runtimes: the native build calls libsqlite3 through FFI,
# CRuby wraps the sqlite3 gem. The two outputs must be identical.
#
#   ruby probes/road_sqlite.rb build/road_sqlite-ruby.db
#   build/road-road_sqlite build/road_sqlite-native.db
require_relative "../lib/road/sqlite"

path = ARGV.fetch(0, "build/road_sqlite.db")
File.delete(path) if File.exist?(path)
db = Road::SQLite.new(path)
db.exec("PRAGMA journal_mode=WAL")
db.exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL, n INTEGER NOT NULL)")

insert = db.prepare("INSERT INTO notes (title, n) VALUES (?, ?)")
db.exec("BEGIN")
["plain", "Привіт, світ", "quote ' and \"", "tab\tand\nnewline", ""].each_with_index do |title, i|
  insert.reset.bind_text(1, title).bind_int(2, (i + 1) * 1_000_000_007)
  insert.step
  puts "insert id=#{db.last_insert_id} changes=#{db.changes}"
end
db.exec("COMMIT")

select = db.prepare("SELECT id, title, n FROM notes WHERE id >= ? ORDER BY id")
select.reset.bind_int(1, 2)
while select.step
  title = select.text(1)
  puts "row #{select.int(0)} #{title.inspect} bytes=#{title.bytesize} #{title.encoding} n=#{select.int(2)}"
end

select.reset.bind_int(1, 99)
puts "past the end: #{select.step}"

count = db.prepare("SELECT count(*), sum(n) FROM notes")
count.reset
count.step
puts "count=#{count.int(0)} sum=#{count.int(1)}"

begin
  db.exec("INSERT INTO missing VALUES (1)")
rescue Road::SQLiteError => e
  puts "exec error: #{e.message}"
end
begin
  db.prepare("SELEC nothing")
rescue Road::SQLiteError => e
  puts "prepare error: #{e.message}"
end
dup = db.prepare("INSERT INTO notes (id, title, n) VALUES (?, ?, ?)")
begin
  dup.reset.bind_int(1, 1).bind_text(2, "again").bind_int(3, 0)
  dup.step
rescue Road::SQLiteError => e
  puts "step error: #{e.message}"
end

# A statement stepped to a row and left there keeps its read snapshot open. Once another
# connection commits, a write on this connection fails with "database is locked"
# (SQLITE_BUSY_SNAPSHOT) whatever the busy timeout, and the WAL cannot be checkpointed.
# Resetting the statement after reading releases the snapshot.
other = Road::SQLite.new(path)
other.exec("PRAGMA busy_timeout=100")
peek = other.prepare("SELECT title FROM notes WHERE id = ?")
write = other.prepare("INSERT INTO notes (title, n) VALUES (?, 0)")
[false, true].each do |release|
  peek.reset.bind_int(1, 1)
  peek.step
  peek.reset if release
  insert.reset.bind_text(1, "from db").bind_int(2, 0)
  insert.step
  begin
    write.reset.bind_text(1, "from other")
    write.step
    puts "write after #{release ? "a reset" : "an open"} read: ok"
  rescue Road::SQLiteError => e
    puts "write after #{release ? "a reset" : "an open"} read: #{e.message}"
  end
end
[peek, write].each(&:close)
other.close

[insert, select, count, dup].each(&:close)
db.close
puts "closed"

# Rows of unknown shape: column names and types, floats and NULLs, bound and read back.
db = Road::SQLite.new(path)
db.exec("CREATE TABLE mixed (i INTEGER, f REAL, t TEXT, n TEXT)")
put = db.prepare("INSERT INTO mixed VALUES (?, ?, ?, ?)")
put.reset.bind_int(1, -7).bind_float(2, 2.5).bind_text(3, "ü").bind_null(4)
put.step
put.reset.bind_null(1).bind_float(2, -0.125).bind_null(3).bind_text(4, "x")
put.step
names = { Road::SQLite::INTEGER => "INTEGER", Road::SQLite::FLOAT => "FLOAT", Road::SQLite::TEXT => "TEXT",
         Road::SQLite::BLOB => "BLOB", Road::SQLite::NULL => "NULL" }
scan = db.prepare("SELECT i, f, t, n, i * 2 AS twice FROM mixed ORDER BY rowid")
scan.reset
while scan.step
  cells = (0...scan.column_count).map do |c|
    type = scan.column_type(c)
    value = case type
            when Road::SQLite::INTEGER then scan.int(c).to_s
            when Road::SQLite::FLOAT then scan.float(c).to_s
            when Road::SQLite::NULL then "nil"
            else scan.text(c).inspect
            end
    "#{scan.column_name(c)}:#{names[type]}=#{value}"
  end
  puts "mixed #{cells.join(" ")}"
end
[put, scan].each(&:close)
db.close

# Road::SQLiteVersion changes after another connection commits, and only then.
watch = Road::SQLiteVersion.new(path)
writer = Road::SQLite.new(path)
first = watch.version
same = watch.version
writer.exec("INSERT INTO notes (title, n) VALUES ('version', 1)")
after_write = watch.version
read = writer.prepare("SELECT count(*) FROM notes")
read.step
read.reset
read.close
after_read = watch.version
writer.exec("BEGIN")
writer.exec("UPDATE notes SET n = n + 1")
writer.exec("ROLLBACK")
after_rollback = watch.version
puts "data version: same=#{same == first} write=#{after_write != first} read=#{after_read == after_write} rollback=#{after_rollback == after_write}"
writer.close

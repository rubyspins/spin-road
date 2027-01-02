# CRuby-only probe: what road verify says about SQL text. Each line of UNSAFE is found, with
# its line and value. None of SAFE is.
require "tmpdir"
require_relative "../../lib/road/sql_text"

UNSAFE = <<~'RUBY'.freeze
  db.fetch_all("SELECT * FROM users WHERE name = '#{params["name"]}'")
  Item.where("name = '#{name}'")
  Item.where(Spinoff.lit("name = '" + name + "'"))
  Item.having("count(*) > #{Current.limit.most}")
  db.single_value("SELECT #{@column} FROM items", [])
  db.run("DELETE FROM items WHERE name = '#{name}'")
  db.write("DELETE FROM items WHERE name = ?" + more, [name])
  db.each_row("SELECT 1 WHERE #{Item.first.name}", []) { |row| row }
  sql = "SELECT * FROM items WHERE id = #{id}"; db.fetch_all(sql)
  sql = "SELECT 1"; sql += " WHERE name = '#{name}'"; db.fetch_all(sql)
  part = name.strip; db.fetch_all("SELECT #{part}")
  order = "name"; order = params["order"]; db.fetch_all("SELECT 1 ORDER BY #{order}")
  names.each { |one| db.run("DROP TABLE #{one}") }
  Item.all.each { |one| db.run("DROP TABLE #{one}") }
  Item.where("a = #{COLUMNS.join(name)}")
  Item.where("a IN (#{names.map { |one| "'#{one}'" }.join(",")})")
  Item.where("#{if admin then "a" else name end} = 1")
  name = "x" if admin; db.fetch_all("SELECT #{name}")
  sql = +"SELECT 1"; sql << " WHERE a = " << name; db.fetch_all(sql)
  sql = String.new; sql << "DELETE FROM items WHERE a = '#{name}'"; db.run(sql)
  db.fetch_all(format("SELECT '%s'", name))
  db.fetch_all("SELECT '%s'" % name)
  db.fetch_all("SELECT '#{name}'".strip)
  db.fetch_all(name + " = 1")
  parts = []; parts << "a = '#{name}'"; db.fetch_all("SELECT 1 WHERE #{parts.join(" AND ")}")
  parts = ["SELECT 1"]; parts.push(name); db.fetch_all(parts.join(" "))
  sql = "#{name} > 1"; Item.where(sql)
  db.fetch_all("SELECT #{ORDERS.fetch(name) { |key| key }}")
  db.fetch_all("SELECT #{ORDERS.fetch(name, name)}")
  db.fetch_all("SELECT #{name.quote}")
  db.fetch_all("SELECT #{names.map(&:quote).join(",")}")
  one = ->(key) { db.fetch_all("SELECT #{key}") }
  COLUMNS.each { |one| db.run("DROP TABLE a") }; names.each { |one| db.run("DROP TABLE #{one}") }
  sql = admin ? "SELECT '#{name}'" : "SELECT 1"; db.fetch_all(sql)
  COLUMNS.each { |key| names.each { |one| db.run("DROP TABLE #{key}#{one}") } }
  sql, more = names; db.fetch_all("SELECT #{sql}")
  db.fetch_all(params["a"] + " = 1")
  sql = +"SELECT x"; sql.sub!("x", name); db.fetch_all(sql)
  sql = +"SELECT x"; sql.gsub!("x") { name }; db.fetch_all(sql)
  sql = +"SELECT 1"; other = sql; other << name; db.fetch_all(sql)
  sql = +"SELECT 1"; (sql) << name; db.fetch_all(sql)
  parts = [+"SELECT 1"]; parts.last << name; db.fetch_all(parts.join(" "))
  sql = +"SELECT 1"; sql.tap { |text| text << name }; db.fetch_all(sql)
  db.fetch_all("SELECT 1".dup.tap { |text| text << name })
  note = "# sql: allow nothing"; db.fetch_all("SELECT #{name}")
RUBY

SAFE = <<~'RUBY'.freeze
  db.fetch_all("SELECT * FROM users WHERE name = ?", [params["name"]])
  Item.where("name = ?", name)
  Item.where(name)
  Item.where(name: "a #{name}")
  text "SELECT #{name}"
  Process.run("convert #{name}")
  file.write("hello #{name}")
  db.fetch_all("SELECT #{COLUMNS} FROM #{Item::TABLE}")
  db.fetch_all("SELECT #{COLUMNS.join(", ")} FROM items")
  db.run("INSERT INTO versions VALUES #{VERSIONS.map { |v| "('#{v}')" }.join(", ")}")
  Schema::COLUMNS.each { |column, type| db.run("ALTER TABLE users ADD #{column} #{type}") }
  db.fetch_all("SELECT * FROM items ORDER BY #{ORDERS.fetch(params["sort"])}")
  db.fetch_all("SELECT * FROM items ORDER BY #{ORDERS[params["sort"]] || "name"}")
  db.fetch_all("SELECT * FROM items WHERE id IN (#{ids.map { "?" }.join(", ")})", ids)
  db.fetch_all("SELECT * FROM items WHERE id IN (#{(["?"] * ids.size).join(", ")})", ids)
  db.fetch_all("SELECT * FROM items WHERE id IN (#{ids.map(&:to_i).join(", ")})")
  db.fetch_all("SELECT * FROM items LIMIT #{params["limit"].to_i}")
  db.fetch_all("SELECT #{Spinoff.quote(name)} FROM items")
  order = desc ? "DESC" : "ASC"; db.fetch_all("SELECT * FROM items ORDER BY name #{order}")
  sql = "SELECT 1"; sql += " WHERE name = ?"; db.fetch_all(sql, [name])
  sql = +"SELECT 1"; sql << " WHERE name = ?" if admin; db.fetch_all(sql, [name])
  parts = ["a = ?"]; parts << "b = ?" if admin; db.fetch_all("SELECT 1 WHERE #{parts.join(" AND ")}", [id, name])
  COLUMNS.all? { |one| names.include?(one) } || COLUMNS.each { |one| db.run("DROP TRIGGER #{one}") }
  more += " LIMIT 10"; db.fetch_all(more)
  Item.where(Spinoff[:name] + "x")
  Item.where(SQL[:name] + "x")
  sql = +"SELECT x"; sql.sub!("x", "y"); sql.strip!; db.fetch_all(sql)
  items = db[:items]; items.insert(name: "a #{name}"); items.where(name).all
  db.fetch_all(format("SELECT * FROM %s", TABLE))
  db.fetch_all("SELECT #{name}") # sql: allow the name is one of our tables
RUBY

def lines(source) = source.lines(chomp: true).map { |line| "def one(name, id, ids, names, params, more, admin, desc)\n#{line}\nend\n" }

UNSAFE.lines(chomp: true).zip(lines(UNSAFE)) do |line, method|
  found = Road::SqlText.read("app.rb", method)
  puts "#{found.empty? ? "MISSED" : found.map { |f| "#{f.call}: #{f.value}" }.join("; ")}   <- #{line}"
end
wrong = SAFE.lines(chomp: true).zip(lines(SAFE)).reject { |_, method| Road::SqlText.read("app.rb", method).empty? }
puts "safe: #{wrong.empty? ? "none found" : "WRONG\n#{wrong.map(&:first).join("\n")}"}"

Dir.mktmpdir do |dir|
  query = "def find(name)\n  db.fetch_all(<<~SQL)\n    SELECT * FROM items\n    WHERE name = '\#{name}'\n  SQL\nend\n"
  %w[routes/items.rb test/app_test.rb db/migrations/001_items.rb build/app.rb].each do |file|
    Dir.mkdir(File.join(dir, "db")) if file.start_with?("db")
    Dir.mkdir(File.dirname(File.join(dir, file)))
    File.write(File.join(dir, file), query)
  end
  above = "def one(name)\n  # sql: allow the name is one of our tables\n  db.fetch_all(\"SELECT \#{name}\")\nend\n"
  after = "def one(name)\n  y = 1 # sql: allow this line only\n  db.fetch_all(\"SELECT \#{name}\")\nend\n"
  chain = "def one(name)\n  Item.where(\"a = \#{name}\") # sql: allow this line only\n    .having(\"b = \#{name}\")\nend\n"
  puts "a chain, allowed in its first line: #{Road::SqlText.read("a.rb", chain).map { |found| "#{found.call} in line #{found.line}" }}"
  allowed = [above, after].map { |source| Road::SqlText.read("a.rb", source).empty? }
  puts "allowed from the line above: #{allowed[0]}, by a comment after other code: #{allowed[1]}"
  puts "an app: #{Road::SqlText.scan(dir).map { |found| "#{found.file}:#{found.line}" }.inspect}"
end

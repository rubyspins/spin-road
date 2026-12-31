# The starter's test: runs on CRuby and as a native binary, against a throwaway database.
#
#   bundle exec ruby test/app_test.rb
#   bundle exec road-build test/app_test.rb -o build/app_test && build/app_test
require_relative "../app"
require "road/testing"

$failures = 0

def check(label, actual, expected)
  ok = actual == expected
  $failures += 1 unless ok
  puts "#{ok ? "ok  " : "FAIL"} #{label}: #{actual}#{" (expected #{expected})" unless ok}"
end

path = "build/test.sqlite3" # never the app's own database, which this would delete
Dir.mkdir("build") unless Dir.exist?("build")
[path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
Inventory.path = path
latest = Spinoff.migrations.map { |m| m.version }.max
check "migrate to the latest version", Inventory.migrate, latest
check "every migration file is in db/migrations.rb", Spinoff::Migrator.missing("db/migrations").length, 0

# Text files are UTF-8 whatever the locale (app.rb sets it; LC_ALL=C in many containers).
text_path = "#{path}.txt"
File.write(text_path, "{\"name\":\"鉛筆 ünïcode\"}")
check "a UTF-8 file reads as UTF-8 text", JSON.parse(File.read(text_path))["name"], "鉛筆 ünïcode"
File.delete(text_path)

client = Road::Testing::Client.new(InventoryApp)
json = { "Content-Type" => "application/json" }
created = client.request("POST", "/items", headers: json, body: '{"name":"Pen","quantity":3}')
check "create", "#{created.status} #{created.body}", '201 {"id":1,"name":"Pen","quantity":3}'
fetched = client.get("/items/1")
check "fetch", "#{fetched.status} #{fetched.body}", '200 {"id":1,"name":"Pen","quantity":3}'
missing = client.get("/items/99")
check "missing", "#{missing.status} #{missing.body}", '404 {"error":"not_found"}'
invalid = client.request("POST", "/items", headers: json, body: '{"name":" ","quantity":-1}')
check "invalid", "#{invalid.status} #{invalid.body}",
  '422 {"error":"invalid","fields":{"name":"is required","quantity":"must be a whole number, 0 or more"}}'

puts $failures == 0 ? "all checks pass" : "#{$failures} checks failed"
exit($failures == 0 ? 0 : 1)

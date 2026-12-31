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
Desk.path = path
Desk.migrate
Desk.db[:workshops].insert(title: "Ruby ünï", seats: 1)

# The operation, with no HTTP. Late failure rolls back the booking so the seat stays available.
late = BookSeat.call(Desk.db, 1, "Ada", code: "")
check "late failure", late.failure, :confirmation_failed
check "seat stays open", Desk.db[:bookings].count, 0
check "book", BookSeat.call(Desk.db, 1, "Ada").success?, true
check "confirmed", Desk.db[:confirmations].count, 1
check "duplicate", BookSeat.call(Desk.db, 1, "Ada").failure, :duplicate
check "full", BookSeat.call(Desk.db, 1, "Bo").failure, :full
check "not found", BookSeat.call(Desk.db, 9, "Bo").failure, :not_found

client = Road::Testing::Client.new(DeskApp)
key = { "x-api-key" => Desk.key, "Content-Type" => "application/json" }
check "signed out", client.get("/api/workshops/1").status, 401
check "wrong key", client.get("/api/workshops/1", headers: { "x-api-key" => "no" }).status, 403
check "missing", client.get("/api/workshops/9", headers: key).status, 404
check "invalid", client.request("POST", "/api/workshops/1/bookings", headers: key, body: "{}").status, 422
check "conflict", client.request("POST", "/api/workshops/1/bookings", headers: key, body: '{"guest":"Cy"}').status, 409

puts $failures == 0 ? "all checks pass" : "#{$failures} checks failed"
exit($failures == 0 ? 0 : 1)

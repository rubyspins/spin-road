# What both recipe probes ask of LibraryApp, which the probe has defined.
def show(label, res) = puts("#{label}: #{res.status} #{res.body.inspect}")

puts "schema #{Spinoff::Migrator.run(Library.db, Spinoff.migrations)}"
Library.db[:authors].insert(name: "Åsa")

# recipe: test
client = Road::Testing::Client.new(LibraryApp)
json = { "content-type" => "application/json" }
made = client.request("POST", "/authors/1/books", headers: json, body: '{"title":"Blå, ja","copies":1}')
# end
show "created", made
puts "the same bytes: #{made.body == '{"id":1,"title":"Blå, ja","copies":1}'.b}"
post = ->(path, body = "") { client.request("POST", path, headers: json, body:) }
import = ->(text) { client.request("POST", "/authors/1/import", headers: { "content-type" => "text/csv" }, body: text) }
show "taken", post.call("/authors/1/books", '{"title":"Blå, ja"}')
show "another author's", post.call("/authors/9/books", '{"title":"X"}')
show "wrong", post.call("/authors/1/books", '{"title":" ","copies":-1}')
show "not an object", post.call("/authors/1/books", "[1]")
show "malformed", post.call("/authors/1/books", "{")
show "no body", post.call("/authors/1/books")
show "another content type", client.request("POST", "/authors/1/books", headers: { "content-type" => "text/plain" }, body: "[]")
show "lend", post.call("/books/1/loans")
show "none left", post.call("/books/1/loans")
show "no such book", post.call("/books/9/loans")
show "after halts in transactions", post.call("/authors/1/books", '{"title":"Zoo","copies":2}')
show "import", import.call("\xEF\xBB\xBFcopies,title\r\n,\"One, two\"\r\n3,Three\r\n")
show "import, one taken", import.call("title\nNew\nZoo\n")
show "no title column", import.call("name\nX\n")
show "empty file", import.call("")
show "open quote", import.call("title\n\"X\n")
show "not UTF-8", import.call("title\n\xFF\n")
show "list", client.get("/authors/1/books")
show "available", client.get("/authors/1/books?available=1")
some = Books.table.where(id: [1, 3]).order(:id)
puts "queries: #{some.pluck(:id)} #{some.get(:title)} #{Books.table.where("title LIKE ?", "Z%").count} #{Books.table.where(copies: 1..).any?}"
csv = client.get("/books.csv")
show "export", csv
puts csv.header("content-type")
show "deleted", client.request("DELETE", "/books/1")
show "gone", client.request("DELETE", "/books/1")

%w[Ada Bo Cy].each { |name| Library.db[:readers].insert(name:) }
sign_in = lambda do |id|
  res = client.request("POST", "/sign-in/#{id}")
  puts "sign in: #{res.status}"
  res.header("set-cookie").split(";").first
end
ask = ->(who, method, path, body = "") { client.request(method, path, headers: json.merge("cookie" => who), body:) }
show "signed out", client.get("/lists")
show "signed out, one list", client.get("/lists/1/readers")
ada = sign_in.call(1)
bo = sign_in.call(2)
show "new list", ask.call(ada, "POST", "/lists", '{"name":"Summer"}')
show "her lists", ask.call(ada, "GET", "/lists")
show "not his", ask.call(bo, "GET", "/lists")
show "someone else's list", ask.call(bo, "GET", "/lists/1/readers")
show "no such list", ask.call(bo, "GET", "/lists/9/readers")
show "he can't add himself", ask.call(bo, "PUT", "/lists/1/readers/2")
show "nor remove her", ask.call(bo, "DELETE", "/lists/1/readers/1")
show "the last reader", ask.call(ada, "DELETE", "/lists/1/readers/1")
show "add", ask.call(ada, "PUT", "/lists/1/readers/2")
show "add again", ask.call(ada, "PUT", "/lists/1/readers/2")
show "add nobody", ask.call(ada, "PUT", "/lists/1/readers/9")
show "readers", ask.call(bo, "GET", "/lists/1/readers")
show "not in it", ask.call(ada, "DELETE", "/lists/1/readers/3")
show "remove", ask.call(ada, "DELETE", "/lists/1/readers/1")
show "gone from hers", ask.call(ada, "GET", "/lists")

def check(passed, label) = puts("#{passed ? "ok" : "FAIL"}: #{label}")

# recipe: upgrade
db = Spinoff.sqlite(":memory:", foreign_keys: true)
Spinoff::Migrator.run(db, Spinoff.migrations, target: 1) # as the last release left it
db[:authors].insert(name: "Ada")
db[:books].insert(author_id: 1, title: "Old")
Spinoff::Migrator.run(db, Spinoff.migrations)
check db[:books].get(:shelf_id) == 1, "old books are on the first shelf"
# end

isbn = ->(title, sold_at = nil) { db[:books].insert(author_id: 1, title:, shelf_id: 1, isbn: "1", sold_at:) }
isbn.call("Sold", Time.at(0))
isbn.call("For sale")
begin
  isbn.call("Another")
rescue Spinoff::UniqueConstraintViolation
  puts "one unsold book for each isbn"
end
last = isbn.call("Last", Time.at(0))
db[:books].where(id: last).delete
check isbn.call("Next", Time.at(0)) == last + 1, "an id is not given out again"

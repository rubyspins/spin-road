# The code of docs/recipes.md. probes/tools/agent_guide.rb checks that the page shows this code.
require_relative "../../lib/road"
require_relative "../../lib/road/testing"
require_relative "../../lib/road/session"
require "spinoff"
require "csv"

# recipe: migrations
Spinoff.migration(1) do |schema|
  schema.create_table(:authors) do |t|
    t.primary_key :id
    t.string :name, null: false
  end
  schema.create_table(:books) do |t|
    t.primary_key :id
    t.foreign_key :author_id, :authors, null: false
    t.string :title, null: false
    t.integer :copies, null: false, default: 0
  end
  schema.add_index :books, %i[author_id title], unique: true
end

# The next change is a new file. Books that are already there go on a first shelf.
Spinoff.migration(2) do |schema|
  schema.create_table(:shelves) do |t|
    t.primary_key :id
    t.string :name, null: false, unique: true
  end
  schema.run "INSERT INTO shelves (name) VALUES ('New')"
  schema.add_foreign_key :books, :shelf_id, :shelves # nullable at first
  schema.run "UPDATE books SET shelf_id = 1"
  schema.set_column_not_null :books, :shelf_id
end
# end

# recipe: indexes
Spinoff.migration(3) do |schema|
  schema.drop_index :books, %i[author_id title] # by its columns, or name: "books_title"
  schema.add_index :books, %i[author_id title shelf_id], unique: true
  schema.add_column :books, :isbn, :string
  schema.add_column :books, :sold_at, :datetime
  schema.run "CREATE UNIQUE INDEX books_isbn ON books (isbn) WHERE sold_at IS NULL"
end
# end

Spinoff.migration(5) do |schema|
  schema.create_table(:readers) do |t|
    t.primary_key :id
    t.string :name, null: false
  end
end

# recipe: join table
Spinoff.migration(4) do |schema|
  schema.create_table(:lists) do |t|
    t.primary_key :id
    t.string :name, null: false
  end
  schema.create_table(:list_readers) do |t|
    t.foreign_key :list_id, :lists, null: false, on_delete: :cascade
    t.foreign_key :reader_id, :readers, null: false, on_delete: :cascade
    t.primary_key %i[list_id reader_id] # nobody is in a list twice
  end
end
# end

module Library
  @db = nil
  def self.db = @db ||= Spinoff.sqlite(":memory:", foreign_keys: true)
end

# recipe: helpers
module Books
  def self.table = Library.db[:books]

  def self.json(row) = { id: row["id"], title: row["title"], copies: row["copies"] }

  # What is wrong with the input, by field. Empty when nothing is.
  def self.errors(title, copies)
    fields = {}
    fields[:title] = "is required" if title.empty?
    fields[:copies] = "must be a whole number, 0 or more" unless copies.is_a?(Integer) && copies >= 0
    fields
  end
end
# end

# recipe: visible
module Lists
  # With generated accounts it is Authentication.account&.id.
  def self.reader_id = Road.session["reader_id"]&.to_i

  # Only the lists that this reader is in. Every query for a list starts here.
  def self.mine = Library.db[:lists].where(id: Library.db[:list_readers].where(reader_id:).select(:list_id))
  def self.find(id) = mine.where(id:).first || Road.halt(404, { error: "not_found" })
  def self.readers(list_id) = Library.db[:list_readers].where(list_id:)
end
# end

class LibraryApp < Road
  sessions secret: "0123456789abcdef" * 4

  post "/sign-in/:id(int)" do |id|
    session["reader_id"] = id.to_s
    status 204
  end

  post "/lists" do
    id = Library.db.transaction do
      list_id = Library.db[:lists].insert(name: json_body["name"].to_s)
      Library.db[:list_readers].insert(list_id:, reader_id: Lists.reader_id)
      list_id
    end
    status 201
    { id: }
  end

  get "/lists/:list_id(int)/readers" do |list_id|
    Lists.find(list_id)
    { readers: Lists.readers(list_id).join(:readers, id: :reader_id).order(readers: :id).select(readers: %i[id name]).all }
  end

  # recipe: lists
  before "/lists" do
    halt 401, { error: "sign_in" } if Lists.reader_id.nil?
  end

  get "/lists" do
    { lists: Lists.mine.order(:name, :id).all }
  end

  on "/lists/:list_id(int)/readers" do
    put ":id(int)" do |list_id, id|
      Lists.find(list_id)
      Library.db[:list_readers].insert_conflict.insert(list_id:, reader_id: id) # nil when already there
      status 204
    rescue Spinoff::ForeignKeyConstraintViolation
      halt 404, { error: "not_found" }
    end

    delete ":id(int)" do |list_id, id|
      Library.db.transaction(immediate: true) do
        Lists.find(list_id)
        halt 404, { error: "not_found" } if Lists.readers(list_id).where(reader_id: id).empty?
        halt 409, { error: "last_reader" } if Lists.readers(list_id).count == 1
        Lists.readers(list_id).where(reader_id: id).delete
      end
      status 204
    end
  end
  # end

  # recipe: routes
  on "/authors/:author_id(int)/books" do
    get do |author_id|
      books = Books.table.where(author_id:).order(:title, :id)
      books = books.where(Spinoff[:copies] > 0) if params["available"] == "1"
      { books: books.all.map { |row| Books.json(row) } }
    end

    post do |author_id|
      input = json_body
      halt 422, { error: "invalid" } unless input.is_a?(Hash)
      title = input["title"].is_a?(String) ? input["title"].strip : ""
      copies = input.fetch("copies", 0)
      fields = Books.errors(title, copies)
      halt 422, { error: "invalid", fields: } unless fields.empty?
      halt 404, { error: "not_found" } if Library.db[:authors].where(id: author_id).empty?
      id = Books.table.insert(author_id:, title:, copies:, shelf_id: 1)
      status 201
      { id:, title:, copies: }
    rescue Spinoff::UniqueConstraintViolation
      halt 409, { error: "title_taken" }
    end
  end

  delete "/books/:id(int)" do |id|
    halt 404, { error: "not_found" } if Books.table.where(id:).delete == 0
    status 204
  end
  # end

  # recipe: transaction
  post "/books/:id(int)/loans" do |id|
    left = Library.db.transaction(immediate: true) do
      book = Books.table.where(id:).first
      halt 404, { error: "not_found" } if book.nil?
      halt 409, { error: "none_left" } if book["copies"] == 0
      Books.table.where(id:).update(copies: Spinoff[:copies] - 1)
      book["copies"] - 1
    end
    status 201
    { left: }
  end
  # end

  # recipe: csv in
  post "/authors/:author_id(int)/import", max_body: 1024 * 1024 do |author_id|
    text = body.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
    halt 422, { error: "unreadable" } unless text.valid_encoding?
    rows = CSV.parse(text) # every cell is a String, or nil when empty
    title_at = rows.empty? ? nil : rows[0].index("title")
    halt 422, { error: "unreadable" } if title_at.nil?
    titles = rows.drop(1).map { |row| row[title_at].to_s.strip }
    Library.db.transaction(immediate: true) do
      titles.each { |title| Books.table.insert(author_id:, title:, shelf_id: 1) }
    end
    status 201
    { imported: titles.size }
  rescue CSV::MalformedCSVError
    halt 422, { error: "unreadable" }
  rescue Spinoff::UniqueConstraintViolation
    halt 409, { error: "title_taken" }
  end
  # end

  # recipe: csv out
  get "/books.csv" do
    content_type "text/csv; charset=utf-8"
    set_header "content-disposition", 'attachment; filename="books.csv"'
    rows = Library.db[:books].join(:authors, id: :author_id)
      .order(books: :id).select(books: %i[title copies], authors: { name: :author }).all
    out = CSV.generate_line(%w[title author copies])
    rows.each { |row| out << CSV.generate_line([row["title"], row["author"], row["copies"]]) }
    res.write out
  end
  # end
end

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
show "import", post.call("/authors/1/import", "\xEF\xBB\xBFcopies,title\r\n,\"One, two\"\r\n3,Three\r\n")
show "import, one taken", post.call("/authors/1/import", "title\nNew\nZoo\n")
show "no title column", post.call("/authors/1/import", "name\nX\n")
show "empty file", post.call("/authors/1/import", "")
show "open quote", post.call("/authors/1/import", "title\n\"X\n")
show "not UTF-8", post.call("/authors/1/import", "title\n\xFF\n")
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

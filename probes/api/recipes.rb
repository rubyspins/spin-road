# The code of docs/recipes.md. probes/tools/agent_guide.rb checks that the page shows this code.
require_relative "../../lib/road"
require_relative "../../lib/road/testing"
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

# The next change is a new file. Rows that are already there get a value too.
Spinoff.migration(2) do |schema|
  schema.add_column :books, :shelf, :string
  schema.run "UPDATE books SET shelf = 'A'"
  schema.set_column_not_null :books, :shelf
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

class LibraryApp < Road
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
      id = Books.table.insert(author_id:, title:, copies:, shelf: "A")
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
      titles.each { |title| Books.table.insert(author_id:, title:, shelf: "A") }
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

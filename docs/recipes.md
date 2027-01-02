# Recipes

Working code for everyday API work: migrations, indexes, routes, JSON, transactions, access, CSV and tests. The same code
runs on Ruby and natively. `Library.db` is the app's database connection, such as `Inventory.db` in a new app.

## Tables and migrations

Each migration is a file in `db/migrations/`. `bundle exec road generate migration NAME` makes the file and its line in
`db/migrations.rb`.

```ruby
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
```

- **A new required column:** add it, fill it with SQL in `schema.run`, then `set_column_not_null`. A foreign key too.
- **A foreign key can't be changed,** such as its `on_delete:`. Add a new column, copy the values, drop the old one, then
  `rename_column`. Drop an index on a column before the column.
- A delete in a migration doesn't cascade: delete the rows that refer to it too, or the whole migration is undone.

## Indexes

```ruby
Spinoff.migration(3) do |schema|
  schema.drop_index :books, %i[author_id title] # by its columns, or name: "books_title"
  schema.add_index :books, %i[author_id title shelf_id], unique: true
  schema.add_column :books, :isbn, :string
  schema.add_column :books, :sold_at, :datetime
  schema.run "CREATE UNIQUE INDEX books_isbn ON books (isbn) WHERE sold_at IS NULL"
end
```

`add_index` has no `where:`, so a partial index is SQL. This one allows the ISBN again once the book is sold. A unique
index allows any number of NULLs, so old rows can keep them. `t.primary_key :id` never gives out a deleted row's id again.

## Routes and JSON

Helpers go in a module. A plain `def` in the app class can't be called from a route.

```ruby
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
```

```ruby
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
```

- `json_body` is whatever the JSON holds, so check that it is a Hash. It doesn't look at the content type. Malformed or
  empty JSON gets a 400; `json_body { halt 422, { error: "invalid" } }` answers in your own format.
- `params` has path, form and query values, all Strings. `header("idempotency-key")` is `nil` when it wasn't sent, and
  `body` is the raw body.
- `insert` returns the new id. `update` and `delete` return how many rows they changed.
- Rows are Hashes with String keys. `where` also takes an Array (`id: [1, 2]`), a range, `nil`, and SQL with values:
  `where("title LIKE ?", "A%")`. Other endings: `first`, `get(:title)`, `pluck(:id)`, `count`, `any?`.

## Check, then write

With `immediate: true` only one transaction writes at a time, so nothing changes between the check and the update. An
error or a `halt` undoes the whole block, and otherwise `transaction` returns the block's value.

Each process handles one request at a time, so one connection per process is enough, with `WORKERS=4` too. Only an app that
requires `road/threads` needs one per thread.

```ruby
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
```

Where two requests must not add the same thing, add a unique index and rescue `Spinoff::UniqueConstraintViolation`, as above.
A write waits up to `busy_timeout` for another. If some take longer, open the connection with `write_lock: :file`.

## Many to many, and who may see what

```ruby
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
```

```ruby
module Lists
  # With generated accounts it is Authentication.account&.id.
  def self.reader_id = Road.session["reader_id"]&.to_i

  # Only the lists that this reader is in. Every query for a list starts here.
  def self.mine = Library.db[:lists].where(id: Library.db[:list_readers].where(reader_id:).select(:list_id))
  def self.find(id) = mine.where(id:).first || Road.halt(404, { error: "not_found" })
  def self.readers(list_id) = Library.db[:list_readers].where(list_id:)
end
```

```ruby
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
```

Somebody else's list gets the same 404 as one that doesn't exist. `before "/lists"` covers the paths below it too. Add whoever
creates a list to `list_readers` in the same transaction.

## CSV

Add `gem "csv"` to the `Gemfile` and `require "csv"`. It works natively too.

The native server refuses a body over 64 KiB unless the route has `max_body:`.

```ruby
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
```

```ruby
get "/books.csv" do
  content_type "text/csv; charset=utf-8"
  set_header "content-disposition", 'attachment; filename="books.csv"'
  rows = Library.db[:books].join(:authors, id: :author_id)
    .order(books: :id).select(books: %i[title copies], authors: { name: :author }).all
  out = CSV.generate_line(%w[title author copies])
  rows.each { |row| out << CSV.generate_line([row["title"], row["author"], row["copies"]]) }
  res.write out
end
```

## Tests

```ruby
client = Road::Testing::Client.new(LibraryApp)
json = { "content-type" => "application/json" }
made = client.request("POST", "/authors/1/books", headers: json, body: '{"title":"Blå, ja","copies":1}')
```

`made.body` is bytes: compare text other than ASCII with `"Blå".b`. Copy the first lines of `test/app_test.rb`, which set up
a temporary database. `road test` and `road verify` run every `test/*_test.rb`.

To test an upgrade, stop part way and add rows as they were:

```ruby
db = Spinoff.sqlite(":memory:", foreign_keys: true)
Spinoff::Migrator.run(db, Spinoff.migrations, target: 1) # as the last release left it
db[:authors].insert(name: "Ada")
db[:books].insert(author_id: 1, title: "Old")
Spinoff::Migrator.run(db, Spinoff.migrations)
check db[:books].get(:shelf_id) == 1, "old books are on the first shelf"
```

## More

[Requests and responses](requests-and-responses.md) has uploads, cookies, files and streaming; [Routing](routing.md) has
filters and nested apps. Spinoff's `getting-started.md` has joins, `queries.md` lists in pages, `migrations.md` rollbacks,
and `concurrency.md` several processes and threads.

# Recipes

Working code for everyday API work: routes, JSON, queries, transactions, migrations, CSV and tests. The same code runs on
Ruby and natively. `Library.db` is the app's database connection, such as `Inventory.db` in a new app.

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

# The next change is a new file. Rows that are already there get a value too.
Spinoff.migration(2) do |schema|
  schema.add_column :books, :shelf, :string
  schema.run "UPDATE books SET shelf = 'A'"
  schema.set_column_not_null :books, :shelf
end
```

`schema.run` takes any SQL. There are also `rename_column`, `drop_column`, `drop_index` and `add_foreign_key`, whose column
is always nullable. Each migration runs in a transaction, with foreign keys off: a delete in one leaves the rows that refer
to it, so delete those too.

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

Each process handles one request at a time, in development and natively, so one connection per process is enough.
`WORKERS=4` starts four processes, which the transaction keeps apart. Only an app that requires `road/threads` needs a
connection per thread.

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

Where two requests must not add the same thing, add a unique index and rescue `Spinoff::UniqueConstraintViolation`, as in
the routes above. A write waits up to `busy_timeout` for another one. If some take longer, such as big imports, open the
connection with `write_lock: :file`.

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
    titles.each { |title| Books.table.insert(author_id:, title:, shelf: "A") }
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

## More

[Requests and responses](requests-and-responses.md) has uploads, cookies, files and streaming; [Routing](routing.md) has
filters and nested apps. Spinoff's `getting-started.md` has joins, `queries.md` lists in pages, `migrations.md` upgrades and
rollbacks, and `concurrency.md` several processes and threads.

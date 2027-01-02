# Recipes for controllers

Working code for an app whose routes are [controllers](controllers.md). It runs on Ruby and natively. `Library.db` is the app's
database connection, such as `Inventory.db` in a new app. [Recipes](recipes.md) has the same for routes with blocks: read one.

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

## Routes

In the class in `app.rb`. Every controller is required above it.

```ruby
on "/authors/:author_id(int)" do
  resources :books, only: %i[index create]
  post "/import", to: "book_files#import", max_body: 1024 * 1024
end
resources :books, only: :destroy, param: "id(int)" do
  resources :loans, only: :create
end
resources :lists, only: :index, param: "id(int)" do
  resources :readers, only: %i[update destroy], controller: "list_readers", param: "id(int)"
end
get "/books.csv", to: "book_files#export"
```

`:id(int)` takes whole numbers only, and makes `params[:id]` an Integer. `update` answers `PUT` and `PATCH`. Without `max_body:` the
native server refuses a body over 64 KiB.

## Actions and JSON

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
class BooksController < ApplicationController
  rescue_from Spinoff::UniqueConstraintViolation, with: :title_taken

  def index
    books = Books.table.where(author_id: params[:author_id]).order(:title, :id)
    books = books.where(Spinoff[:copies] > 0) if params[:available] == "1"
    render json: { books: books.all.map { |row| Books.json(row) } }
  end

  def create
    title = params[:title].is_a?(String) ? params[:title].strip : ""
    copies = params.fetch(:copies, 0)
    fields = Books.errors(title, copies)
    return render json: { error: "invalid", fields: }, status: :unprocessable_entity unless fields.empty?

    author_id = params[:author_id]
    return not_found if Library.db[:authors].where(id: author_id).empty?

    id = Books.table.insert(author_id:, title:, copies:, shelf_id: 1)
    render json: { id:, title:, copies: }, status: :created
  end

  def destroy
    return not_found if Books.table.where(id: params[:id]).delete == 0

    head :no_content
  end

  private

  def title_taken(_error) = render(json: { error: "title_taken" }, status: :conflict)
end
```

- `not_found` is in the generated `ApplicationController`: `render(json: { error: "not_found" }, status: :not_found)`.
- `params` has the path's, the query's and the JSON body's values. JSON keeps its types, so check them. Malformed JSON is a 400.
- `render` and `head` don't end an action: write `return render ...`. A `before_action` that renders stops it.
- For the rest call Road: `Road.session`, `Road.body`, and `Road.header("idempotency-key")`, which is `nil` when it wasn't sent.
- `insert` returns the new id. `update` and `delete` return how many rows they changed.
- Rows are Hashes with String keys. `where` also takes an Array (`id: [1, 2]`), a range, `nil`, and SQL with values:
  `where("title LIKE ?", "A%")`. Other endings: `first`, `get(:title)`, `pluck(:id)`, `count`, `any?`.

## Check, then write

With `immediate: true` only one transaction writes at a time, so nothing changes between the check and the update. An
error or a `Road.halt` undoes the whole block and ends the action. Don't `return` from the block: that keeps what it wrote.

```ruby
class LoansController < ApplicationController
  def create
    id = params[:book_id]
    left = Library.db.transaction(immediate: true) do
      book = Books.table.where(id:).first
      Road.halt 404, { error: "not_found" } if book.nil?
      Road.halt 409, { error: "none_left" } if book["copies"] == 0
      Books.table.where(id:).update(copies: Spinoff[:copies] - 1)
      book["copies"] - 1
    end
    render json: { left: }, status: :created
  end
end
```

Where two requests must not add the same thing, add a unique index and rescue `Spinoff::UniqueConstraintViolation`, as above.
Each process handles one request at a time, so one connection per process is enough, with `WORKERS=4` too.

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
class ListsController < ApplicationController
  before_action :require_reader

  def index = render(json: { lists: Lists.mine.order(:name, :id).all })

  private

  def require_reader
    render json: { error: "sign_in" }, status: :unauthorized if Lists.reader_id.nil?
  end
end

# Under ListsController, so that it asks for a reader too.
class ListReadersController < ListsController
  before_action :set_list
  rescue_from Spinoff::ForeignKeyConstraintViolation, with: :no_such_reader

  def update
    Library.db[:list_readers].insert_conflict.insert(list_id: @list["id"], reader_id: params[:id]) # nil when already there
    head :no_content
  end

  def destroy
    Library.db.transaction(immediate: true) do
      readers = Lists.readers(@list["id"])
      Road.halt 404, { error: "not_found" } if readers.where(reader_id: params[:id]).empty?
      Road.halt 409, { error: "last_reader" } if readers.count == 1
      readers.where(reader_id: params[:id]).delete
    end
    head :no_content
  end

  private

  def set_list = @list = Lists.find(params[:list_id])

  def no_such_reader(_error) = not_found
end
```

Somebody else's list gets the same 404 as one that doesn't exist. Add whoever creates a list to `list_readers` in the same
transaction.

## CSV

Add `gem "csv"` to the `Gemfile` and `require "csv"`. It works natively too.

```ruby
class BookFilesController < ApplicationController
  def import
    titles = titles_in(Road.body)
    return unreadable if titles.nil?

    Library.db.transaction(immediate: true) do
      titles.each { |title| Books.table.insert(author_id: params[:author_id], title:, shelf_id: 1) }
    end
    render json: { imported: titles.size }, status: :created
  rescue CSV::MalformedCSVError
    unreadable
  rescue Spinoff::UniqueConstraintViolation
    render json: { error: "title_taken" }, status: :conflict
  end

  def export
    Road.content_type "text/csv; charset=utf-8"
    Road.set_header "content-disposition", 'attachment; filename="books.csv"'
    rows = Library.db[:books].join(:authors, id: :author_id)
      .order(books: :id).select(books: %i[title copies], authors: { name: :author }).all
    out = CSV.generate_line(%w[title author copies])
    rows.each { |row| out << CSV.generate_line([row["title"], row["author"], row["copies"]]) }
    response.write out
  end

  private

  # Every cell is a String, or nil when empty.
  def titles_in(body)
    text = body.dup.force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF")
    rows = text.valid_encoding? ? CSV.parse(text) : []
    title_at = rows.empty? ? nil : rows[0].index("title")
    rows.drop(1).map { |row| row[title_at].to_s.strip } if title_at
  end

  def unreadable = render(json: { error: "unreadable" }, status: :unprocessable_entity)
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

[Controllers](controllers.md) has hooks, views and what differs from Rails; [Requests and responses](requests-and-responses.md)
uploads, cookies and streaming. Spinoff's `queries.md` has lists in pages, and `migrations.md` rollbacks.

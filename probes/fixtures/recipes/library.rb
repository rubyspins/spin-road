# The tables and helpers of docs/recipes.md and docs/recipes-controllers.md, for the probes of both.
require_relative "../../../lib/road"
require_relative "../../../lib/road/testing"
require_relative "../../../lib/road/session"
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

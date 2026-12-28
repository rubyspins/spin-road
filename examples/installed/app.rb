# The installed-pair app: Road and Spinoff from their gems, one SQLite database.
# Literal requires only, so the same files run on Rack and compile with road-build.
#
#   POST /notes {"title": "..."}  201 {"id":1,"title":"..."}, 409 on a duplicate title
#   GET  /notes/:id               200 the note, 404 {"error":"not_found"}
#   GET  /notes/:id/raw           the same row read through Road::SQLite statements
require "road"
require "road/sqlite"
require "spinoff"

Spinoff.migration(1) do |schema|
  schema.create_table(:notes) do |t|
    t.primary_key :id
    t.string :title, null: false
    t.index :title, unique: true
  end
end

module Notes
  @db = nil

  def self.path = ENV.fetch("NOTES_DB", "notes.sqlite3")

  # Opened on first use in each process, after any fork.
  def self.db = @db ||= Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 2000, foreign_keys: true)

  def self.migrate = Spinoff::Migrator.run(db, Spinoff.migrations)

  # The low-level connection, as Road::SQLite documents it.
  def self.raw_title(id)
    conn = Road::SQLite.new(path)
    st = conn.prepare("SELECT title FROM notes WHERE id = ?")
    st.reset
    st.bind_int(1, id)
    title = st.step ? st.text(0) : nil
    st.reset
    st.close
    conn.close
    title
  end
end

class NotesApp < Road
  on "/notes" do
    post "" do
      title = json_body["title"].to_s.strip
      halt 422, { error: "title is required" } if title.empty?
      begin
        id = Notes.db[:notes].insert(title:)
      rescue Spinoff::UniqueConstraintViolation
        halt 409, { error: "duplicate", title: }
      end
      status 201
      { id:, title: }
    end

    get "/:id(int)" do |id|
      row = Notes.db[:notes].where(id:).first
      halt 404, { error: "not_found" } if row.nil?
      { id: row["id"], title: row["title"] }
    end

    get "/:id(int)/raw" do |id|
      title = Notes.raw_title(id)
      halt 404, { error: "not_found" } if title.nil?
      { id:, title: }
    end
  end

  not_found { { error: "not_found" } }
end

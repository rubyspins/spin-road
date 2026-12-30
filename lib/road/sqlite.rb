# frozen_string_literal: true

# Road::SQLite is Spinoff's SQLite connection (the spin-off gem's spinoff/sqlite.rb),
# one API on both runtimes: FFI to libsqlite3 natively, the sqlite3 gem on CRuby.
#
#   db = Road::SQLite.new("app.sqlite3")
#   db.exec("PRAGMA journal_mode=WAL")           # statements without rows
#   st = db.prepare("SELECT id, title FROM posts WHERE id = ?")
#   st.reset
#   st.bind_int(1, 42)                           # bind_text(i, str) for text
#   while st.step                                # true while a row is ready
#     st.int(0); st.text(1)                      # typed column reads
#   end
#   db.last_insert_id; db.changes; st.close; db.close
#
# For rows of unknown shape: st.column_count, st.column_name(i) and st.column_type(i)
# (Road::SQLite::INTEGER, FLOAT, TEXT, BLOB or NULL), then st.int, st.float or st.text.
# Reset a statement once you have read what you need: one left on a row holds a WAL
# read snapshot. Spinoff's README covers the details. A failing call raises
# Road::SQLiteError (Spinoff::SQLiteError) with SQLite's message.
#
# Needs the spin-off gem (gem "spin-off", "~> 0.17.0", the range in Road::SPINOFF; Road
# itself does not depend on it). Without it, CRuby raises a LoadError that says so.
# A native build finds it through spinel -I, which bin/road-build adds. For
# Sequel-style queries on the same connection, require "spinoff" and use
# Spinoff::Database.
require_relative "../road"

if RUBY_ENGINE == "spinel"
  require "spinoff/sqlite" # road-build adds the bundle's spin-off to the search path
else
  begin
    require "spinoff/sqlite"
  rescue LoadError => e
    raise LoadError, "road/sqlite needs the spin-off gem (#{Road::SPINOFF}): add gem \"spin-off\", " \
                     "\"#{Road::SPINOFF}\" to the Gemfile and run bundle install (#{e.message})"
  end
end

class Road
  SQLite = Spinoff::SQLite
  SQLiteError = Spinoff::SQLiteError

  # One Road::SQLite connection per process and per thread (Spinoff connections belong
  # to one thread). Safe under both single-threaded workers and road/threads:
  #
  #   DB = Road::SQLitePool.new("app.sqlite3") do |db|
  #     db.exec("PRAGMA journal_mode=WAL")
  #     db.exec("PRAGMA busy_timeout=5000")
  #   end
  #   db = DB.connection
  #   DB.close
  class SQLitePool
    def initialize(path, &setup)
      @path = path.to_s
      @setup = setup
      @dbs = {}
      @pid = 0
      @lock = Road::Lock.new
    end

    def connection
      tid = Road.thread_id
      @lock.synchronize do
        if @pid != Process.pid
          @dbs.clear
          @pid = Process.pid
        end
        db = @dbs[tid]
        return db if db

        Road.finished_threads(@dbs.keys).each { |id| @dbs.delete(id)&.close }
        db = SQLite.new(@path)
        @setup&.call(db)
        @dbs[tid] = db
      end
    end

    def size = @lock.synchronize { @dbs.size }

    def close
      @lock.synchronize do
        @dbs.each_value { |db| db.close }
        @dbs.clear
      end
    end
  end

  # The data version of a SQLite database, for page_cache: an Integer that changes after
  # any other connection commits, from this process or another. It reads PRAGMA
  # data_version on a read-only connection of its own (one per process, shared by its
  # threads under a lock), which never writes, so every commit counts.
  #
  #   DATA = Road::SQLiteVersion.new("app.sqlite3")
  #   page_cache { DATA.version }
  class SQLiteVersion
    def initialize(path)
      @path = path.to_s
      @db = nil
      @st = nil
      @pid = 0
      @lock = Road::Lock.new
    end

    def version
      @lock.lock
      begin
        if @pid != Process.pid || @db.nil?
          @db = Road::SQLite.new(@path, readonly: true) # a forked child opens its own
          @st = @db.prepare("PRAGMA data_version")
          @pid = Process.pid
        end
        st = @st
        st.reset
        raise Road::SQLiteError, "PRAGMA data_version returned no row" unless st.step

        value = st.int(0)
        st.reset
        value
      ensure
        @lock.unlock
      end
    end
  end
end

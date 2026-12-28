# frozen_string_literal: true

# Road::SchemaStatus: a database's schema version against the one this build expects,
# for a `db status` command. The version is schema_info.version, where Sequel's
# IntegerMigrator and Spinoff::Migration keep it. Optional: needs road/sqlite (the
# spin-off gem).
#
#   cli.command("db status", "Compare the schema with this build") do |args|
#     Road::SchemaStatus.report(ENV.fetch("APP_DB", "app.sqlite3"), 3)
#   end
#
# It never creates or writes the database: a missing file is reported and stays absent,
# and the connection is switched to PRAGMA query_only before the first read. (Spinoff
# opens read-write, so SQLite may still touch a WAL database's -shm file.)
require_relative "sqlite"

class Road
  module SchemaStatus
    # The schema_info version; 0 when the table is missing or empty, -1 when the file is.
    def self.read(path)
      return -1 unless File.file?(path)

      db = Road::SQLite.new(path)
      begin
        db.exec("PRAGMA query_only=ON")
        st = db.prepare("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'schema_info'")
        exists = st.step && st.int(0) > 0
        st.close
        return 0 unless exists

        st = db.prepare("SELECT version FROM schema_info LIMIT 1")
        version = st.step ? st.int(0) : 0
        st.close
        version
      ensure
        db.close
      end
    end

    # Prints one line and returns the exit status: 0 when the database is at expected,
    # 1 when it is missing, behind or ahead. The path is never printed.
    def self.report(path, expected)
      version = read(path)
      if version < 0
        $stdout.puts "schema: missing database file (expected version #{expected})"
        return 1
      end
      if version == expected
        $stdout.puts "schema: version #{version} (current)"
        return 0
      end
      state = version < expected ? "behind; migrate it" : "ahead of this build"
      $stdout.puts "schema: version #{version}, expected #{expected} (#{state})"
      1
    end
  end
end

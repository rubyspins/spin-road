# frozen_string_literal: true

# A SQLite backend for Road's server-side sessions (road/server_sessions), on Spinoff's
# connection: one table, road_sessions, in a file of the app's choosing (its main
# database or one of its own).
#
#   SESSIONS = Road::SQLiteSessions.new("db/sessions.sqlite3")
#   SESSIONS = Road::SQLiteSessions.new { App.database_path }   # or: resolved on first use
#   SESSIONS.install                  # CREATE TABLE IF NOT EXISTS; run it at deploy/migrate
#   class App < Road
#     server_sessions SESSIONS
#   end
#
# Each process opens its own connection on first use (WAL, synchronous NORMAL,
# busy_timeout), and again after a fork, so workers never share one. With a block instead
# of a path, the block runs when a process opens its connection (install included), not
# when the class body runs: a test or a config file can still change the path after the
# app is loaded. The path then stays until close, or until the next process. Per request that
# touches the session it costs one indexed SELECT; a request that changes it, one UPDATE
# (or INSERT for a new session); an unchanged session writes nothing. operations counts
# the statements this process ran.
#
# Needs the spin-off gem (Road::SPINOFF), as road/sqlite does. A failing statement
# raises Spinoff::SQLiteError (DatabaseBusy past the busy timeout), which the request
# answers with a 500.
require "spinoff"
require_relative "server_sessions"

class Road
  class SQLiteSessions
    SCHEMA = <<~SQL
      CREATE TABLE IF NOT EXISTS road_sessions (
        id_digest TEXT PRIMARY KEY,
        account TEXT NOT NULL,
        data TEXT NOT NULL,
        expires_at INTEGER NOT NULL,
        created_at INTEGER NOT NULL
      ) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS road_sessions_account ON road_sessions (account) WHERE account <> '';
      CREATE INDEX IF NOT EXISTS road_sessions_expires_at ON road_sessions (expires_at);
    SQL

    attr_reader :operations

    def initialize(path = nil, busy_timeout: 2000, &resolve)
      raise ArgumentError, "busy_timeout must be a non-negative Integer" unless busy_timeout.is_a?(Integer) && busy_timeout >= 0
      raise ArgumentError, "Road::SQLiteSessions needs a path, or a block that returns one" if path.nil? && resolve.nil?
      raise ArgumentError, "Road::SQLiteSessions takes a path or a block, not both" if !path.nil? && !resolve.nil?

      @path = path.to_s
      @resolve = resolve
      @busy_timeout = busy_timeout
      @dbs = {}
      @pid = 0
      @operations = 0
      @lock = Road::Lock.new
    end

    def install
      db.run(SCHEMA)
      nil
    end

    def session_read(digest, now)
      found = nil
      @operations += 1
      db.each_values("SELECT account, data FROM road_sessions WHERE id_digest = ? AND expires_at > ?", [digest, now]) do |row|
        found = SessionRecord.new(row[0].to_s, row[1].to_s)
      end
      found
    end

    def session_create(digest, account, data, expires_at, now)
      @operations += 1
      db.write("INSERT INTO road_sessions (id_digest, account, data, expires_at, created_at) VALUES (?, ?, ?, ?, ?)",
        [digest, account, data, expires_at, now])
      nil
    end

    def session_update(digest, data, now)
      @operations += 1
      db.write("UPDATE road_sessions SET data = ? WHERE id_digest = ? AND expires_at > ?", [data, digest, now]) == 1
    end

    def session_delete(digest)
      @operations += 1
      db.write("DELETE FROM road_sessions WHERE id_digest = ?", [digest])
      nil
    end

    def session_revoke(account)
      return 0 if account.empty?

      @operations += 1
      db.write("DELETE FROM road_sessions WHERE account = ?", [account])
    end

    def session_expire(now, limit)
      @operations += 1
      db.write("DELETE FROM road_sessions WHERE id_digest IN " \
               "(SELECT id_digest FROM road_sessions WHERE expires_at <= ? LIMIT ?)", [now, limit])
    end

    # Live sessions (not yet expired) of account, or of everyone when account is nil.
    def count(now, account = nil)
      @operations += 1
      if account
        db.single_value("SELECT count(*) FROM road_sessions WHERE account = ? AND expires_at > ?", [account, now]).to_i
      else
        db.single_value("SELECT count(*) FROM road_sessions WHERE expires_at > ?", [now]).to_i
      end
    end

    def close
      @lock.synchronize do
        @dbs.each_value { |conn| conn.close }
        @dbs.clear
      end
    end

    # The database file: the open connection's, or (with a block) what the block returns now.
    def path
      resolve = @resolve
      return @path if resolve.nil? || (!@dbs.empty? && @pid == Process.pid)

      found = resolve.call.to_s
      raise ArgumentError, "the Road::SQLiteSessions block returned no path" if found.empty?

      found
    end

    private

    def db
      tid = Road.thread_id
      @lock.synchronize do
        if @pid != Process.pid
          @dbs.clear
          @path = path if @resolve
          @pid = Process.pid
        end
        current = @dbs[tid]
        return current if current

        Road.finished_threads(@dbs.keys).each { |id| @dbs.delete(id)&.close }
        @path = path if @resolve && @dbs.empty?
        @dbs[tid] = Spinoff.sqlite(@path, journal_mode: "wal", synchronous: "normal", busy_timeout: @busy_timeout)
      end
    end
  end
end

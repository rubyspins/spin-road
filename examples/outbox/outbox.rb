# A transactional outbox in plain Ruby over Spinoff: record work in the transaction that
# makes it necessary, claim it after commit with a short lease, deliver outside any
# transaction, acknowledge, and retry or give up. Delivery is at least once: a worker
# that dies after delivering and before acknowledging leaves the row to be delivered
# again when its lease expires, so the receiver deduplicates by key (Sink does).
require "spinoff"
require_relative "db/migrations"

module Outbox
  LEASE = 30         # seconds a claim lasts; a worker that dies loses it after this
  MAX_ATTEMPTS = 3   # then the row is failed for good (a person looks at it)

  # The time, in epoch seconds. OUTBOX_CLOCK_OFFSET moves it, for the check to step past
  # leases and backoffs without waiting.
  def self.now = Time.now.to_i + ENV.fetch("OUTBOX_CLOCK_OFFSET", "0").to_i

  def self.open(path) = Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 5000)

  def self.migrate(db) = Spinoff::Migrator.run(db, Spinoff.migrations)

  # The booking and its outbox row, or neither. fail_after_insert simulates an error
  # after both inserts (the check's rollback case).
  def self.book(db, guest, fail_after_insert = false)
    db.transaction(immediate: true) do
      id = db[:bookings].insert(guest:)
      db[:outbox].insert(key: "booking-#{id}", payload: "confirm #{guest}", status: "pending",
        attempts: 0, available_at: now)
      raise ArgumentError, "booking failed after the inserts" if fail_after_insert

      id
    end
  end

  # Claims the oldest due row that nobody holds (or whose lease ran out) for worker, in a
  # short immediate transaction, and returns it, or nil. The UPDATE's condition repeats the
  # SELECT's, so two workers can never both claim one row.
  def self.claim(db, worker)
    db.transaction(immediate: true) do
      t = now
      row = due(db, t)
      next nil if row.nil?

      taken = db.write("UPDATE outbox SET lease_owner = ?, lease_until = ?, attempts = attempts + 1 " \
                       "WHERE id = ? AND status = 'pending' AND (lease_until IS NULL OR lease_until <= ?)",
        [worker, t + LEASE, row["id"], t])
      next nil unless taken == 1

      row["attempts"] = row["attempts"] + 1
      row
    end
  end

  # Marks the row sent, if worker still holds it (a worker whose lease expired and was
  # taken over must not acknowledge the other's claim).
  def self.ack(db, row, worker)
    db.write("UPDATE outbox SET status = 'sent', lease_owner = NULL, lease_until = NULL, last_error = NULL " \
             "WHERE id = ? AND lease_owner = ? AND attempts = ? AND lease_until > ?",
      [row["id"], worker, row["attempts"], now]) == 1
  end

  # Releases the row for a retry after a backoff, or fails it for good.
  def self.retry_later(db, row, worker, error)
    if row["attempts"] >= MAX_ATTEMPTS
      changed = db.write("UPDATE outbox SET status = 'failed', lease_owner = NULL, lease_until = NULL, last_error = ? " \
                         "WHERE id = ? AND lease_owner = ? AND attempts = ? AND lease_until > ?",
        [error, row["id"], worker, row["attempts"], now])
      changed == 1 ? "failed" : "lost its lease"
    else
      changed = db.write("UPDATE outbox SET lease_owner = NULL, lease_until = NULL, last_error = ?, available_at = ? " \
                         "WHERE id = ? AND lease_owner = ? AND attempts = ? AND lease_until > ?",
        [error, now + 10 * row["attempts"], row["id"], worker, row["attempts"], now])
      changed == 1 ? "retry" : "lost its lease"
    end
  end

  # One row: claim, deliver, acknowledge. Returns what happened, or nil when nothing is due.
  # crash names a point to die at ("after_claim", "after_deliver"), for the check.
  def self.work_one(db, sink, worker, crash = "")
    row = claim(db, worker)
    return nil if row.nil?

    exit!(3) if crash == "after_claim"
    begin
      sink.deliver(row["key"], row["payload"])
    rescue IOError => e
      return "#{row["key"]} #{retry_later(db, row, worker, e.message)} (#{e.message})"
    end
    exit!(3) if crash == "after_deliver"
    ack(db, row, worker) ? "#{row["key"]} sent" : "#{row["key"]} lost its lease"
  end

  # The oldest due row nobody holds, or nil.
  def self.due(db, t)
    found = nil
    db.each_row("SELECT id, key, payload, attempts FROM outbox WHERE status = 'pending' AND available_at <= ? " \
                "AND (lease_until IS NULL OR lease_until <= ?) ORDER BY id LIMIT 1", [t, t]) { |row| found = row }
    found
  end

  def self.summary(db)
    out = []
    db.each_row("SELECT key, status, attempts FROM outbox ORDER BY id", []) do |row|
      out << "#{row["key"]}=#{row["status"]}/#{row["attempts"]}"
    end
    "bookings #{db[:bookings].count}: #{out.join(" ")}"
  end
end

# The receiver: one file per key, written with a rename, so a repeated delivery replaces
# the same file; it counts repeats in a second file. OUTBOX_SINK_FAIL makes it refuse a key
# ("booking-2:1" once, "booking-3:all" every time).
class Sink
  def initialize(dir, fail_rule)
    @dir = dir
    @fail_rule = fail_rule
    begin
      Dir.mkdir(dir) unless Dir.exist?(dir)
    rescue Errno::EEXIST
      raise unless Dir.exist?(dir)
    end
  end

  def deliver(key, payload)
    refuse!(key)
    path = File.join(@dir, "#{key}.txt")
    seen = File.exist?(path)
    tmp = "#{path}.#{Process.pid}.tmp"
    File.write(tmp, payload)
    File.rename(tmp, path)
    File.write(File.join(@dir, "#{key}.repeats"), "x", mode: "a") if seen
  end

  def refuse!(key)
    return if @fail_rule.empty?

    target, times = @fail_rule.split(":", 2)
    return unless target == key

    count_file = File.join(@dir, "#{key}.refused")
    refused = File.exist?(count_file) ? File.read(count_file).length : 0
    return if times != "all" && refused >= times.to_i

    File.write(count_file, "x", mode: "a")
    raise IOError, "receiver unavailable"
  end
end

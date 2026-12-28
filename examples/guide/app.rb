# The guide's app (docs/guide.md): workshops that guests book seats in.
Encoding.default_external = Encoding::UTF_8 if RUBY_ENGINE != "spinel"
require "road"
require "spinoff"
require "spin_move"
require "spin_move/spinoff"
require_relative "db/migrations"
require_relative "views"

module Desk
  @db = nil
  @path = nil

  def self.path = @path ||= ENV.fetch("DESK_DB", "desk.sqlite3")

  def self.path=(path)
    @path = path
  end

  def self.db
    @db ||= Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 2000, foreign_keys: true)
  end

  def self.migrate = Spinoff::Migrator.run(db, Spinoff.migrations)

  def self.key = ENV.fetch("DESK_KEY", "desk-key")
end

# A SpinMove operation: no request, no globals. Runs inside SpinMove::Spinoff.transaction
# so a failure result rolls back both the booking and confirmation writes and reaches the caller.
class BookSeat < SpinMove
  extend SpinMove::Spinoff

  def self.call(db, workshop_id, guest, confirm: true)
    transaction(db, immediate: true) do
      workshop = db[:workshops].where(id: workshop_id).first
      next failure(:not_found) if workshop.nil?
      taken = db[:bookings].where(workshop_id: workshop_id)
      next failure(:duplicate) unless taken.where(guest: guest).empty?
      next failure(:full) if taken.count >= workshop["seats"]
      booking_id = db[:bookings].insert(workshop_id: workshop_id, guest: guest)
      next failure(:confirmation_failed) unless confirm
      db[:confirmations].insert(booking_id: booking_id, code: "BK-#{booking_id}")
      success(booking_id)
    end
  end
end

class DeskApp < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  # HTML. A link's query is encoded one component at a time.
  get "/workshops" do
    q = params["q"].to_s
    rows = Desk.db.fetch_all("SELECT id, title, seats FROM workshops WHERE title LIKE ? ORDER BY id",
                             ["%#{q}%"])
    html Views.layout(title: "Workshops") { Views.workshops(rows: rows, q: q) }
  end

  on "/api" do
    # Signed out is 401. A key that is not ours is 403.
    before do
      key = header("x-api-key")
      halt 401, {error: "sign_in"} if key.nil?
      halt 403, {error: "forbidden"} unless key == Desk.key
    end

    get "/workshops/:id(int)" do |id|
      row = Desk.db[:workshops].where(id: id).first
      halt 404, {error: "not_found"} if row.nil?
      {id: row["id"], title: row["title"], seats: row["seats"]}
    end

    post "/workshops/:id(int)/bookings" do |id|
      body = json_body
      guest = body.is_a?(Hash) && body["guest"].is_a?(String) ? body["guest"].strip : ""
      halt 422, {error: "invalid", fields: {guest: "is required"}} if guest.empty?
      result = BookSeat.call(Desk.db, id, guest)
      if result.success?
        status 201
        {id: result.value, workshop_id: id, guest: guest}
      elsif result.failure == :not_found
        halt 404, {error: "not_found"}
      else
        halt 409, {error: result.failure.to_s}
      end
    end
  end

  get "/up" do
    {ok: true}
  end

  not_found { {error: "not_found"} }
  error { |_e| {error: "internal"} }
end

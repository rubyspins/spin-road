# The guide's app (docs/guide.md): workshops that guests book seats in.
Encoding.default_external = Encoding::UTF_8 if RUBY_ENGINE != "spinel"
require "road"
require "spinoff"
require_relative "db/migrations"
require_relative "views"

module Desk
  @db = nil
  @path = nil

  def self.path = @path ||= ENV.fetch("DESK_DB", "desk.sqlite3")

  def self.path=(path)
    @path = path
  end

  def self.db = @db ||= Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 2000, foreign_keys: true)

  def self.migrate = Spinoff::Migrator.run(db, Spinoff.migrations)

  def self.key = ENV.fetch("DESK_KEY", "desk-key")
end

# What booking decided: a status word and, when booked, the booking's id.
class Booked
  attr_reader :status, :id

  def initialize(status, id)
    @status = status
    @id = id
  end
end

# A plain operation: no request, no globals. The database comes in as an argument, so
# a test calls it without HTTP.
module Booking
  def self.book(db, workshop_id, guest)
    db.transaction(immediate: true) do
      workshop = db[:workshops].where(id: workshop_id).first
      next Booked.new("not_found", 0) if workshop.nil?

      taken = db[:bookings].where(workshop_id:)
      next Booked.new("duplicate", 0) unless taken.where(guest:).empty?
      next Booked.new("full", 0) if taken.count >= workshop["seats"]

      Booked.new("booked", db[:bookings].insert(workshop_id:, guest:))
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
    html Views.layout(title: "Workshops") { Views.workshops(rows:, q:) }
  end

  on "/api" do
    # Signed out is 401. A key that is not ours is 403.
    before do
      key = header("x-api-key")
      halt 401, { error: "sign_in" } if key.nil?
      halt 403, { error: "forbidden" } unless key == Desk.key
    end

    get "/workshops/:id(int)" do |id|
      row = Desk.db[:workshops].where(id:).first
      halt 404, { error: "not_found" } if row.nil?
      { id: row["id"], title: row["title"], seats: row["seats"] }
    end

    post "/workshops/:id(int)/bookings" do |id|
      body = json_body
      guest = body.is_a?(Hash) && body["guest"].is_a?(String) ? body["guest"].strip : ""
      halt 422, { error: "invalid", fields: { guest: "is required" } } if guest.empty?
      result = Booking.book(Desk.db, id, guest)
      case result.status
      when "booked"
        status 201
        { id: result.id, workshop_id: id, guest: }
      when "not_found" then halt 404, { error: "not_found" }
      else halt 409, { error: result.status }
      end
    end
  end

  get "/up" do
    { ok: true }
  end

  not_found { { error: "not_found" } }
  error { |_e| { error: "internal" } }
end

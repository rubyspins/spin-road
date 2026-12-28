# Inventory: a tiny Road service with one SQLite table. Literal requires only, so the same
# files run on CRuby (Rack) and compile into a native binary with road-build.
#
#   GET  /items/:id   200 {"id":1,"name":"Pen","quantity":3}, 404 {"error":"not_found"}
#   POST /items       {"name":"Pen","quantity":3} -> 201 the item;
#                     422 {"error":"invalid","fields":{...}} for bad input
# Every entry point (server.rb, config.ru, the test) loads this file first: read text
# files as UTF-8 even under LANG=C or with no locale at all, as in many containers.
# Natively strings are bytes already. Road itself never changes this setting.
Encoding.default_external = Encoding::UTF_8 if RUBY_ENGINE != "spinel"
require "road"
require "spinoff"
require_relative "db/migrations"

module Inventory
  @db = nil
  @path = nil

  # The database file: INVENTORY_DB, or inventory.sqlite3 in the current directory.
  def self.path = @path ||= ENV.fetch("INVENTORY_DB", "inventory.sqlite3")

  # Points the app at another file before its first query (tests use a throwaway one).
  def self.path=(path)
    @path = path
  end

  # One connection per process, opened on first use (after any fork).
  def self.db = @db ||= Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 2000, foreign_keys: true)

  # Applies pending migrations; returns the schema version.
  def self.migrate = Spinoff::Migrator.run(db, Spinoff.migrations)

  def self.item_json(row) = { id: row["id"], name: row["name"], quantity: row["quantity"] }
end

class InventoryApp < Road
  # request_ids # opt-in: expose X-Request-Id on responses and logs (use trust_proxy: true behind a reverse proxy)

  on "/items" do
    get "/:id(int)" do |id|
      row = Inventory.db[:items].where(id:).first
      halt 404, { error: "not_found" } if row.nil?
      Inventory.item_json(row)
    end

    post "" do
      body = json_body
      halt 422, { error: "invalid", fields: { body: "must be a JSON object" } } unless body.is_a?(Hash)
      name = body["name"].is_a?(String) ? body["name"].strip : ""
      quantity = body.key?("quantity") ? body["quantity"] : 0
      fields = {}
      fields[:name] = "is required" if name.empty?
      fields[:quantity] = "must be a whole number, 0 or more" unless quantity.is_a?(Integer) && quantity >= 0
      halt 422, { error: "invalid", fields: } unless fields.empty?
      id = Inventory.db[:items].insert(name:, quantity:)
      status 201
      { id:, name:, quantity: }
    end
  end

  not_found { { error: "not_found" } }
  error { |_e| { error: "internal" } }
end

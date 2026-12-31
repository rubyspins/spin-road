# Build a Booking App

In this guide you'll build `desk`, a small app where guests book seats in workshops. It starts simple and ends
with the question every booking app has to answer: what happens when two people want the last seat?

After reading it, you'll know:

- how to add tables and show them on a page
- how to let some callers in and keep others out
- how to write an operation that either finishes or leaves no trace
- how to test, build and restart the app without losing a booking

If this is your first Road app, read [Getting Started](getting-started.md) first. The finished code is in
[examples/guide](../examples/guide), and [a script](../bin/guide-check) builds this app and checks its answers on
Ruby and natively.

## 1. Create the app

```sh
road new desk
cd desk
bundle install
bundle exec road test
```

The tests pass, so you're starting from something that works. The app has a table of items that we won't use here.

## 2. Say hello

Routes go in the app's class, in `app.rb`:

```ruby
class DeskApp < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  # ...the routes that were already there
end
```

Start the server with `bundle exec road spin-up` and open http://127.0.0.1:4592/hello/Ada.

## 3. Add the tables

A workshop has a title and a number of seats. A booking belongs to a workshop, and each booking gets a confirmation
code. Changes to the database live in migrations, so ask for a new one:

```sh
bundle exec road generate migration create_workshops
```

Fill in the file it made, `db/migrations/002_create_workshops.rb`:

```ruby
Spinoff.migration(2) do |schema|
  schema.create_table(:workshops) do |t|
    t.primary_key :id
    t.string :title, null: false
    t.integer :seats, null: false
  end
  schema.create_table(:bookings) do |t|
    t.primary_key :id
    t.integer :workshop_id, null: false
    t.string :guest, null: false
  end
  schema.add_index(:bookings, %i[workshop_id guest], unique: true)
  schema.create_table(:confirmations) do |t|
    t.primary_key :id
    t.integer :booking_id, null: false
    t.string :code, null: false
  end
end
```

The unique index is a promise from the database: the same guest can't hold two seats in one workshop, whatever
our code does.

```sh
bundle exec road db migrate
```

Running it again is safe. It only applies what the database hasn't seen.

## 4. Show the workshops

A view is an ERB file. Its first line names the values it needs:

```erb
<%# locals: (rows:, q: "") %>
<h1>Workshops</h1>
<% rows.each do |row| %>
<p><%= row["title"] %>: <%= row["seats"] %> seats</p>
<% end %>
<p><a href="<%= "/workshops?q=" + Road.query_component(q) %>">Again</a></p>
```

Save it as `views/workshops.erb`, next to a [`layout.erb`](../examples/guide/views/layout.erb) for the page around
it. `<%= %>` escapes what it prints, so a title with HTML in it stays text. In a link, `Road.query_component` does
the same job for addresses: `鉛` becomes `%E9%89%9B`.

If you prefer Haml or Slim, add `gem "spin-weave"` to the Gemfile and write `.haml` or `.slim` files. All three work in
the same app, and a view in one can call a view in another. In Haml the first line is `-# locals: (rows:, q: "")`, in
Slim `/ locals: (rows:, q: "")`.

Road compiles views into Ruby, in `views.rb`. The development server does it when you save. This does it by hand:

```sh
bundle exec road views
```

Add `require_relative "views"` at the top of `app.rb`, and a route that uses the view:

```ruby
get "/workshops" do
  q = params["q"].to_s
  rows = Desk.db.fetch_all("SELECT id, title, seats FROM workshops WHERE title LIKE ? ORDER BY id", ["%#{q}%"])
  html Views.layout(title: "Workshops") { Views.workshops(rows:, q:) }
end
```

The search text goes in through the `?`, never into the SQL itself. That is what keeps a visitor from writing SQL
for you.

Commit `views.rb`, and run `bundle exec road views --check` in CI: it fails when someone changed a view and forgot
to compile it.

## 5. Decide who gets in

Bookings come from other programs, so they'll use a JSON API with a key. Put its routes under `on "/api"`, and a
`before` block guards them all:

```ruby
on "/api" do
  before do
    key = header("x-api-key")
    halt 401, {error: "sign_in"} if key.nil?
    halt 403, {error: "forbidden"} unless key == Desk.key
  end

  get "/workshops/:id(int)" do |id|
    row = Desk.db[:workshops].where(id:).first
    halt 404, {error: "not_found"} if row.nil?
    {id: row["id"], title: row["title"], seats: row["seats"]}
  end
end
```

The two answers mean different things. 401 says "I don't know who you are", and 403 says "I know, and the answer is
no". `Desk.key` is a small method that reads the key from the environment; you'll find it in the
[finished app](../examples/guide/app.rb).

For people instead of programs, use [accounts and sign-in](authentication.md).

## 6. Book a seat

Now the interesting part. Booking takes several steps: find the workshop, check that there is a seat, save the
booking, save its confirmation. Two things can go wrong:

- Two guests ask for the last seat at the same moment. Both see one seat free, and both get it.
- The booking is saved, but the confirmation fails. The seat is taken by a guest who was never told.

A transaction solves both. Either everything in it happens or nothing does, and with `immediate: true` only one
booking runs at a time.

We'll write it as an operation: a class with one job, which doesn't know about the web.
[`spin-move`](https://github.com/rubyspins/spin-move) helps with that, and `road new` already put it in your
Gemfile. Add `require "spin_move"` and `require "spin_move/spinoff"` to `app.rb`, then:

```ruby
class BookSeat < SpinMove
  extend SpinMove::Spinoff

  def self.call(db, workshop_id, guest, code: "BK")
    transaction(db, immediate: true) do
      workshop = db[:workshops].where(id: workshop_id).first
      next failure(:not_found) if workshop.nil?

      taken = db[:bookings].where(workshop_id:)
      next failure(:duplicate) unless taken.where(guest:).empty?
      next failure(:full) if taken.count >= workshop["seats"]

      booking_id = db[:bookings].insert(workshop_id:, guest:)
      next failure(:confirmation_failed) if code.empty?

      db[:confirmations].insert(booking_id:, code: "#{code}-#{booking_id}")
      success(booking_id)
    end
  end
end
```

Look at the last failure. The booking is already saved when it happens, but a failure undoes everything in
the transaction, so the seat is free again.

The route, inside the `on "/api"` block, turns the result into an answer:

```ruby
post "/workshops/:id(int)/bookings" do |id|
  body = json_body
  guest = body.is_a?(Hash) && body["guest"].is_a?(String) ? body["guest"].strip : ""
  halt 422, {error: "invalid", fields: {guest: "is required"}} if guest.empty?

  result = BookSeat.call(Desk.db, id, guest)
  if result.success?
    status 201
    {id: result.value, workshop_id: id, guest:}
  elsif result.failure == :not_found
    halt 404, {error: "not_found"}
  else
    halt 409, {error: result.failure.to_s}
  end
end
```

| What happened | Status |
| --- | --- |
| Booked | 201 |
| No guest name | 422 |
| No such workshop | 404 |
| Full, already booked, or the confirmation failed | 409 |

Want to email the guest too? Don't send it from the route: if the mail server is slow, so is your app. Save "send this
email" as a row in the same transaction, and let a worker deliver it. The [outbox example](../examples/outbox/README.md)
does exactly that.

## 7. Test it

Because `BookSeat` takes the database as an argument, a test can call it directly, with no server and no HTTP:

```ruby
late = BookSeat.call(Desk.db, 1, "Ada", code: "")
check "late failure", late.failure, :confirmation_failed
check "seat stays open", Desk.db[:bookings].count, 0
```

The [finished test](../examples/guide/test/app_test.rb) covers the routes as well. Run it on Ruby and natively:

```sh
bundle exec road test
```

## 8. Build and restart

```sh
bundle exec road build server.rb -o build/desk
build/desk migrate
PORT=8080 build/desk
```

Book a seat, stop the program with Ctrl-C, start it again and book the same seat. You get a 409: the booking is still
there.

To check that a running app is up, give it a cheap route, `get("/up") { {ok: true} }`, and point your monitoring at it.
[Deploying](deploy-many-apps.md) covers putting the app on a server, and [Running the server](operations.md) what
happens to open requests when it stops.

### In Docker

Build the program in a Linux image and keep the database on a volume:

```sh
docker run -d --name desk --init -v desk-data:/data -e BIND=0.0.0.0 -e PORT=8080 -e DESK_DB=/data/desk.sqlite3 -p 8080:8080 desk:2
```

To update, stop and remove the container, then run the same line with the new image. To go back, run the previous image
on the same volume. That works as long as your migrations only add things: an old program can live with a new column, but
not with a missing one. Docker gives a program 10 seconds to stop, so keep `SHUTDOWN_TIMEOUT` below that.

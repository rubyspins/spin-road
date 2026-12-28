# Guide: one app, from `road new` to a restart

One small app, `desk` (workshops that guests book seats in), built step by step. Every command
below runs in [bin/guide-check](../bin/guide-check) from an empty directory, on CRuby and on the
native binary; its files are in [examples/guide](../examples/guide), its transcript in
[expected.txt](../examples/guide/expected.txt). Install the gems first ([getting-started.md](getting-started.md)).

## 1. Generate

```sh
bundle exec road new desk --source URL && cd desk && bundle install
bundle exec road doctor            # what is missing: Ruby, Spinel, a C compiler, libsqlite3
bundle exec road test              # the starter's test, on CRuby and natively
```

`road new` copies [the starter](../examples/starter) and renames it (`Desk`, `DeskApp`,
`DESK_DB`). Its `items` table stays; the guide ignores it. The first `road test` installs
the pinned Spinel for the native half; `road test --offline` runs CRuby only until then.

## 2. A route

```ruby
class DeskApp < Road
  get("/hello/:name") { |name| text "Hello, #{name}!" }
end
```

`:id(int)` captures an Integer. `/api/workshops/one` is a 404, not a string.

## 3. A table

```sh
bundle exec road generate migration create_workshops   # db/migrations/002_create_workshops.rb
```

Fill in the block ([002_create_workshops.rb](../examples/guide/002_create_workshops.rb)). `road new`
already made 001, so this is 002 and one more `require_relative` in `db/migrations.rb`. For an
app with no migration yet, see [the road command](road-cli.md). `migrate` runs them, and runs
nothing the second time.

## 4. Pages

```sh
bundle exec road views             # views/*.erb -> views.rb
bundle exec road views --check     # exit 1 when views.rb is stale; run it in CI
```

`GET /workshops?q=` lists rows with `db.fetch_all(sql, binds)` and links back with
`Road.query_component(q)`, one key or value at a time (`鉛` becomes `%E9%89%9B`).
See [`road-api.md`](road-api.md#sessions-assets-views).

## 5. Guards and one operation

Branch guards run before the routes under them ([request order](road-api.md#routing-class-level)). For HTML forms that send `POST` with a hidden `_method` field (`PUT`, `PATCH`, or `DELETE`), enable `method_override` on the app so filters, logs and `request_method` see the rewritten method:

```ruby
on "/api" do
  before do
    key = header("x-api-key")
    halt 401, {error: "sign_in"} if key.nil?          # not signed in
    halt 403, {error: "forbidden"} unless key == Desk.key   # signed in with the wrong key
  end
  ...
end
```

Booking is a `SpinMove` operation that takes the database as an argument, so a test calls it
with no HTTP, and the route maps its `Result` to a status. `road new` adds `spin-move` to the
`Gemfile` with `require: false`; code that uses operations requires `"spin_move"` (and
`"spin_move/spinoff"` for transactional rollback):

```ruby
result = BookSeat.call(Desk.db, id, guest)   # success(booking_id) or failure(:not_found, :full, :duplicate, :confirmation_failed)
```

| Outcome | Status |
|---|---|
| booked (`result.success?`) | 201 |
| empty guest | 422 |
| unknown workshop (`:not_found`) | 404 |
| full, duplicate, or confirmation failed | 409 |

The read, booking insert and confirmation insert share one `SpinMove::Spinoff`
`transaction(db, immediate: true)`, so two requests cannot both take the last seat and a
failure result after the first write rolls back both writes so the seat stays available.
Work to do after a booking (an email, a webhook) goes in an
[outbox](../examples/outbox/README.md) row in that same transaction, never in the request.

## 6. Run, restart, deploy

```sh
bundle exec road server                            # CRuby dev server with reload on edit
bundle exec puma -t 1:1 config.ru                  # CRuby: one thread, scale with processes
bundle exec road build server.rb -o build/desk     # native; --timeout SECONDS for a small host
build/desk migrate && PORT=8080 build/desk         # GET /up answers once it is listening
```

Rack takes one request at a time per process ([getting-started.md](getting-started.md#run-it-on-cruby));
limits, the stop deadline and restarts are in [operations.md](operations.md); the
[driver matrix](https://github.com/rubyspins/spinoff/blob/main/docs/contract.md) says what the
database layer promises on each runtime. Bookings survive a restart: the check books, restarts and
gets the same 409.

### Locally in Docker

Build the binary in a Linux image, keep the database on a volume, and give `docker stop` more
time than `SHUTDOWN_TIMEOUT`. A rollback is the previous image tag run on the same volume.
Migrations only add, so the old image still reads the new schema; write one that does not and
roll back the data instead.

```sh
docker run -d --name desk --init -v desk-data:/data -e DESK_DB=/data/desk.sqlite3 -p 8080:8080 desk:2
docker stop desk && docker rm desk                 # restart: stop, then run the same line again
docker run -d --name desk --init -v desk-data:/data -e DESK_DB=/data/desk.sqlite3 -p 8080:8080 desk:1   # rollback
```

`bin/guide-check` does not run this recipe.

# Getting Started

In this guide you'll make a small bookstore app, give it a page of books, test it, and turn it into a
program you can copy to a server. You need to know some Ruby. You don't need to know Road, Rack or Spinel.

After reading it, you'll know:

- how to create a Road app and what is in it
- how routes answer requests
- how to generate a table with pages to edit it
- how to test an app on Ruby and as a native program
- what your code must look like for the compiler to accept it

[A script](../bin/getting-started-check) runs the commands in this guide and checks the answers on Ruby and natively.

## Create the app

Check that `ruby --version` says 3.4 or newer. Then install Road and create the app:

```sh
gem install spin-road
road new bookstore
cd bookstore
road spin-up
```

`road new` only writes files. `road spin-up` does what you'd otherwise do by hand: it installs the gems,
creates the database and starts the server. If something is missing on your
machine, `road doctor` tells you what. After a moment it prints:

```
listening on http://127.0.0.1:4592
```

A new app comes with a small table of items, so there is something to talk to. Leave the server running,
and add an item from another terminal:

```sh
curl -X POST -H 'content-type: application/json' -d '{"name":"Pen","quantity":3}' http://127.0.0.1:4592/items
```

```json
{"id":1,"name":"Pen","quantity":3}
```

That's your app: it read the JSON, saved a row and answered. Stop the server with Ctrl-C whenever you like;
the item stays in the database.

### What's in the folder

| File | What it's for |
| --- | --- |
| `app.rb` | The app: its routes and its database connection. You'll spend most of your time here |
| `server.rb` | Where the program starts, and its commands, such as `serve` and `migrate` |
| `config.ru` | Lets Puma and other Rack servers run the app |
| `db/migrations/` | Changes to the database, one file each |
| `test/` | The tests |
| `bin/check` | Runs the tests on Ruby and natively |

## Write a route

Open `app.rb`, find `class BookstoreApp < Road`, and add a route just inside it:

```ruby
class BookstoreApp < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  # ...the routes that were already there
end
```

Save the file. The server notices and reloads, so you can open http://127.0.0.1:4592/hello/Ada right away
and read "Hello, Ada!".

`:name` matches one part of the address and hands it to the block. If you want a number, say so:
`"/books/:id(int)"` gives the block an Integer, and `/books/abc` is simply not found.

What the block does decides the answer. Here are the ones you'll use most:

```ruby
get "/price/:id(int)" do |id|
  halt 404, {error: "not_found"} unless id == 1  # stop here, with this answer
  {id: id, price: 1200}                          # a Hash is sent as JSON
end

post "/photos" do
  photo = upload("photo") or halt 422, {error: "photo is required"}
  photo.save_as("uploads/#{photo.filename}")     # big files never fill the memory
  status 201
  {saved: photo.filename, bytes: photo.size}
end
```

`text`, `halt`, `status`, `params`, `redirect` and the others are all listed in the [app API](road-api.md).

## Add a page of books

You could write the table, the model, the pages and the tests yourself. Road can also write a first version
for you:

```sh
bundle exec road generate resource book title:string author:string --html
bundle exec road db migrate
```

The first command creates the files and lists each one. The second creates the table. If the server isn't
running, start it again with `road spin-up`, then open http://127.0.0.1:4592/books and add a book.

These files are now yours. `routes/books.rb` holds the routes, `models/book.rb` says what a valid book is, and
`views/books/` has the pages. Edit any of them and reload the page to see the change.

> **Anyone can add and delete books for now.** If only some people should, run
> `bundle exec road generate authentication` and follow
> [Accounts and sign-in](authentication.md).

## Test it

```sh
bundle exec road test
```

```
ruby:   app_test: all checks pass
ruby:   books_test: all checks pass
build:  build/bookstore (6611 KiB, 48.9s, spinel 05ddecd76)
native: app_test: all checks pass
native: books_test: all checks pass
```

Each test runs twice: on Ruby, then compiled. You develop on one and deploy the other, so you want to hear
about a difference here and not from a customer.

The first run also downloads and builds the compiler, once per machine. To skip the native half for now, use
`road test --offline`.

## Build the native binary

```sh
bundle exec road build server.rb -o build/bookstore
build/bookstore migrate
PORT=8080 build/bookstore
```

`build/bookstore` is the whole app: the server, your code and the gems it uses. `migrate` brings the database up
to date and exits. Without a command, the program serves until you stop it.

You set it up through environment variables. These are the ones to know first:

| Variable | Default | Meaning |
| --- | --- | --- |
| `BIND`, `PORT` | `127.0.0.1`, `4592` | Where it listens |
| `WORKERS` | 1 | Processes that serve requests |
| `MAX_BODY` | 65536 (64 KiB) | The biggest request it accepts, in bytes. Raise it for uploads |
| `SPOOL_AT` | 1 MiB | Request bodies bigger than this wait in a file, not in memory |
| `IDLE_TIMEOUT` | 10 | Seconds before it closes an unused connection |
| `SHUTDOWN_TIMEOUT` | 5 | Seconds that running requests get to finish when you stop it |

Build on the same operating system and processor as your server. [Deploying](deploy-many-apps.md) takes it from
there.

## Run it on CRuby

`road spin-up` and `road server` are made for development. To run the app on Ruby in production, use any Rack
server with one thread per process, and add processes when you need more:

```sh
RUBYOPT=--enable-frozen-string-literal bundle exec puma -t 1:1 -w 4 -p 4593 config.ru
```

The option freezes string literals, as Spinel does and as `road server` and `road test` do for you. No file needs a
`# frozen_string_literal: true` comment.

Once the app has HTML forms or sessions, set a shared `SESSION_SECRET` (at least 32 bytes) in the environment
before starting multiple workers; otherwise each worker invents its own secret and session or CSRF cookies fail
when a request lands on another worker.

Why one thread? Road keeps requests in different threads apart, but it can't do that for your database
connection or your own global state.

## What Spinel needs from app code

Ruby lets a program change itself while it runs. A compiler has to know the whole program beforehand, so a few
habits have to go:

- **Don't change a string literal.** `text = "a"; text << "b"` raises `FrozenError`. Start with `+"a"` or `String.new`.
- **Require files by name.** `require_relative "models/book"` works. A `require` of a computed path doesn't.
- **Don't write methods at run time:** no `define_method`, `method_missing`, `instance_exec`, or `send` with a
  computed name.
- **Give different methods different names.** Spinel works out argument types for all methods with the same name
  together. If two of them take different kinds of arguments, rename one.
- **Don't mix Strings and Regexps** as the argument of the same call. Compare strings directly where you can.
- **Don't `yield` inside a `fork` block.**
- **Keep Ruby-only code in the `else`** of `if RUBY_ENGINE == "spinel"`.

You don't have to memorize them. The compiler stops at code it can't handle, and `road test` catches the rest.

## Other ways to set up

**Your own Gemfile.** `road new` writes one for you. For an existing project:

```ruby
source "https://rubygems.org"

gem "spin-road"
gem "spin-off", "~> 0.17.4"                 # for SQLite and models
gem "spin-move", "~> 0.1.0", require: false # for operations: require "spin_move" where you use them
gem "rack", "~> 3.2"
gem "puma"
```

Each Road release is tested with one minor version of spin-off, so update the two together.
[examples/installed](../examples/installed) is the smallest complete app that uses both.

**A JavaScript frontend.** Install the `spin-solid` gem and run `road new bookstore --frontend solid` for a Solid
app beside your Road API.

**Your own compiler.** Road downloads the exact Spinel commit it was tested with, from
[our fork](https://github.com/rubyspins/spinel), into `~/.cache/spin-road`, and refuses any other. Set
`SPINEL_ROOT` to use your own checkout of that commit, or pass `--offline` to never download.

**Your own gem server.** `road new bookstore --source URL` takes the gems from there.

## Next

- [Build a booking app](guide.md) shows how to keep two people from getting the same last seat.
- [The road command](road-cli.md) lists everything `road` can do.

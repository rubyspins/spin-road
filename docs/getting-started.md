# Getting Started

## Install

Road needs Ruby 3.3 or newer. Both gems are on RubyGems:

```ruby
source "https://rubygems.org"

gem "spin-road"
gem "spin-off", ">= 0.8.3", "< 0.12"  # only for Road::SQLite or Spinoff datasets
gem "rack", "~> 3.2"                  # to run on CRuby, with a server such as puma
gem "puma"
```

To create and start a new app in local development:

```sh
gem install spin-road
road new bookstore
cd bookstore
road spin-up
```

`road new` stays offline and only writes the app; `road spin-up` checks the bundle, runs pending
development migrations and starts the CRuby dev server (`road server` starts an already prepared
app). For a Solid 2 + Civet frontend alongside the Road API, install the optional `spin-solid` gem
and run `road new bookstore --frontend solid`. For a trusted existing checkout with Road installed,
run `road spin-up` in the project root.

`road new` writes a Gemfile that asks for exactly the
road that ran it. Its `--source URL` takes both gems from a gem server you run instead (a
directory made by `gem generate_index` works, as `file://` or over HTTP).

`bin/package` in each repository builds the committed HEAD of main as `VERSION.N.gSHA`, with
the same bytes every time, and prints its sha256. A release version is built only from its
tag. The tags also work as git sources:
`gem "spin-road", git: "https://github.com/rubyspins/spin-road.git", tag: "v0.7.1"`.

Older releases fall short natively: before 0.8.3
a write refused with "database is locked" could leave the connection unable to write
after the lock was gone, before 0.8.2 a build that also loads `net/http` or `uri` was
refused, and 0.2.0, the release Road pinned before, has no migrations. Without spin-off, `require "road/sqlite"` raises a LoadError that names the gem.

[examples/starter](../examples/starter) is the app to start from: an inventory service
with a migration, GET and POST, explicit errors, a test that runs on both runtimes and a
`bin/check`. `bundle exec road new NAME` copies it under your app's name, and
`road generate migration NAME` adds the next migration ([the road command](road-cli.md)). [examples/installed](../examples/installed)
is the smallest app using both gems. Copy its three
files into a directory with the Gemfile above, then:

```sh
bundle install
bundle info spin-road
bundle info spin-off
bundle exec ruby server.rb migrate
bundle exec puma -t 1:1 -b tcp://127.0.0.1:4593 config.ru
curl -s -X POST -H 'content-type: application/json' -d '{"title":"First"}' http://127.0.0.1:4593/notes

bundle exec road build server.rb -o build/app
build/app migrate
PORT=4593 build/app serve           # BIND defaults to 127.0.0.1
```

The first native build installs Spinel from [our fork](https://github.com/rubyspins/spinel)
at the commit in `Road::SPINEL` into `~/.cache/spin-road`, once per machine. Pass
`--offline` to refuse instead, or set `SPINEL_ROOT` to your own checkout at that commit.
`road build` refuses any other revision, because that is the one each Road release is verified on.

## A first app

```ruby
# app.rb
require "road"

class App < Road
  default_headers "x-content-type-options" => "nosniff"
  log_requests                                 # GET /hello/Ada 200 0.120ms

  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  on "/api" do
    get "/posts/:id(int)" do |id|              # id is an Integer
      halt 404, {error: "not_found"} unless id == 1
      {id: id, title: "First post"}            # returned Hashes are JSON
    end

    post "/photos" do
      photo = upload("photo") or halt 422, {error: "photo is required"}
      photo.save_as("uploads/#{photo.filename}") # big files stream through temp files
      status 201
      {saved: photo.filename, bytes: photo.size}
    end
  end

  not_found { {error: "Not found"} }
  error { |e| {error: "Internal server error"} }
end
```

Route blocks are written in the class body, so the helpers (`params`, `json_body`,
`header`, `text`, `json`, `status`, `halt`, `redirect`...) are class methods that act on
the request in flight. [road-api.md](road-api.md) lists them all.

## Run it on CRuby

```ruby
# config.ru
require_relative "app"
run App
```

```sh
bundle exec rackup -p 4593
curl http://127.0.0.1:4593/hello/Ada
```

Run one thread per process, as the native server does, and scale with processes:

```sh
bundle exec puma -t 1:1 -w 4 -p 4593 config.ru   # or any forking server
```

On CRuby each Rack call keeps its own request context, so overlapping threads or a
route that calls another app never see each other's request (`probes/rack/isolation.rb`).
That covers Road's router and helpers only. Your database connections and
application state still assume one request at a time per process, so keep one thread.

## Build the native binary

The entry file is the app's whole program. `migrate` brings the database up to date and
exits; `serve` (the default) serves until SIGTERM:

```ruby
# server.rb
require_relative "app"
require "road/server"

case ARGV.empty? ? "serve" : ARGV[0]
when "migrate" then nil                        # e.g. Spinoff::Migrator.run(db, MIGRATIONS)
when "serve" then Road::Server.from_env(App.handler).run
else
  $stderr.puts "usage: app [migrate|serve]"
  exit 2
end
```

```sh
bundle exec road build server.rb -o build/app
build/app migrate
PORT=8080 WORKERS=1 MAX_BODY=10485760 build/app
```

The server reads `BIND` (127.0.0.1), `PORT`, `WORKERS` (1), `IDLE_TIMEOUT` (10 s),
`MAX_BODY` (64 KiB), `SPOOL_AT` (1 MiB) and `SHUTDOWN_TIMEOUT` (5 s) from the environment.
SIGTERM stops it gracefully within `SHUTDOWN_TIMEOUT`; [operations.md](operations.md)
says what finishes, what is cancelled and how restarts behave. Keep a buffering proxy
such as nginx in front of it; [deploy-many-apps.md](deploy-many-apps.md) has the systemd
unit and the rest of the deploy.

## What Spinel needs from app code

Road follows Spinel's compiler contract, and app code compiled with it must too: literal
`require`s, no `define_method`, `method_missing`, `instance_exec` or computed `send`, and
blocks kept in plain instance variables of concrete classes. Methods with the same name
are typed together across classes, so give methods that take different kinds of
arguments different names. Also:

- Match strings by byte or index where you can, and never pass a Regexp at a call site that
  elsewhere gets a String.
- Don't `yield` inside a `fork` block.
- In `if RUBY_ENGINE == "spinel" ... else ... end`, the CRuby path goes in the `else`.
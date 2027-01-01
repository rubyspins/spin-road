<p align="center">
  <img src="docs/assets/spin-road-logo.png" alt="Spin Road" width="160">
</p>

# Spin Road

Road is a small web framework for Ruby. You write and test your app in ordinary Ruby, and when it is
ready, [Spinel](https://github.com/matz/spinel) compiles the same code into one native program. Copy that
file to a server and run it: the server needs no Ruby and no gems.

```ruby
# app.rb
require "road"

class App < Road
  get "/hello/:name" do |name|
    text "Hello, #{name}!"
  end

  get "/posts/:id(int)" do |id|
    halt 404, {error: "not_found"} unless id == 1
    {id: id, title: "First post"} # a Hash is sent as JSON
  end
end
```

If you know Sinatra or Roda, you can already read this. Road keeps their feel, but leaves out the
metaprogramming that a compiler can't follow.

## Start an app

You need Ruby 3.4 or newer.

```sh
gem install spin-road
road new bookstore
cd bookstore
road spin-up
```

`road spin-up` installs the gems, prepares the database and starts a server that reloads as you edit.
[Getting Started](docs/getting-started.md) goes on from here: your first route, a page backed by a table,
a test, and the finished program. Add `--check-native` to `road spin-up` to check native builds
in the background while CRuby serves requests. See the [CLI guide](docs/road-cli.md#road-server) for native search paths.

Road is still experimental. Until 1.0, a minor release may change the API, and the
[changelog](CHANGELOG.md) says what to do about it.

## What you can build with it

- **Pages and JSON APIs.** Routes, filters, forms, file uploads, and ERB, Haml or Slim views compiled ahead of time.
- **Apps people sign in to.** `road generate authentication` writes the sign-up and sign-in pages into
  your app, where you can change them. [Sessions](docs/sessions.md) and protection against forged forms
  are part of Road.
- **Apps that keep data.** `road generate resource book title:string --html` gives you a table, a model,
  pages and tests, on SQLite through [Spinoff](https://github.com/rubyspins/spinoff).
- **Live pages.** WebSockets, server-sent events, and Action Cable's protocol.
- **Many small apps on one small server.** A native app needs about 7 MB of memory
  ([measured](docs/deploy-many-apps.md#memory)).

You can trust that what works in development works in production: each feature has a check that runs on
Ruby and as a native program, and the two answers must be the same, byte for byte.

## Add Road to a project you have

```sh
bundle add spin-road                        # then require "road"
bundle add spin-off --version "~> 0.17.0"   # only for SQLite (road/sqlite)
```

With the `app.rb` above, one more file starts the server:

```ruby
# server.rb
require_relative "app"
require "road/server"

Road::Server.from_env(App.handler).run
```

Run it with Ruby while you work, then build it. Both listen on http://127.0.0.1:4592 unless you set `PORT`.

```sh
bundle exec ruby --enable-frozen-string-literal server.rb # literals are frozen, as in the build

bundle exec road build server.rb -o build/app
build/app
```

The first build also downloads and builds the compiler, once per machine, so give it a few minutes. Road
uses available gem signatures by default. Pass `--no-rbs` to skip automatic signatures.
Road is also a Rack app: `run App` in a `config.ru` works with Puma and the rest.

## Where to go next

- [Getting Started](docs/getting-started.md): from an empty folder to a running program
- [Build a booking app](docs/guide.md): tables, pages, access rules, and two people wanting the last seat
- [Accounts and sign-in](docs/authentication.md), also for people coming from a Rails app
- [App API](docs/road-api.md): quick reference linking to guides on routing, requests, caching, live pages, workers, and testing
- [Coming from Sinatra or Roda](docs/coming-from-sinatra-or-roda.md): what matches, what differs, and replacing Rack middleware
- [Deploying](docs/deploy-many-apps.md) and [running the server](docs/operations.md)
- [Benchmarks](docs/benchmarks.md) against Rails, Sinatra, Hanami and Roda
- [All documentation](docs/README.md)

To work on Road itself, start with [Developing](DEVELOPING.md).

## Why "Spin Road"?

This project started as an attempt to port a Ruby [Roda](https://roda.jeremyevans.net) app to
[Spinel](https://github.com/matz/spinel). Roda wasn't compatible with Spinel, so we rebuilt the
parts we loved into a small new library. **Road** is a play on **Roda** and **Rails**—because you
end up on the road when you go off rails.

Adding **Spin** was purely about grouping our gems under the `spin-` prefix. Discovering afterward
that [**Spin Road**](https://www.tfu.info/1992/Autobot/Flash/flash.htm) is an actual 1992 G1
Autobot Turbomaster—fast, modular, and red—was an accidental naming blessing (no affiliation, just
serendipity). The character's motto fits the framework a little too well:

> *"Don't blink, I was that blur on the horizon."*

![Spin Road](docs/assets/spin-road-banner.png)

## License

MIT; see [LICENSE](LICENSE).

<p align="center">
  <img src="docs/assets/spin-road-logo.png" alt="Spin Road" width="160">
</p>

<h1 align="center">Spin Road</h1>

<p align="center">
  A small Ruby web framework. Write ordinary Ruby, ship one native program.
</p>

<p align="center">
  <a href="https://rubyspins.org/spin-road/">Website</a> ·
  <a href="docs/getting-started.md">Getting Started</a> ·
  <a href="docs/README.md">Guides</a> ·
  <a href="https://rubyspins.org/api/spin-road/">API</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

Here is a live chat in one file:

```ruby
# app.rb
require "road"
require "road/events"

class Chat < Road
  on "/rooms/:id(int)" do
    get "live" do |id|
      events { |stream| stream.subscribe "room:#{id}" }
    end

    post "messages" do |id|
      message = params["message"].to_s.strip
      halt 422, {error: "Say hello"} if message.empty?

      Road.broadcast "room:#{id}", message, event: "chat"
      {room: id, message: message} # a Hash is sent as JSON
    end
  end
end
```

It reads like Sinatra and routes like Roda, without the metaprogramming that a compiler can't follow. So you develop on
Ruby with live reload, and [Spinel](https://github.com/matz/spinel) compiles the same code into one file for your server.

- **Nothing to install on the server.** It needs no Ruby and no gems. A small app uses [about 7 MB of memory](docs/deploy-many-apps.md#memory).
- **The same answers in production.** Every feature is checked on Ruby and as a native program, byte for byte.
- **Fast on Ruby, faster compiled.** See the [benchmarks](docs/benchmarks.md) against Rails, Sinatra, Hanami and Roda.

Road is young. Until 1.0, a minor release may change the API, and the [changelog](CHANGELOG.md) says what to do about it.

## Start an app

You need Ruby 3.4 or newer.

```sh
gem install spin-road
road new bookstore
cd bookstore
road spin-up
```

The app is now running with a database, and reloads as you edit. These commands take you the rest of the way:

| Command | What you get |
| --- | --- |
| `road generate resource book title:string --html` | A table, a model, pages and tests |
| `road generate authentication` | Sign-up and sign-in pages, in your app, for you to change |
| `road profile` | The slow routes and repeated queries, while you use the app |
| `road verify` | Every check, on Ruby and as a native program |
| `road build server.rb -o build/bookstore` | The program to copy to your server |

Inside an app, start them with `bundle exec`. The first native build also builds the compiler, once per machine, so give it
a few minutes. `road new bookstore --ci --docker` adds a GitHub workflow and a `Dockerfile`.

## What's built in

| | |
| --- | --- |
| **[Routes](docs/routing.md)** | Typed parameters, filters, named routes, CORS, rate limits |
| **[Pages and JSON](docs/requests-and-responses.md)** | Forms, uploads, translations, and ERB, Haml or Slim views compiled ahead of time |
| **[Accounts](docs/authentication.md)** | Sign-in, password reset, confirmed addresses, two-factor codes |
| **[Sessions](docs/sessions.md)** | Signed cookies or SQLite, and protection against forged forms |
| **[Live pages](docs/live-pages.md)** | Server-sent events, WebSockets, Action Cable's protocol |
| **[Caching](docs/caching.md)** | Pages, fragments and files, compressed and kept in memory |
| **[Background work](docs/workers-and-commands.md)** | Scheduled jobs, workers, and commands for your program |
| **Database** | SQLite, with models and migrations from [Spinoff](https://github.com/rubyspins/spinoff) |

## Add Road to a project you have

```sh
bundle add spin-road
bundle add spin-off --version "~> 0.17.4"   # only for SQLite
```

With the `app.rb` above, one more file starts the server:

```ruby
# server.rb
require_relative "app"
require "road/server"

Road::Server.from_env(Chat.handler).run
```

```sh
bundle exec road server                      # on Ruby, at http://127.0.0.1:4592
bundle exec road build server.rb -o build/chat
build/chat                                   # the same app, without Ruby
```

Road is a Rack app too: `run Chat` in a `config.ru` works with Puma and the rest.

## Learn more

- [Getting Started](docs/getting-started.md): from an empty folder to a running program
- [Build a booking app](docs/guide.md): tables, pages, access rules, and two people wanting the last seat
- [Coming from Sinatra or Roda](docs/coming-from-sinatra-or-roda.md): what matches and what differs
- [Deploying](docs/deploy-many-apps.md), [containers](docs/containers.md), and what to check [before you launch](docs/launch.md)
- [All guides](docs/README.md), and [how to work on Road itself](DEVELOPING.md)

## Why "Spin Road"?

It began as an attempt to compile a [Roda](https://roda.jeremyevans.net) app with Spinel. Roda itself didn't compile, so we
rebuilt the parts we loved. When you go off the Rails, you end up on the Road. Then our gems got their `spin-` prefix, and by
pure chance [Spin Road](https://www.tfu.info/1992/Autobot/Flash/flash.htm) is also a 1992 Autobot with a fitting motto:
*"Don't blink, I was that blur on the horizon."* (No affiliation.)

![Spin Road](docs/assets/spin-road-banner.png)

## License

[MIT](LICENSE)

# Changelog

Road follows [Semantic Versioning](https://semver.org). The version lives in
`lib/road/version.rb` as `Road::VERSION`, and each release is a `vX.Y.Z` git tag. Before
1.0.0 a minor release may break the app-facing API; from 1.0.0 only a major release may.

Every PR adds its lines under Unreleased. `bin/release X.Y.Z` turns Unreleased into a
release (see [DEVELOPING.md](DEVELOPING.md#versioning-and-releases)), and `bin/probe` fails when
`Road::VERSION` and the newest release here disagree.

## [Unreleased]

### Fixed

- A route with optional parts, mounted under a prefix with parameters such as `mount "/shops/:id(int)", Shop`, gave its block the wrong values.

### Added

- [Controllers](docs/controllers.md) in the style of Rails, with `require "road/controllers"`: `resources` and `to: "books#index"`, `before_action`, `params.expect`, `render`, `redirect_to`, `rescue_from`, and views that read `@book`. With `param: "id(int)"`, `params[:id]` is an Integer and `/books/x` a 404. They go beside routes with blocks. A missing action or hook stops the app when it starts.
- `road generate resource --controller` writes a controller in place of routes with blocks: a JSON API, or pages and forms with `--html`. It goes with `--access`, `--filter` and `--sort`.
- [Recipes for controllers](docs/recipes-controllers.md): the recipes page for an app whose routes are controllers.
- `road routes` shows the controller and action of a route, as `action` in `--json`.

### Changed

- `docs/recipes.md` has recipes for changing tables that have rows, partial and dropped indexes, many-to-many, lists that only their members see, and testing an upgrade. `AGENTS.md` names the section for each task: update yours with `bundle exec road agents`.
- `Road::SPINEL` moves from `05ddecd760` to `e84d31d25e`. Among its fixes: a `send` with a computed name calls the object's own method, not one with the same name outside any class.
- Road needs Spinoff 0.17.4, whose models take a controller's params as they are. Run `bundle update spin-off`.

## [0.21.1] - 2027-01-02

### Fixed

- `road verify` gives native builds the time of its stage, 1800 seconds or `--timeout`. Each build still stopped after 180 seconds, so a slow machine failed whatever `--timeout` said. `ROAD_BUILD_TIMEOUT` still sets a limit for each build.
- A stage that `road verify` stops no longer leaves the compiler running.

## [0.21.0] - 2027-01-02

### Added

- On CRuby, Road warns when a route returns a String and sends nothing, as Sinatra and Roda apps do: use `text` or `html`. The answer itself is unchanged: 200 with an empty body.
- `road profile` runs the app in development and, when you stop it, shows each route's time and number of queries, and the line of a query that repeats in a loop. It needs the [spin-profiler](https://github.com/rubyspins/spin-profiler) gem in the `development` group, and no change to the app.
- `road new --ci` adds a GitHub Actions workflow that runs `road verify`, and `road new --docker` a `Dockerfile` for an image with only the native program: [Run it in a container](docs/containers.md). Neither deploys anything.
- `road agents` brings `AGENTS.md`, which tells coding agents what to run and read, up to date with the installed Road, and adds it to an app without one. It changes only the part between its two markers, which new apps have too. `--check` is for CI, and `road doctor` warns when that part is old. [road agents](docs/road-cli.md#road-agents) explains it.
- `road routes` shows the file and line of each route, in mounted apps too. `--json` has them as `file` and `line`.
- `road verify` has a new stage, `sql`, which fails when a computed value is part of the SQL text given to Spinoff, and names the file and line. Constants are fine. [road verify](docs/road-cli.md#road-verify) shows what it finds.
- [Recipes](docs/recipes.md): one page of tested code for routes, JSON, queries, transactions, migrations, CSV and tests. The `AGENTS.md` of an app sends coding agents there first, so that they read less.

### Changed

- **Upgrading:** once the app uses this version, run `bundle exec road agents`. An `AGENTS.md` that you never changed is replaced, and in any other Road adds its part at the end.
- `road server`, `road db`, `road verify` and `road test` start Ruby with `--enable-frozen-string-literal`, as Spinel compiles every app. Changing a string literal now raises `FrozenError` on Ruby too, not first in the native build. A new app's `bin/check` does the same.
- The README of a new app is shorter and uses `road test` and `road build`, which install the compiler by themselves.
- **Upgrading:** if the app or one of its gems changes a literal, build that string with `+"text"` or `String.new`. To go back while you fix it, set `RUBYOPT=--disable-frozen-string-literal`. In production on CRuby, set `RUBYOPT=--enable-frozen-string-literal` yourself: [Run it on CRuby](docs/getting-started.md#run-it-on-cruby).

### Fixed

- The native server keeps to `SHUTDOWN_TIMEOUT` while it writes a large chunk of a stream to a slow client. It used to finish the chunk first.
- With `road/threads`, a stream cut off at `SHUTDOWN_TIMEOUT` runs its `ensure` blocks before the worker exits, which waits up to half a second for them.
- With `WORKERS`, a burst of new connections is shared evenly on machines where a short sleep lasts far longer than asked, as on some virtual machines. One worker could take over half of them.

## [0.20.2] - 2027-01-01

### Added

- A new guide, [Before you launch](docs/launch.md): who may open what, settings, HTTPS, backups, and what to try from outside. The `AGENTS.md` of a new app names it.

### Fixed

- On Linux, `WRITE_TIMEOUT` no longer cuts off a slow client that is still reading. Linux reports a socket writable only once about a third of its send buffer is free, so a large response or stream could end early. Road now tries the write once more, and closes the connection only if the client has taken nothing.

## [0.20.1] - 2027-01-01

### Changed

- The `AGENTS.md` of a new app names Spinoff's guides, and lists what Rails and Sinatra developers write that Road does differently, such as a route that returns a String. Apps you already have keep theirs.

### Fixed

- A client that still sends while Road closes its WebSocket gets everything sent before the close, and the close frame. Its message could reach a socket already closed, and the system then reset the connection and dropped what the client had not read. Road now waits for the client to hang up, for 5 seconds without a message and 30 at most.

## [0.20.0] - 2027-01-01

### Added

- A view can pass a block of HTML to another: `<%== Views.card(title: "New") do %>…<% end %>`, which `card` inserts with `<%= yield %>`.
- Views can be Haml or Slim files beside the ERB ones, with the [spin-weave](https://github.com/rubyspins/spin-weave) gem in the Gemfile. `road views` compiles them all into `views.rb`, and the native binary needs neither gem. `road server` recompiles them when you save.
- `road generate email-confirmation` emails new accounts a link that confirms their address, and `EmailConfirmation.require_confirmed` closes pages until they do. [Confirmed addresses](docs/authentication.md#confirmed-addresses) shows it.
- `road generate two-factor` lets people protect their account with codes from an authenticator app, and gives them recovery codes. [Two-factor sign-in](docs/authentication.md#two-factor-sign-in) shows it.
- `road generate resource` takes `--access signed-in`, or `--access owner` so that people see and change their own records only. Without it, routes are open to everyone, as before. [Who may use it](docs/road-cli.md#road-generate-resource) lists the choices.
- `road generate resource` takes `--filter` and `--sort`, with the fields that people may narrow and order the list by, as in `?published=true&sort=-title`. Other orders get a 422. [Filters and order](docs/pagination.md#filters-and-order) shows it.
- `road verify` checks a whole app in one run: gems, migrations, models, generated files, frontend, and the tests on Ruby and natively. It says what to do about each thing that did not pass, and a check that did not run never counts as a pass. `--json` prints it for scripts and agents. [road verify](docs/road-cli.md#road-verify) explains it.
- `road emails` shows every email an app sends, without sending any. [Look at the emails](docs/authentication.md#look-at-the-emails) says how to add your own.
- The gem contains its guides, in `docs/`, so people and agents can read the ones for the installed version offline. The `AGENTS.md` of a new app says which to read and which command to run for each task. Apps you already have keep theirs.

### Fixed

- A view can write `<%= "new" if admin %>`. `road views` refused a modifier, and a Ruby comment, in an output tag.
- On a machine without OpenSSL's headers, apps with accounts failed to compile without saying why, also after the headers were installed. `road setup`, `road doctor` and the failed build now name the package to install, and running `road setup` again repairs the compiler.
- An app's `bin/check` no longer says that there is no compiler when only `SPINEL_ROOT` is not set. This is for new apps.

## [0.19.1] - 2026-12-31

### Fixed

- **`road test` no longer deletes your database.** The generated tests deleted and rebuilt the file named in the app's database variable, such as `BOOKSTORE_DB`, when it was set. `road test` now hides the variable from them, and new tests never read it. In an app you already have, `bin/check` and single tests still do: in each file in `test/`, change `path = ENV.fetch("BOOKSTORE_DB", "build/test.sqlite3")` to `path = "build/test.sqlite3"`, keeping the file's own name.

## [0.19.0] - 2026-12-31

### Added

- `road/pagination`, for lists in pages: `page_number` reads `?page=2` safely, `page_href` and `query_with` write links that keep the other parameters, and `link_pages` sets the `Link` header of an API. The new guide, [Lists in pages](docs/pagination.md), shows them with Spinoff's `page` and `after`.
- A new guide, [Time zones and text](docs/time-and-text.md): local times in the browser or on the server, "3 hours ago", and shortened, wrapped and plural text.
- `road server --check-native` checks pinned Spinel builds in the background while CRuby serves the app. It coalesces edits, discards obsolete build results and reports compiler errors with the last successful check. `road spin-up --check-native` prepares the compiler and enables the same watcher. Both accept repeatable `--gem NAME` and `-I DIR` flags for native search paths.
- `road routes` lists an app's routes with their names, mounted ones included. `--json` prints them as JSON.
- `road db seed` runs the app's `db/seeds.rb` to fill a development database. It refuses in production, and no other command runs it.
- `road generate password-reset` adds a "Forgot your password?" page to an app with accounts. It emails a link that works once, for 15 minutes, through `spin-mail` and `spin-jobs`. [Forgotten passwords](docs/authentication.md#forgotten-passwords) shows how to set up email.

### Changed

- Every response carries `x-frame-options: SAMEORIGIN` and `x-content-type-options: nosniff`, so apps no longer set them by hand. `default_headers` replaces them, and a `nil` value removes one.
- **Upgrading:** an app that other sites show in a frame needs `default_headers "x-frame-options" => nil`.
- `road generate resource` shows 25 records a page, with Previous and Next links, or a `Link` header in JSON. It loaded the whole table before.
- `road/sqlite` supports spin-off 0.17: move to `gem "spin-off", "~> 0.17.0"`. `road new` asks for it.

### Fixed

- `road paths` takes the app that mounts the others, instead of asking for `--app` when a mounted app has named routes too.

## [0.18.2] - 2026-12-31

- The gem's files have no `# frozen_string_literal: true`: run Ruby with `--enable-frozen-string-literal` to freeze string literals, as Spinel does. Neither do the models that `road generate model` writes.

## [0.18.1] - 2026-12-31

### Changed

- `Road::SPINEL` moves from `d0ddee02ac` to `05ddecd760`: matz/spinel of 2026-12-31 and our later fixes, among them typed `Process.wait2` answers and tables of String rows.

## [0.18.0] - 2026-12-29

### Added

- `ROAD_BUILD_TIMEOUT` sets the default compile budget for `road build` and `road-build` in whole seconds (`--timeout SECONDS` still takes precedence).
- `road doctor --json` prints the checks as one JSON document, each with an ID that stays the same. With the optional `spin-doctor` gem in the bundle, `road doctor` adds its checks of the project, and `road spin-up` stops at the ones that fail.

### Changed

- Needs Ruby 3.4 or later. Ruby 3.3 reaches the end of its life in March 2027.
- Split `docs/road-api.md` into focused guides ([routing](docs/routing.md), [requests and responses](docs/requests-and-responses.md), [caching](docs/caching.md), [live pages](docs/live-pages.md), [workers and commands](docs/workers-and-commands.md), [testing](docs/testing.md), and [coming from Sinatra or Roda](docs/coming-from-sinatra-or-roda.md)) with `docs/road-api.md` as a one-line-per-helper reference index, and moved Spinel API refusal notes to [DEVELOPING.md](DEVELOPING.md#refusals-that-shaped-the-api).
- `Road::Upload#save_as`: creates missing parent directories automatically before saving the file.
- `road build` passes gem `sig/` directories (`spin-road`, `spin-off`, `spin-move` and `--gem` gems that ship `.rbs` files) to Spinel as `--rbs`, deduplicated against `spin flags` and compiler flags after `--`. `--no-rbs` skips automatic signatures, including those from `spin flags`, while keeping explicit compiler arguments.

### Fixed

- On Ruby 4.1, `road build` and `road test` no longer refuse an app because its `config.ru` "cannot be parsed here (no prism)". The gem now depends on `prism`, which Ruby 4.1 no longer includes by default.
- `docs/getting-started.md` no longer claims `road generate authentication` must run before `road generate resource --html`; both orders work, verified by `bin/getting-started-check`.
- `road/page_cache`: `cached_page` works in apps without `sessions` or `server_sessions`, instead of raising `ArgumentError` on the session check.
- Reduced native type widenings across `Road` and `Road::Server` (`Server.active`, `Road.observing?`/`dispatching?`, `ClosedFds#take`, `parse_single_range`, `plain_ip`, `ThreadContext#current`, `run_tick`, and `supervise`) and cleared the `Road.on` / `Road.default_headers` `--rbs` return-type warnings in `sig/road.rbs`.

## [0.17.1] - 2026-12-29

### Changed

- `Road::SPINEL` moves from `1a2e31e8db` to `d0ddee02ac`: matz/spinel of 2026-12-28 and our later fixes, among them REXML prefixes declared after their use in the same tag.

## [0.17.0] - 2026-12-29

### Added

- `road generate authentication` adds accounts, with pages to sign up, sign in, sign out and change the password ([guide](docs/authentication.md)). `--no-sign-up` leaves out public sign-up.
- `road/bcrypt`: people from a Rails app sign in with their old password, and get one of Road's own digests as they do ([guide](docs/authentication.md#coming-from-rails)).
- `Road::Password.refuse(password)`: the answer for an account that does not exist, after the work of a wrong password.
- `req.route_pattern`: the matched route as the app wrote it, for logs and error reports.
- `road new` includes `gem "spin-move", "~> 0.1.0", require: false` (`Road::SPIN_MOVE`) in generated Gemfiles so operations load only when required, and `road build` adds `spin-move`'s lib directory when it is in the bundle.
- The booking guide (`examples/guide/`, `docs/guide.md`) uses `SpinMove` and `SpinMove::Spinoff` so a failed confirmation rolls back both writes and leaves the seat available.

### Changed

- `road generate resource` refuses a name whose path the app already routes with `get`, `post` and the like, as it did for mounts.
- The README and guides are rewritten: [Getting Started](docs/getting-started.md) goes step by step from an empty folder to a running program, and each `road` command has its own section.
- String literals are frozen in every file on CRuby too, as they always are on Spinel.

### Security

- `road generate resource --html` no longer falls back to a session secret that anyone can read in Road's source. Without `SESSION_SECRET` the app now makes a random one at each start. **If you generated an app with an earlier version and run it without `SESSION_SECRET`, set it now:** anyone can forge its session cookies. Then remove the fallback from `app.rb`.

## [0.16.2] - 2026-12-28

### Changed

- `Road::Server` finds closed WebSocket and SSE connections without looking at the open ones, with and without `road/threads`. Before, every pass of the event loop asked each open connection whether it was closed.

### Fixed

- A WebSocket or SSE connection closed while its last frames wait for a slow client sends them all. Before, the idle check cut it off within a second, and a WebSocket also when the client sent anything.
- Sending on a WebSocket whose client has left does nothing. Before, with `THREADS=0`, the frame could reach another client that had been given the same descriptor.
- Threads that close the same WebSocket or SSE connection at once send one close frame or final chunk, not one each.

## [0.16.1] - 2026-12-28

### Changed

- `road/sqlite` supports spin-off 0.16: move to `gem "spin-off", "~> 0.16.0"`. `road new` asks for it.

## [0.16.0] - 2026-12-28

### Added

- `road build` builds apps with gems that bring C code, such as bcrypt. Name them in `spin.toml` ([how](docs/road-cli.md#gems-that-bring-c-code)). An app that has a `spin.toml` with dependencies for `spin build` now has them used by `road build` too.
- `road build … -- FLAG` passes flags to the compiler, and `--allow-native-build` lets a dependency run its own build step.
- `road build` says what to do when a required gem is missing.

### Changed

- `Road::SPINEL` moves from `f2b03e82c3` to `1a2e31e8db`: the same compiler, whose `spin` no longer reads the signatures of gems under `vendor/bundle` and handles paths with spaces.

## [0.15.0] - 2026-12-27

### Added

- `road/session`: opt-in `renew:` reissues an active signed cookie at a configurable interval. New cookies carry a server-enforced expiry, and existing cookies upgrade on use. Set `legacy_cutoff:` to retire untimed cookies on a chosen date.

### Fixed

- `static "/", dir` and `cached_static "/", dir` now serve files at the root URL. App routes still take precedence, and the empty prefix still works.

## [0.14.2] - 2026-12-27

### Added

- `same_origin_writes subdomains: false` also refuses forms from your other subdomains, as Rails does.

### Changed

- `road generate resource --html`: the generated routes declare `same_origin_writes` beside `csrf_protection`, and their test sends a form from another site.
- Docs: `same_origin_writes`, which refuses forms sent from other sites, is described beside `csrf_protection` in [docs/sessions.md](docs/sessions.md#forms-from-other-sites).

## [0.14.1] - 2026-12-27

### Fixed

- `road/rate_limit`: with `THREADS`, requests that arrived together right after a start could each create a limiter, so a few more than the limit got through once. They now share one.

## [0.14.0] - 2026-12-26

### Added

- `road/rate_limit`: opt-in per-process in-memory fixed-window rate limiter (`rate_limit "login", to: 10, within: 180`, optional `by:` key, optional block receiving `retry_after`, default `429` with `Retry-After`). Counts by `client_ip` (never `ip`; an IPv6 address by its /64), is thread-safe under `road/threads` and Puma, and bounds memory (`max_keys: 10_000`): a flood of new keys does not reset a blocked visitor, and a flood of blocked keys does not lock out the others. Each worker process counts independently (with `WORKERS=4`, up to 4x the limit across workers).

### Changed

- `Road::SPINEL` moves from `7783a8c658` to `f2b03e82c3` ([rubyspins/spinel#80](https://github.com/rubyspins/spinel/pull/80)), probing speculative builtin class-value arms so apps such as Campfire compile natively, and supporting `Process.exit`, `Process.exit!`, and `Process.abort`.
- `road/paths`: renamed the runtime helper module from `Road::Paths` to `Road::PathHelpers` so plain `Paths.<name>_path(...)` inside a `Road` subclass resolves to the app's generated `Paths` module instead of being shadowed by `Road::Paths`.
- **Upgrading:** regenerate any `paths.rb` generated by Road 0.13 or earlier with `road paths ENTRY.rb paths.rb`. `road paths --check`, `road build`, and CRuby startup refuse older generated files with the command to run.
- **Upgrading:** behind a proxy or CDN that connects from a public address, `client_ip` is now that proxy's address, the same for every visitor. Put a proxy on the same machine or private network in front of Road.

### Fixed

- `client_ip` now resolves the socket peer lazily under `Road::Server` (even without `request_ids`) with no cost for requests that do not read it, returns `""` instead of trusting `X-Forwarded-For` when the peer is unknown, and falls back to the proxy peer when no forwarding header is present.
- `ip` and `client_ip` drop the port that some proxies add (`203.0.113.9:5123`, `[2001:db8::1]:443`).

## [0.13.0] - 2026-12-26

### Changed

- `road/sqlite` supports spin-off 0.14: move to `gem "spin-off", "~> 0.14.0"`.
- `Road.broadcast` takes messages up to 64 KiB (`Road::Broadcast::MAX`), such as a piece of a page. Over 2000 bytes it
  raised, also with one worker. `Road::Bus::MAX` is now the size of one datagram.

### Fixed

- Apps built with `spin build` can require every Road feature. `road/flash`, `road/forms`, `road/i18n`, `road/paths`
  and others worked with `road build` only.

## [0.12.4] - 2026-12-25

### Changed

- `road/sqlite` supports spin-off 0.13: move to `gem "spin-off", "~> 0.13.0"`.
- `Road::SPINEL` is rubyspins/spinel `7783a8c658`, with upstream Spinel merged up to `0842b3a1a7`.
- Docs: current memory figures (7 MB for a small native app, 48 MB peak for a 1 GB upload and download),
  and no more examples or test output from old releases.

## [0.12.3] - 2026-12-24

### Fixed

- More apps build natively. Building no longer fails on a class macro whose `define_method` is reached
  only by a guess, on a module's own `to_s` or `allocate`, on `first(id: 1)` where the receiver's type is
  unknown, or on a look-behind such as `(?<!р|\*)` whose alternatives have the same number of characters
  but not of bytes.
- A large app's native build fits its C compiles in the machine's memory, a container's limit included.
  Building an app with 100 MB of generated C in 8 GB ran out of memory before.

### Changed

- The Spinel pin moves from `c8a8db82c` to `2cfd6f233`, which brings in matz/spinel master through
  `f5378845b`.

## [0.12.2] - 2026-12-23

### Added

- `bearer_token` (`road/jwt`): the token after `Bearer ` in the Authorization header, or nil.
- `json_body { ... }`: the block runs when the body is malformed JSON, so an app can `halt 400, {error: "..."}` in its own format. Without a block it halts with 400 as before.
- `content_security_policy default_src: :self, img_src: [:self, "data:"]`: sets the `content-security-policy` header on every response, with Symbols as quoted keywords.

## [0.12.1] - 2026-12-23

### Fixed

- More apps build natively. Building no longer fails on a call with an unknown receiver whose
  method only a module nothing includes defines, a comparison such as `SQL[:day] < value`, or a
  `reduce` that builds a String. `super` in a Struct's or Data's own `to_h` works
  ([rubyspins/spinel#45](https://github.com/rubyspins/spinel/pull/45)).
- In native apps `Net::HTTP.start` works without a block, `TCPSocket.open` with one, and
  `Net::HTTP.get` and `get_response` take a host, path and port.

### Changed

- The Spinel pin moves from `322fa357e` to `c8a8db82c`, which brings in matz/spinel master through
  `a047f4917`. Its `zlib` compresses faster and gains `crc32_combine` and
  `adler32_combine`.

## [0.12.0] - 2026-12-23

### Added

- On CRuby, `Road::Server` waits with epoll or kqueue where the `nio4r` gem is installed, so idle connections cost it nothing. Without the gem it uses `IO.select`, as before ([docs/operations.md](docs/operations.md#on-cruby)).
- `cached_page(version:)`: pass the data version when the request has already read it for its access check, so a kept page reads it once.
- `road/page_cache`: `Road.page_part(key, html)` splices compressed fragment runs and literal layout segments on page-cache misses, using 32 KiB dictionary-chained pieces when a run shifts and part digests for the weak ETag, while caching whole-page gzip for unfragmented pages up to 128 KiB. `page_cache` also accepts `entries:` (default `4096`), scales its part-cache budget to `megabytes:`, interns kept header lists, and shares identical assembled gzip bodies across entries.
- `on: :loop` on a route runs it on the event loop instead of a pool thread, with the same filters, sessions, params and errors; `on: :pool` is the default and today's behaviour, and any other value raises when the route is defined. The pool finishes a reply that streams, sends a file, opens events or upgrades; the route itself runs once. It helps most on CRuby, where a pool hand-off is expensive; measure before marking a route that does real work.
- `Road::Server#cached_get` works without a thread pool, so a lookup answers from the event loop whether `THREADS` is set or not. Without a pool it closes the connection when the request asked it to, so a `Connection: close` client is not left waiting. It no longer needs `road/threads`, it accepts HEAD as well as GET, and a lookup that sets an `etag` answers `If-None-Match` with a 304 from the loop. Without a pool, a hit inside a pipeline is answered inline too.
- `Road::PageCache#serve_cached(request, response, vary: [], version: nil)`: answers a page `cached_page` kept, from a `cached_get` lookup, so a page hit skips routing, filters and session loading. The lookup must repeat the route's access check and pass the same `vary:` names. Pass `version:` when the lookup has already read the data version, so the loop does not read it twice.
- Page-cache keys are built from one parsed header hash instead of a scan per header name, so a key costs a fraction of what it did. Both `cached_page` and the event loop's lookup use it.
- `road/gzip`: `Road::Gzip.deflate_block(text, dict = nil)`, `Road::Gzip.crc32`, `Road::Gzip.crc32_combine`, `Road::Gzip.trailer` and `Road::Gzip::FINAL_BLOCK`, matching byte for byte on CRuby and Spinel.

### Changed

- Native gzip is Ruby over a few zlib calls, with the same bytes and about the same speed. It needs a Spinel with `ffi_struct` headers.
- `Road::Cable`'s `deliver_json` builds a message's WebSocket frame once for all listeners with the same identifier, as everyone in a room has. A 9 KB message costs each listener 0.2 microseconds of framing instead of 3.6 on CRuby, and 0.4 instead of 2 natively, and slow readers no longer hold a copy each.
- Native builds keep the server's request path typed in every app: its connections, bytes and headers have inline RBS signatures. A library such as `uri` could untype them, and each header byte became a slow comparison.
- A `cached_get` lookup that raises is reported once for each prefix. Its requests take the normal route, as before, so the answers were right and only slow, with nothing to say why.
- The Spinel pin moves from `73b9ab8a3` to `322fa357e`, which brings in matz/spinel master through
  `12f34a99f` and a fix for
  threads left asleep after a `Thread#kill` during a broadcast
  ([#31](https://github.com/rubyspins/spinel/pull/31)).
  Native apps also use less memory with threads
  ([#33](https://github.com/rubyspins/spinel/pull/33)), and loading `net/http` or `uri` no longer
  slows down the whole program ([#34](https://github.com/rubyspins/spinel/pull/34)).
- On CRuby, `Road::Server` checks a request's headers and looks up absent ones with far less work per request, and skips the route's body limit when there is no body. What it accepts and refuses is unchanged.
- **Road supports one spin-off minor:** `"~> 0.12.0"` (`Road::SPINOFF`) replaces
  `">= 0.8.3", "< 0.12"` in `road new`, the starter and the docs. CI fails when the range,
  `Gemfile.lock` and the docs disagree, and a weekly check fails once RubyGems has a
  newer spin-off.
- **Existing apps:** Road's gemspec does not depend on spin-off, so updating Road changes
  neither your Gemfile nor your lockfile, and nothing checks the version at run time.
  spin-off 0.8 to 0.11 are no longer supported. To move, set
  `gem "spin-off", "~> 0.12.0"`, run `bundle update spin-off` and read
  [spin-off's changelog](https://github.com/rubyspins/spinoff/blob/main/CHANGELOG.md).

### Fixed

- A client whose request is refused before it has sent all of it, such as an upload over `max_body`, now gets to read the refusal. `Road::Server` closed the socket at once, and the client saw a broken pipe or a reset instead of the 413. It now stops writing and throws away what still comes, until the client closes, sends nothing for 5 seconds (or `IDLE_TIMEOUT`, if shorter) or 30 seconds have passed.
- `Road::Server` on CRuby exited when a connection arrived and the process had no open file left for it, so enough open connections could take an app down. It now stays up, as native builds do: connections it has keep working, new ones wait until others close, and the log says once to raise the limit. A native build on Linux no longer spins while it waits.
- A native app that loads `road/jwt` and `road/sqlite` but not `road/threads` compiles. The generated C did not build ([rubyspins/spinel#36](https://github.com/rubyspins/spinel/pull/36)).
- With `WORKERS` between 2 and 16, workers share new connections evenly. The first to wake used to take most of them, so with few clients one worker could serve nearly everyone while the others sat idle.
- `body`, `json` and a large URL-encoded `form` read a request the server spooled to disk (over `SPOOL_AT`, 1 MiB by default) instead of coming back empty (or, for `json`, answering 400).
- A session key or value that is not a String raises when the session is saved, in both stores, instead of being dropped on the next request. Setting a value to nil still removes it.
- `road setup`, and the compiler install on the first `road build` or `road test`, no longer
  hang on a stalled download: Git gives up after 60 seconds under 1000 bytes a second. Set
  `GIT_HTTP_LOW_SPEED_LIMIT` and `GIT_HTTP_LOW_SPEED_TIME` to change that.

## [0.11.0] - 2026-12-21

### Added

- `road/cable`: opt-in Action Cable JSON protocol (`actioncable-v1-json`) over `Road::WebSocket`. `cable(handler, origin:)` negotiates the subprotocol and checks `Origin` (403 on mismatch); `Road::Cable::Connection` handles welcome, 3 s ping ticks, 16 KB / bad-JSON closes (1009/1003), subscription registry (32 limit, duplicate confirm, reject, unsubscribe, close cleanup), `deliver`/`deliver_json` and `disconnect`, calling subclass hooks `connected`, `alive?`, `subscribed`, `perform` and `unsubscribed`.
- `road/threads`: opt in to serving cached GETs on the event loop with `server.cached_get`. Hits skip filters, so the lookup must check access itself (including `req.cookie(name)`). `StaticCache#serve_cached` answers from memory only.
- Web helpers on `Road`: `update` (registers both `PATCH` and `PUT`), `same_origin_writes` (checks `Sec-Fetch-Site` and `Origin` on unsafe methods), `client_ip`, `base_url`, `local_path?` and `param_values(name)` for repeated form/query keys.
- `road/signed` (`Road::Signed`): purpose-scoped HMAC-SHA256 tokens with optional expiry and `decode64`.
- `road/user_agent` (`Road::UserAgent`): browser, version, platform and OS parsing from `User-Agent` headers.
- `memo(:key) { ... }` works a value out once per request: later calls in the same request return it without running the block, each worker thread keeps its own, and every request starts empty.
- `road/static_cache`: `cached_static "/assets", "public/assets"` serves fingerprinted files from each worker's memory, read once and gzipped once, with `cache-control: public, max-age=31536000, immutable` and `vary: accept-encoding` when gzip makes them smaller. Range requests, files over 1 MB and files that no longer fit (`megabytes: 32`, `entries: 1024`) are sent from disk as `static` does.
- `Road.content_type_for(file)` gives a file name's Content-Type from `MIME_TYPES`, which now knows `mp3`.
- `road/page_cache`: `page_cache(megabytes: 64) { version }` and `cached_page(etag:, vary:) { ... }` keep rendered HTML pages in each worker's memory, gzipped once for clients that take gzip, and drop them all when the app's data version changes. Pages that set cookies, change the session, fail or are not HTML are never kept. `Road::SQLiteVersion` (road/sqlite) gives that version from SQLite's `PRAGMA data_version`, and `road/gzip` (`Road::Gzip.compress`, `Road::Gzip.accepted?`) writes the same gzip bytes on both runtimes.
- RBS signatures for Road's core in `sig/road.rbs` (the routing DSL and request and response helpers, `Road::Request`, `Road::Response`, `Road::Upload` and `Road::Halt`), shipped in the gem. CI validates them with `rbs`, and `bin/probe --rbs` builds every parity probe with them under Spinel's `--strict-rbs` and `-DSP_RBS_CHECK`, compared with CRuby byte for byte.

### Changed

- The Spinel pin moves from `417947878` to `73b9ab8a3`, which brings in matz/spinel master
  through `3e1072e` ([rubyspins/spinel#27](https://github.com/rubyspins/spinel/pull/27),
  [#28](https://github.com/rubyspins/spinel/pull/28), [#29](https://github.com/rubyspins/spinel/pull/29),
  [#30](https://github.com/rubyspins/spinel/pull/30)).
- Road works with spin-off 0.11: apps that use `road/sqlite` ask for `">= 0.8.3", "< 0.12"`,
  and Road is tested with spin-off 0.11.0.

### Fixed

- `require "road/threads"` resolves under `spin build`, as `road/server` and `road/session` do.

## [0.10.0] - 2026-12-18

### Added

- HTTP byte ranges (RFC 9110) for files served from disk (`static`, `send_file`, `Response#send_path`, `Road::Assets`) on both runtimes and under Rack: advertises `Accept-Ranges: bytes`, serves single ranges (`bytes=a-b`, `bytes=a-`, `bytes=-n`) as `206 Partial Content` with `Content-Range` streamed directly from the sought offset, answers `416 Range Not Satisfiable` for out-of-range requests, falls back to `200` on malformed or multi-range headers, honours strong `If-Range` against `ETag`, and answers `HEAD` without a body.
- `socket.subscribe(channel) { |message| ... }` and `socket.unsubscribe(handle)` on WebSocket and SSE connections: lets a socket render or filter broadcasts per subscription (including payloads larger than `Road::Bus::MAX`), supports multiple blocks per channel with selective handle removal, isolates block errors from other subscribers, and cleans up handles on close.
- `road/session` Spin package loader so `require "road/session"` resolves under `spin build`.
- `websocket(handler, protocols: ...)`: RFC 6455 subprotocol negotiation selecting the first server protocol offered by the client (whole, case-sensitive HTTP tokens), exposing the chosen name on `socket.protocol`, accepting without a header when none matches, and rejecting invalid tokens.
- `method_override`: opt-in HTML form method override rewriting `POST` urlencoded or multipart requests carrying `_method` (`PUT`, `PATCH`, or `DELETE`) before filters, observers and request logs run, while enforcing the final matched route's `max_body` limit.

### Changed

- The Spinel pin moves from `a4164a094` to `417947878`, one fix on top
  ([rubyspins/spinel#18](https://github.com/rubyspins/spinel/pull/18)): GCC no longer needs
  many minutes for some programs that use Spinoff. Run `road setup` again.

### Fixed

- With `THREADS`, a WebSocket or SSE connection that a pool thread closed right after
  sending could be closed before those frames went out, so the client saw the connection
  drop with no message. The event loop now sends what pool threads queued before it closes
  idle or closed connections.

## [0.9.1] - 2026-12-17

### Added

- Add a Spin package manifest, root loaders and standalone probes for `spin-road`.
  Routing, the HTTP server and the compiled app CLI work in a consumer with only
  `spin-road`. The SQLite loaders require `spin-off` explicitly.

## [0.9.0] - 2026-12-17

### Added

- `road/assets` (`Road.assets`): serves built frontend assets identically on Rack and native binaries with path/symlink confinement, MIME types, long-lived immutable caching for fingerprinted `/assets/*` files, `ETag`/`304` revalidation on HTML and unhashed files, and `Accept: text/html` SPA fallback that keeps API errors separate.
- `Road::Frontend` (`road.frontend.json` opt-in manifest with optional `Spin<Name>::RoadFrontend` adapter hooks): integrates opted-in frontends across `road new --frontend`, `road spin-up` (locked dependency install, dry run, warm offline restart, trust checks), `road server` (shared single-URL loopback supervisor with API proxying, cookies/HMR, and dual-child cleanup), `road test` (frontend checks before `bin/check`), `road build` (staged `OUTPUT` + `OUTPUT.assets/` pair with rollback on failure and `--no-assets`), and `road doctor`. Backend-only apps stay free of Node and pnpm.

### Changed

- Avoid generating unused Symbol dispatch code when compiling response header lookups with newer Spinel revisions.

### Fixed

- `bin/release` updates the local Road version in `Gemfile.lock` in the release commit.

## [0.8.3] - 2026-12-16

### Added

- The first `road build` or `road test` installs the pinned Spinel compiler on a cache miss, as `road setup` does, so a new app builds natively with no setup step and no `SPINEL_ROOT`. `--offline` or `ROAD_OFFLINE=1` keeps the old refusal; an explicit `SPINEL_ROOT` is never replaced by a download.

### Changed

- The Spinel pin moves from `befde675d` to `a4164a094`, which compiles aws-sigv4 natively as shipped ([rubyspins/spinel#16](https://github.com/rubyspins/spinel/pull/16)). Rebuild the compiler, or let the next `road build` fetch it.

## [0.8.2] - 2026-12-16

### Added

- `request_ids` gives each request an ID: on `X-Request-Id`, as `request_id`, and in request and error logs. An inbound ID is used only under an explicit `trust_proxy:` (`true`, `:private` or a list of proxy addresses) and when it is 1–128 bytes of `[A-Za-z0-9._:-]`. Off by default.
- `road spin-up` prepares and starts an app in development: installs gems if needed, applies pending migrations once, then runs `road server`. Refuses production; `--dry-run` shows the plan and changes nothing; `--check-native` also prepares the pinned compiler.
- `road new NAME --frontend NAME` loads an optional frontend starter gem (`spin-NAME`, such as `spin-solid` for Solid 2 + Civet) to overlay frontend files atomically while keeping default `road new NAME` lightweight with zero Node or frontend dependencies.

### Changed

- Apps may use spin-off 0.9: new apps ask for `">= 0.8.3", "< 0.10"`, and Road is tested with spin-off 0.9.0. An existing app has to raise its own `< 0.9` limit.

## [0.8.1] - 2026-12-15

### Added

- `road generate resource NAME FIELD:TYPE... [--plural PLURAL] [--html] [--dry-run]`: generates an editable CRUD resource (numbered Spinoff migration, `Spinoff::Model` with literal columns and explicit `PERMITTED` fields, mounted Road routes with typed `/:id(int)` IDs and bound queries, and CRuby + native tests run by `bin/check`/`road test`), updating `db/migrations.rb` and `app.rb` atomically via `Road::FileBatch`. Supports `string`, `text`, `integer`, `float`, `boolean`, `date`, `datetime`, `json` (with `:optional` for nullable) and `--plural` for irregular nouns, rejects unknown fields with 422, preserves existing edits, and adds opt-in `--html` forms using Road views (`views/` and `views.rb`) and `csrf_protection`. Starter `bin/check` now runs every `test/*_test.rb` on CRuby and natively. Probes: `probes/tools/generate_resource.rb`; acceptance in `bin/cli-check`.
- `road db migrate`: runs the app's own `server.rb migrate` in the app's bundle, keeping its database variable, output and exit status, and refuses an app without `server.rb`, a `migrate` command or a `Gemfile`. `Road::DbCommand.migrate` is the runner `road spin-up` shares. Probe: `probes/tools/db_migrate.rb`.
- `road generate model NAME --table TABLE [--db PATH] [--type COL:TYPE]... [--dry-run]` writes literal `Spinoff::Model` columns from the app's migrated SQLite database, keeping custom code, and `road db check [--db PATH]` reports schema drift read-only. Both need spin-off 0.8.5.pre3 or later (`spinoff/model_emitter`) and say so when it is missing. Probe: `probes/tools/model_command.rb`.
- `road setup [--dry-run]` (`Road::SetupCommand`) and unified compiler resolver `Road::Toolchain` (shared by `setup`, `doctor`, `build`, `test` and `road spin-up`), pinning `Road::SPINEL_REPO` alongside `Road::SPINEL` in `lib/road/version.rb`. Checks build tools first, clones and verifies `HEAD == Road::SPINEL` before running `make deps` / `make`, smoke-compiles, and publishes atomically under `${XDG_CACHE_HOME:-~/.cache}/spin-road/spinel/<platform>-<arch>-<rev>` serialized by `flock`. Preserves explicit `SPINEL_ROOT` precedence (failing visibly without modifying mismatched checkouts), leaves `PATH` and shell files untouched, and passes the resolved root only to child processes so `road doctor`, `road build`, and `road test` work without manual `SPINEL_ROOT` exports after setup while keeping CRuby-only development available before setup. Probe: `probes/tools/setup_command.rb`; acceptance in `bin/cli-check`.
- Brand logo, icon, banner, and social card assets under `docs/assets/`, plus the Spin Road logo and naming story in `README.md`.

## [0.8.0] - 2026-12-15

Thread pools, streaming and server-sent events, chunked uploads, Argon2id passwords and web helpers.

### Added

- `Road::Server` now decodes `Transfer-Encoding: chunked` request bodies (hex sizes, extensions, trailers dropped without merging into headers) and answers `Expect: 100-continue` on HTTP/1.1 only after headers pass framing, size (`max_body:`/`MAX_BODY`) and route checks. Decoded bodies buffer in memory up to `SPOOL_AT`, spill to an owner-only temporary file past it (cleaned up on completion, 413 or disconnect), and answer 413 as soon as the limit is passed. Conflicting or repeated `Transfer-Encoding`/`Content-Length`, non-`chunked` codings, chunked on HTTP/1.0, malformed sizes, missing CRLF, bare CR/LF and trailers over `MAX_HEAD` answer 400 and close the connection without reading further bytes; unsupported `Expect` values answer 417. Probes: `probes/chunked.rb`, `probes/api/chunked_decoder.rb`, `probes/body_limit.rb`.
- Opt-in web helpers, each in its own file so apps that skip them pay nothing:
  - `road/flash`: one-time `flash["notice"] = "Saved"` messages across redirects (`flash.now`, `flash.keep`, `flash.discard`) working with both signed cookie and server-side sessions and preserved on 5xx responses (and fixed `ServerSessions#save_session` so deleting the last session key on a signed-in session does not log the account out). Probe: `probes/api/flash.rb`.
  - `road/paths` and `road paths [--check]`: `as: :name` on routes with generated plain-Ruby `def self.<name>_path(...)` helpers (no runtime `define_method`), encoding segments, splats and query values with `Road.query_component`. Probes: `probes/api/paths.rb`, `probes/tools/paths_command.rb`.
  - `road/forms`: `Road::Form` and `form_for` for escaped labels, fields, textareas, selects, checkboxes, error summaries, automatic `csrf_tag` on non-GET forms when sessions are active, 422 submitted-value preservation, and non-echoed passwords. Probe: `probes/api/forms.rb`.
  - `road/formats`: `accepts(:html, :json)` RFC 9110 `Accept` quality/specificity negotiation, `Vary: Accept` header merging, and 406 responses. Probe: `probes/api/formats.rb`.
  - `road/optional_routes`: optional `(...)` segments and `.:format` / `.json` extensions (`get "/posts(.:format)"`, `get "/posts/:id(int)(.:format)"`) expanded into plain segment-tree routes at boot. Probe: `probes/api/optional_routes.rb`.
  - `road/i18n` and `road i18n [--check]`: compiles `locales/*.json` into frozen Ruby hashes (`locales.rb`), with `t("cart.items", count: 2)`, CLDR plurals for English (`en`), Japanese (`ja`) and Ukrainian (`uk`), single-pass `%{var}` interpolation, and `Accept-Language` selection. Probes: `probes/api/i18n.rb`, `probes/tools/i18n_command.rb`.
  - `road server` (`Road::DevServer`, CRuby only): foreground development server with file-change reload, readiness-gated URL output, syntax-error resilience (keeps the previous working server running), and clean child process-group cleanup on SIGINT/SIGTERM for `road spin-up`. Probe: `probes/tools/dev_server.rb`.
- Opt-in Argon2id password hashing in `road/password` (`Road::Password.use(:argon2id, memory: 19_456, iterations: 2, parallelism: 1, max_concurrent: 2)`, `Road::Password.argon2_available?`, and `algorithm: :argon2id` on `digest`/`needs_rehash?`), keeping PBKDF2-HMAC-SHA256 as the default. Delegates cryptography to OpenSSL 3.2+ (`EVP_KDF_fetch("ARGON2ID")` via an isolated `lib/road/argon2.rb` binding on the existing Spinel pin, plus optional `gem "argon2"` fallback on CRuby), preserving builds and PBKDF2 on OpenSSL 3.0 / LibreSSL while failing at boot with `Road::Password::UnsupportedError` if Argon2id is explicitly selected on an unsupported host. Uses standard PHC `$argon2id$v=19$m=...,t=...,p=...$salt$hash` format (verified interoperable with Rust/Axum `argon2 0.5`, CRuby, and native Spinel), validates all parameters and bounds (`32..131_072` KiB, `t: 1..20`, `p: 1..8`, `m >= 8*p`) before allocating memory, migrates from PBKDF2 via `needs_rehash?`, and bounds concurrent Argon2id derivations per process via `Road::Semaphore` (`max_concurrent: 2` default). Probes: `probes/api/argon2.rb`, `probes/rack/argon2.rb`, `probes/isolation.rb`.
- `road/threads` (opt-in): per-worker thread pool (`THREADS=N`, `QUEUE_LIMIT`) and native per-thread request isolation (`Road::Context`, sessions, cookies, parameters, observers, `Road::Broadcast`, `Road::SQLitePool`, and per-thread `Road::SQLiteSessions` connections). The event loop owns all sockets, preserves pipelined response order per connection, bounds unread pipelined bytes, returns results via a wake-up pipe, and answers `503 Service Unavailable` when active plus queued requests reach `THREADS + QUEUE_LIMIT`. A thread survives any exception its handler raises. `THREADS > 0` needs a Road app's handler. Connections that finished threads left in `Road::SQLitePool` and `Road::SQLiteSessions` are closed. Apps that do not require `road/threads` keep Spinel's single-threaded runtime with no overhead; setting `THREADS > 0` without requiring `road/threads` fails at boot. Probes: `probes/isolation.rb`, `probes/concurrency.rb`, `probes/server/check.rb`.
- Streaming responses (`stream(content_type = nil) { |out| ... }`) on both CRuby and native Spinel. Writes chunks incrementally with HTTP/1.1 chunked encoding (raw until close on HTTP/1.0) under `Road::Server`, and as a streaming `Road::StreamBody` under Rack, collecting garbage every `Road::COLLECT_EVERY` bytes so a 1 GB stream keeps RSS flat (4.8 MB native, 25.9 MB CRuby). With `road/threads` (`THREADS > 0`), `stream` runs on a pool thread with per-chunk backpressure so fast requests keep serving concurrently. Runs `after` filters and saves the session before the first byte; `HEAD` and `304` (`etag`) skip the block; mid-stream errors log to stderr and close without the final chunk; vanished or stalled clients (past `WRITE_TIMEOUT`, default 5 s) stop the block via `Road::StreamClosed` while running `ensure`. Probes: `probes/streaming.rb`, `probes/concurrency.rb`, `probes/rack/streaming.rb`.
- Server-Sent Events (`road/events`, loaded automatically by `road/server`): `events(keep_alive: 15.0) { |socket| ... }` keeps connections open on `Road::Server`'s event loop without holding a worker (and uses `rack.hijack` under Rack when present, else a streaming `RackBody`). Supports `send_event(data, event:, id:)`, `retry(ms)`, `comment(text)`, `subscribe`/`unsubscribe`, `every(seconds)`, `on_close`, `last_event_id`, `close`, automatic keep-alive comments, and `Road.broadcast(channel, message, event:, id:)` across workers and the jobs process. Documented nginx buffering and `X-Accel-Buffering: no` in `docs/operations.md`. Probes: `probes/events.rb`, `probes/rack/events.rb`.

### Changed

- A route segment with `.:` is now a stem and an extension: `get "/files/:name.:ext"` passes two values (`name`, `ext`) instead of one named `name.:ext`. Rename such parameters before upgrading.
- `Road::Server` writes and `send_file` streaming are now non-blocking on both CRuby and Spinel native: unsent bytes stay in per-connection write queues watched for socket writability (`EPOLLOUT`/`EVFILT_WRITE`/`IO.select`) with a 5 s write-stall timeout, so a slow reader never delays other clients and stalled downloads cut cleanly at `SHUTDOWN_TIMEOUT` even with one worker. A client that closes its sending side after a request still gets the whole answer. Probe: `probes/server/check.rb`.

## [0.7.2.pre1] - 2026-12-15

First package for RubyGems, as an experimental prerelease. The code is 0.7.1's.

### Changed

- `road new` no longer says the gems are missing from rubygems.org.
- `bin/release` and the version check accept prereleases such as `0.7.2.pre1`.

## [0.7.1] - 2026-12-15

### Fixed

- Native password hashing (`road/password`) is as fast as OpenSSL's own. The new Spinel pin derives PBKDF2 in one libcrypto call instead of a Ruby loop ([rubyspins/spinel#14](https://github.com/rubyspins/spinel/pull/14)). On a 2 vCPU server, one worker went from 1.5 to 4.3 logins per second. Stored digests are unchanged.

### Changed

- The Spinel pin moves from `2cee0d012` to `befde675d`. Rebuild the compiler from [rubyspins/spinel](https://github.com/rubyspins/spinel) before you build an app.

## [0.7.0] - 2026-12-15

### Changed

- **Breaking:** the gem is now `spin-road` and the repository is [rubyspins/spin-road](https://github.com/rubyspins/spin-road). In a Gemfile, replace `gem "road"` with `gem "spin-road"`. The `Road` class, `require "road"` and the `road`, `road-build` and `road-views` commands are unchanged. Tags up to v0.6.0 keep the old gem name.

## [0.6.0] - 2026-12-15

### Changed

- `road build` and `road-build` give the compiler 180 seconds by default instead of 30 (Desk review task 05): a first build of Workshop Desk on two vCPUs exceeded 30 s and passed with `--timeout 180`. `--timeout SECONDS` must be a whole number of at least 1; a missing, zero, negative or fractional value exits 2 with the usage instead of a Ruby backtrace or an instant timeout. A timeout, a compiler error and an interrupted build (Ctrl-C, SIGTERM) now all kill the compiler's whole process group and remove the partial `OUTPUT.new`, and leave an existing `OUTPUT` untouched; before, a failed compile left `OUTPUT.new` behind and an interrupt could leave the C compiler running. The timeout message names what was kept and the retry (`--timeout 360`). `bin/probe` keeps its own 30 s per probe (60 s for every probe on hosted GitHub Linux runners, whose speed varies too much for 30 s). Probe: `probes/tools/build_timeout.rb` (fake compilers: slow success, a 1 s timeout with a grandchild, failure, no output, SIGTERM and SIGINT, bad values on both spellings).

- Versions: main's `Road::VERSION` is now `0.6.0.dev`, and `bin/package` builds the committed HEAD as `0.6.0.dev.N.gSHA` (N counts the commits). Every build gets its own ordered version, the same commit gives the same bytes (`SOURCE_DATE_EPOCH`), and a release version is built only from its tag. Before this, main and the v0.5.2 tag were both 0.5.2 with different contents.
- `road new` writes a Gemfile that asks for exactly the road that ran it (a source checkout gets a `path:` line) and the supported spin-off range; `--source URL` takes both gems from a gem server. Before this, the Gemfile pinned tag v0.5.2, which has no `bin/road`, so the printed next step failed.
- `road/password` (#4 in the Workshop Desk review), opt in: `Road::Password.digest(password)`, `verify(password, stored)` and `needs_rehash?(stored)`. PBKDF2-HMAC-SHA256 through OpenSSL on both runtimes (Spinel's openssl package has no scrypt or Argon2), 600,000 iterations as OWASP recommends for it, a random 16-byte salt, and a versioned string `$pbkdf2-sha256$i=600000$salt$key`. verify compares in constant time and answers false for malformed, foreign or out-of-bounds strings (1,000 to 10,000,000 iterations, 200 bytes), never raising; passwords are bytes (no Unicode normalization), 1 to 4096 of them. Measured on an M1 Max, one verify takes 68.5 ms on CRuby and 145.8 ms natively. Probe: `probes/api/password.rb` (digests made on CRuby verify natively).
- `road generate migration` makes an app's first migration predictable (Desk review task 09). With an empty `db/migrations.rb` (or one of comments) and no `db/migrations/`, it creates the directory instead of answering "no db/migrations.rb here". Each refusal names its cause and the fix: no index, an index requiring files that do not exist or anything that is not `migrations/NNN_name`, `db/migrations` being a file, and a write that fails (nothing changes, and nothing is reported as created). The new file's commented-out start comes from its name (`create_events` suggests `create_table(:events)`, `add_venue_to_events` suggests `add_column(:events, :venue, :string)`) instead of the starter's `items.stock`. Probe: `probes/tools/generate_migration.rb`; `bin/cli-check` fills in `add_stock_to_items` and applies it once on both runtimes.

- A route's `max_body:` (#10 in the Workshop Desk review): `post "/upload", max_body: 3 * 1024 * 1024 do ... end`. A larger body is answered 413 before any filter or the route runs, on both runtimes, from the request head (no buffering or spooling first). Other routes keep their default, so an upload no longer needs `MAX_BODY` raised for the whole app. Natively a chunked body (Transfer-Encoding, no Content-Length) is now refused with 411; before, its bytes were read as the next request. Probes: `probes/body_limit.rb` (HTTP, CRuby and native: exact limit, one byte over, multipart, a short body with a large stated length, spooling, chunked, no route runs, no files left), `probes/rack/body_limit.rb`.
- `Road::SQLiteSessions.new { path }` (#7 in the Workshop Desk review): the block runs when a process first opens its connection, `install` included, not when the app class is loaded, so a test or config can still set the path. A forked worker resolves its own path and opens its own connection; `close` lets the next use reopen on a new path. The string form is unchanged. Probes: `probes/api/sqlite_sessions_path.rb` (the default path never appears, with its WAL files), `probes/rack/sqlite_sessions_fork.rb`.
- Text under any locale (#11 in the Workshop Desk review). The starter's `app.rb`, which every entry point loads first, sets `Encoding.default_external` to UTF-8 on CRuby, so `File.read` of a Japanese seed works with `LANG` unset or `LC_ALL=C`; Road's library still never changes it. `bin/starter-check` runs the app's test, migrations and both servers under `LC_ALL=C`.
- `road-views` writes the same file under every locale. It used `String#inspect`, which escapes every non-ASCII character when the locale is C, so the generated views depended on who ran it. `bin/probe` checks for stale views under `LC_ALL=C`, runs probe scripts with `-EUTF-8`, and passes under `LC_ALL=C` itself.
- `bin/installed-pair`, `bin/starter-check` and `bin/cli-check` package with `bin/package`, take a spin-off branch or commit, and bundle the exact packages. `bin/cli-check` installs the generated Gemfile unchanged from a `file://` gem server.

### Added

- Optional per-app instrumentation hooks (`App.observer = sink`, `App.observer`, `App.observer_errors`, `App.reset_after_fork`, `phase(name) { ... }`), experimental on both CRuby and native Spinel with no profiler dependency. Emits `hello("road", "request,phase")`, balanced `request_start(method, route)` / `request_finish(status, outcome)` and `phase_start(name)` / `phase_finish(outcome)` (`around`, `before`, `handler`, `not_found`, `error`, `after`, `session.load`, `session.save`, `nested_request`) using canonical declared route templates and allowlisted HTTP methods, with zero overhead when detached, isolated observer errors and recursion, per-thread Rack isolation and post-fork reset. Documented in `docs/contract.md`; probes: `probes/api/observer.rb`, `probes/rack/observer.rb`.

- [docs/guide.md](docs/guide.md) teaches one app from `road new` to a restart, and `bin/guide-check` runs it from installed packages on Rack and native (Desk review task 11).
- `Road.query_component(value)` percent-encodes one query string key or value (Desk review task 08): every byte except `A-Z a-z 0-9 - . _ ~` becomes `%XX`, so a space is `%20` and `+` is `%2B`, and the route's `params` give `value.to_s` back (`a+b &雪` → `a%2Bb%20%26%E9%9B%AA`). It uses the encoder cookies already use, which is unchanged. Build a link as `"/workshops?q=#{Road.query_component(q)}&page=2"` and `Road.h` it in an attribute. Workshop Desk carried its own copy. Probe: `probes/api/request.rb` (quotes, slash, percent, empty, `&` and `=`, Ukrainian, Japanese, frozen input, Symbol, Integer, nil, and the round trip through a request).

- The gem ships `road-views`, and `road views` is the same command (Desk review task 03). Before, the contract named `road-views` stable but the gem exported only `road` and `road-build`, so an installed app had to call `Road::Template` itself. Both spellings share one parser in `lib/road/views_command.rb` and write the same bytes: `[--check] [--module NAME] [VIEWS_DIR] [OUT.rb]`, with `VIEWS_DIR` defaulting to `views` and `OUT.rb` to `VIEWS_DIR.rb`. `--check` writes nothing; a stale or missing file exits 1 and names the changed, new or removed templates and the command to run again. A template whose Ruby does not parse is refused by name before anything is written, and files are replaced in one rename. Unknown options and a bad `--module` exit 2. Probe: `probes/tools/views_command.rb` (CRuby only, run by `bin/probe --ruby-only`); `bin/cli-check` runs both from the installed package.

- **Builds that used to warn now fail:** `road build` and `road-build` refuse (exit 1, before compiling) when the `config.ru` beside the entry or at the project root adds Rack middleware, which the native binary never runs, or cannot be checked. `config.ru` is parsed with Prism, never run; `use` is found with parentheses, over several lines, inside conditions and through `send(:use, ...)`, and arguments are never printed. `--allow-rack-middleware` builds anyway. `road doctor` still only warns, and says "no Rack middleware detected" otherwise. Probe: `probes/rack/middleware_warning.rb`; `bin/cli-check` builds with and without the flag.
- `around(prefix) { |req, rest| ... }` wraps a request on both runtimes, as Rack middleware did on CRuby only (#24 in the Workshop Desk review). `rest.call` runs the inner around blocks, before filters, the route and after filters, and returns the Response; a block that does not call it answers by itself (halt, redirect, its own response), and the route never runs. The first registered is the outermost; a second `rest.call` runs nothing again; halt and errors are answered as in a route. Apps without around blocks run as before. Probes: `probes/api/around.rb`, `probes/around_http.rb` (real HTTP, CRuby and native), `probes/rack/around_threads.rb` (overlapping Rack calls).

- `websocket(handler)` now works under Rack. Road takes the socket through `rack.hijack` (Puma) and runs the connection on its own thread, with frames, ping, `every` and in-process `Road.broadcast`. A Rack server without `rack.hijack` gets a 501 and a logged reason. Before this, Rack sent a 101 and then nothing, so the same route silently behaved differently on the two runtimes. Probe: `probes/rack/websocket.rb`.

- Server sessions store nothing for signed-out visitors whose session holds only a CSRF token, as on a login form. The token goes in its own `<cookie>.csrf` cookie and is checked as before. The first real change, a login or a logout deletes that cookie. `server_sessions(..., sweep_every: 100)` deletes up to that many expired sessions on every 100th new session, so the table no longer needs a cron job (`sweep_every: 0` turns it off). Before this, each signed-out page view that rendered `csrf_tag` inserted a `road_sessions` row, and nothing deleted expired rows unless the app called `expire`.

- `examples/outbox`: a transactional outbox, runnable on CRuby and as one native binary (Desk review task 10). A booking and its outbox row commit together; a separate `Road::Worker` process claims the oldest due row with a 30 s lease in a short immediate transaction, delivers outside any transaction, acknowledges while still holding the lease, retries after a backoff and marks the row failed after three attempts; an expired lease frees work a dead worker held. Delivery is at least once, so each row carries an idempotency key and the example receiver stores by it. `examples/outbox/check.rb` runs every case as separate processes (rollback, two competing workers, transient retry, expired lease, a crash between delivery and acknowledgement, permanent failure, SIGTERM and restart); `bin/probe` runs it on CRuby and against the native build, and the outputs must match. Linked from docs/operations.md.

- `Road::Worker` (`require "road/worker"`) is a loop for an app's own background process, such as a mail sender. It runs the block again at once while the block returns true, and otherwise after `interval`. An error is logged and counts as idle. SIGTERM or SIGINT finishes the pass in progress, and the loop exits 0. An app-owned worker no longer needs its own signal traps, and without them it ignored SIGTERM until the 10–20 s SIGKILL. Probe: `probes/worker.rb`.

- `Road.broadcast(channel, message)` and `socket.subscribe(channel)`. A WebSocket push from any route reaches subscribers in every forked worker, and the jobs process can push too. Between processes it goes through one AF_UNIX datagram inbox per worker, which never blocks the sender. Messages are at most `Road::Bus::MAX` (2000) bytes. `socket.every(seconds)` calls the handler's `tick(socket)` from the event loop. Before this, a socket could send only from its own callbacks or from a request that happened to land on the same worker. Probe: `probes/broadcast.rb`, with two workers.

- The request order is part of the contract (Desk review task 04): docs/contract.md, "Request order", lists every step from Rack middleware and the body limit through around, before (`csrf_protection` included), the route, after and the session save, what stops each one, and what a 500 keeps. Filters run in declaration order, so an app chooses whether a signed-out write gets 401 (sign-in check first, as Workshop Desk does) or 403 (CSRF first); both are documented. Nothing changes at runtime. Probes: `probes/api/request_order.rb` (both runtimes: 401/403/one mutation, token header and form field, redirect, halt, exception, 404, 405, HEAD, an around that answers, `rest.call` twice, headers and cookies kept, session loads and saves counted) and `probes/rack/request_order.rb` (middleware outside the body limit and the session save).

- docs/contract.md: the proposed 1.x contract. It covers stability levels; every documented API marked stable, experimental or private, with its runtime and its probe; the supported Ruby, Spinel, spin-off and platform versions; the gates; the upgrade guide from 0.5; and how to report problems.
- `bin/probe --ruby-only`: a fast CRuby gate that needs no compiler. Every probe's CRuby output must equal `probes/expected/NAME.txt` (the Road version and the Spinel pin are written as placeholders), in this mode and in the full native run. A probe without an expected file, or an expected file without a probe, fails. `--record` rewrites the files. `PROBE_BUNDLE=0` runs probes without bundler, and `SPINOFF_LIB` points at spin-off's lib.
- All probe modes share a lock to protect shared fixture databases. The CRuby-only probes in probes/rack/ (thread isolation, server sessions under overlapping threads) are now part of `bin/probe`.
- GitHub Actions workflows with a shared Linux and macOS lockfile. `ci` runs `bin/probe --ruby-only` on Ruby 3.3, 3.4 and 4.0, and the native parity matrix on macOS arm64 and Linux amd64 with a cached compiler at `Road::SPINEL`. `canary` runs `bin/probe --edge` weekly and is advisory.

- `road`, the developer command (CRuby only; the gem now installs it next to `road-build`). `road new NAME` makes an app from the starter: names replaced, the Gemfile on this road's tag, a dry run, refused names and existing destinations, nothing installed. `road generate migration NAME` adds the next numbered migration and its `require_relative` line, refusing duplicates and an index that disagrees with the files without changing anything. `road build` forwards to road-build, `road test` runs the app's `bin/check`, and `road doctor` checks Ruby, the gems, the compiler pin and the tools. The gem now carries the starter's files. docs/road-cli.md has the help and a full transcript; `bin/cli-check` runs it all from installed packages, in paths with spaces.

- examples/starter: an inventory service to start an app from, using only the packaged gems. It has a Spinoff migration, `GET /items/:id` and `POST /items` with explicit 404/422 errors, a test that runs on CRuby and natively, `bin/check`, a short AGENTS.md, and a FILES list with the names to change. docs/getting-started.md points to it.
- Server-side sessions, optional (`require "road/server_sessions"`; signed cookies stay the default). `server_sessions backend` puts only a random 43-character identifier in the cookie, and the backend stores its SHA-256. Sessions expire on the server. `login_session(account)` rotates the identifier and drops the CSRF token. `logout_session` ends one session, `revoke_sessions(account)` ends all of an account's sessions, and `expire(limit)` cleans up in batches. A save never recreates a session that was logged out, revoked or rotated while the request ran. A failing backend answers 500 and never falls back to a signed session. `retire: "road.session"` deletes the old signed cookie. `Road::MemorySessions` is for one process and tests; `Road::SQLiteSessions` (`require "road/sqlite_sessions"`, needs spin-off) keeps sessions in a `road_sessions` table. docs/sessions.md covers it; probes: `probes/api/server_sessions.rb` and, for Rack threads, `probes/rack/server_sessions.rb`.
- `bin/starter-check` installs the road and spin-off packages and copies the starter into a path with spaces. It runs the starter's `bin/check`, then replays create, invalid input, fetch, missing, a restart and migrating again on Rack and natively. exercises/starter holds the starter exercise (a unique-SKU ticket) with its expected replay; `bin/starter-check --exercise DIR` grades a submission.

### Fixed

- probes/api/jwt.rb printed claims with `Hash#inspect`, whose format changed in Ruby 3.4, so its output differed between CRuby versions. It now prints `name=value` pairs.

- The starter's `bin/check` exited 0 when its test failed (it piped the output through `tail`). It now exits 1, and keeps the full output in `build/test-ruby.txt` and `build/test-native.txt`.
- examples/starter/AGENTS.md was listed in `FILES` but never committed.
- The starter's test checks that the database is at the newest migration and that every migration file is required, so it keeps passing as migrations are added.
- DEVELOPING.md named an old Spinel commit; it now names `Road::SPINEL`'s.
- A native app could not use sessions together with spin-off's SQLite. Spinel bound the session store's `load(ctx)` call to `OpenSSL::X509::Certificate.load` and refused the program ("no implicit conversion of Road::Context into String"). The store hooks are now `load_session` and `save_session`: a custom `Road::SessionStore` subclass must rename its `load` and `save`.

### Changed

- The documented spin-off requirement is `">= 0.8.3", "< 0.9"`, and Road's own bundle uses spin-off v0.8.3. spin-off 0.8.3 fixes native connections that, after a write refused with "database is locked", stayed unable to write and read an old snapshot once the lock was gone (rubyspins/spinoff#16).

## [0.5.2] - 2026-12-12

### Added

- `bin/installed-pair` proves the road and spin-off gems work together once installed. It builds both from clean exports, installs only the packages into a scratch gem home, and runs `examples/installed` (POST, GET, missing, duplicate, restart) on Rack and as a native binary from that bundle. It also checks Road alone, spin-off alone, and that `road-build` refuses another compiler revision.
- `examples/installed`: the smallest app using Road and Spinoff from their gems.

### Changed

- `require "road/sqlite"` without the spin-off gem raises a LoadError that names the gem and the version to add, on CRuby. It used to fail with `cannot load such file -- spinoff/sqlite`. When a native build fails and the bundle has no spin-off, `road-build` says so.
- The documented spin-off requirement is `">= 0.8.2", "< 0.9"` (was `"~> 0.2"`), and Road's own bundle uses spin-off v0.8.2 (was v0.2.0). docs/getting-started.md shows the Gemfile with release tags until the gems are published.

## [0.5.1] - 2026-12-12

### Fixed

- Workers and the jobs process stop, as at SIGTERM, when their parent dies without stopping them (SIGKILL, an out-of-memory kill). Before, they kept serving on the port with no supervisor, and a restarted server shared the port with them.

## [0.5.0] - 2026-12-12

### Changed

- SIGTERM stops `Road::Server` gracefully within `SHUTDOWN_TIMEOUT` seconds (default 5). Workers stop accepting, close idle keep-alive connections, send WebSockets a 1001 close, and finish requests under way, including uploads still arriving and file responses being read. Whatever is left at the deadline is cancelled: an unfinished upload never reaches the app and its temporary file is removed. The parent waits for its workers and kills one still running a second after the deadline. The jobs process lets a running job finish and starts no other. A repeated SIGTERM, as systemd's default KillMode sends, changes nothing. Before, every process exited at once, cutting responses, downloads and jobs, closing WebSockets without a close frame, and leaving upload temporary files behind. docs/operations.md covers readiness, deadlines, restarts and job idempotence.
- On CRuby, a response write gives up after 5 s without progress, as native writes always have. Before, a client that stopped reading could hold a CRuby worker indefinitely.

### Fixed

- A native write interrupted by a signal while waiting for a slow reader no longer fails the response.

## [0.4.3] - 2026-12-12

### Added

- `road/cli`: an opt-in command line for a compiled service. It provides `help`, `version`, `doctor`, `task list`, `task NAME`, `routes` (read from the routing table) and registered commands, with exit statuses 0, 1 and 2. `road/schema_status` adds a read-only `db status`. The board example uses both.

### Fixed

- CRuby apps that require `road/server` boot under Bundler again. The WebSocket handshake no longer needs the `base64` gem, which Ruby 3.4 dropped from the default gems.

## [0.4.2] - 2026-12-12

### Fixed

- On CRuby, overlapping Rack calls and nested `App.call`s each keep their own request context. Before, a request that overlapped another could read the other request's path, params and session, and send an empty body. Native builds are unchanged and still run one request at a time per process.

## [0.4.1] - 2026-12-12

### Added

- Set and delete cookies on an explicit shared domain. Cookie deletion accepts the same security attributes as setting a cookie.
- `road/testing` provides an in-process HTTP test client with the same request and response API on CRuby and Spinel.
- Add opt-in integer and boolean readers for query and form parameters.
- Add opt-in ETags and conditional GET and HEAD responses.

## [0.4.0] - 2026-12-12

### Added

- Serve WebSocket routes from the native Road server.
- Parse nested form and query parameters and accept additional native build inputs.

## [0.3.3] - 2026-12-11

### Added

- `road-build --gem NAME` compiles another gem of the app's bundle in.

### Fixed

- Path parameters and `*splat` are percent-decoded: `/kanji/:character` got `%E6%97%A5` instead of
  日. `+` stays a plus, as in any path.
- Under a Rack server a query value without escapes is UTF-8, not bytes, like every other one.

### Changed

- `Road::SPINEL` uses the compiler fixes needed by larger native apps.

## [0.3.2] - 2026-12-11

### Changed

- `Road::SPINEL` moves to rubyspins/spinel `c12e1d7d8`, the tip of our fork, whose code is now the same as upstream
  `4c80f438f`: all our fixes are upstream. Build Spinel from that commit; `road-build` refuses another.

## [0.3.1] - 2026-12-10

### Changed

- `Road::SPINEL` moves to rubyspins/spinel `0cc25cc17`, the tip of our fork: upstream `c37cf0644` plus our fixes. New
  there: a braceless keyword hash reaches a method found at run time whose parameter takes a Hash
  of any keys (`Product.where(id: 1).update(stock: 2)` raised NoMethodError in a binary).
  Build Spinel from that commit; `road-build` refuses another.

## [0.3.0] - 2026-12-10

### Added

- `server.every(300) { ... }` on `Road::Server` runs a job in one process of its own beside the
  workers, so it can block without holding up requests. Errors are logged and the job runs again.
- `road/jwt`: `Road::JWT.encode` and `decode` for HS256 tokens, compatible with ruby-jwt.
- `road/secure`: `Road.secure_compare`, `base64url` and `unbase64url` without linking openssl
  (`road/session` still provides them).

## [0.2.3] - 2026-12-10

### Fixed

- `log_requests` flushes each line. A native binary block-buffers stdout into a pipe, so under
  journald or `podman logs` the lines appeared only when the buffer filled or the process exited.

## [0.2.2] - 2026-12-09

### Changed

- `Road::SPINEL` moves to rubyspins/spinel `514effe1f`: upstream `bd5e40b95` plus the openssl
  fixes an id_token verifier needs (EC and RSA verification, the ASN.1 constructor methods,
  Ed25519 public keys). Build Spinel from that commit; `road-build` refuses another.

## [0.2.1] - 2026-12-09

### Changed

- The development Gemfile takes spin-off from its `v0.2.0` tag instead of a branch.

### Fixed

- An app that uses `openssl` without `sessions` compiles natively. The session store was
  nil without sessions, and Spinel bound `store.load` on it to `OpenSSL::X509::Certificate.load`;
  it is now always a store, the no-op `SessionStore` until `sessions` replaces it. Probe:
  `probes/api/openssl_no_sessions.rb`.

## [0.2.0] - 2026-12-09

The app API (milestone M2 groundwork) and the Roda features the games backend needs.

Breaking: route blocks now take only the path captures and call helpers without a
receiver (`get "/posts/:id" do |id| html ... end`); see [docs/road-api.md](docs/road-api.md).
Apps need `bin/server.rb migrate` before `serve` (the board unit runs it in `ExecStartPre`).

### Added

- Helpers: `params` (path, form and query merged), `query`, `form`, `body`, `json_body`,
  `header`, `cookie`/`cookies`, `path`, `request_method`, `host`, `ip`; `text`, `html`,
  `json` (encodes a Hash or Array), `status`, `content_type`, `set_header`, `set_cookie`,
  `delete_cookie`; `req` and `res` for the objects themselves.
- `halt`, `redirect` (halts) and `not_found!`, through `Road::Halt`.
- Roda `json` semantics: a route, `not_found` or `error` block returning a Hash or Array
  answers it as JSON, and `halt 404, {error: "..."}` takes a Hash or Array body.
- `before`/`after` filters scoped by path prefix, `not_found` and `error` handlers.
- `on "/prefix"` nesting and `mount "/prefix", OtherApp`, resolved at boot.
- Typed path segments: `:id(int)` matches digits only and passes an Integer.
- `default_headers "x-frame-options" => "DENY"`: headers on every response, 404/405/500
  included; a route can overwrite them.
- `log_requests`: opt-in `GET /posts/1 200 0.215ms` line per request on stdout.
- `cors origins: [...]` (`lib/road/cors.rb`): preflight answers and `access-control-*`
  headers, in place of rack-cors.
- `host` and `ip` (Rack's `request.ip` rules over `X-Forwarded-For` / `X-Real-IP`).
- Multipart form uploads: `upload(name)` / `uploads` give `Road::Upload`; text fields join
  `form` and `params`.
- Big files stay off the heap: bodies over `SPOOL_AT` (1 MiB) spool to owner-only temp
  files as they arrive, multipart files stream into their own temp files (`Upload#path`,
  `save_as` moves them), `send_file` streams from disk (Rack: a `FileBody` with `to_path`),
  and garbage is collected every 32 MB moved. `bin/membench` checks the peak RSS of a big
  upload and download against a ceiling.
- Static files: `static "/assets", "public"`.
- Precompiled ERB views: `bin/road-views` turns `views/**/*.erb` into one Ruby module of
  view methods; the board example uses it, with `:id(int)` routes.
- Signed cookie sessions (`sessions secret:`, `session`) and CSRF protection
  (`csrf_protection`, `csrf_token`, `csrf_tag`) in `lib/road/session.rb`.
- `bin/road-build ENTRY -o OUT`: one app, one native executable, with the pinned Spinel
  checked. App entries take `migrate` or `serve`.
  [docs/deploy-many-apps.md](docs/deploy-many-apps.md): one binary, unit, port and SQLite
  per app, with RSS.
- `bin/release`: cuts a release from Unreleased and tags it.
- `Road::SQLite`: `column_count`, `column_name`, `column_type`, `float`, `bind_float`, `bind_null`.
- `docs/sequel-on-spinel.md`: why Road uses
  [Spinoff](https://github.com/rubyspins/spinoff) instead of Sequel.
- `probes/bench`: Road against Rails, Sinatra, Hanami and Roda ([docs/benchmarks.md](docs/benchmarks.md)).

### Changed

- HEAD answers from the GET route without a body; more status texts.
- `Road::Server` takes `MAX_BODY` (bytes, default 64 KiB) from the environment.
- `Road::SQLite` is now Spinoff's SQLite connection from the optional `spin-off` gem
  (`require "spinoff/sqlite"`; add `gem "spin-off", "~> 0.2"` to use `road/sqlite`); Road
  no longer keeps its own copy.
- Road ships as the gem `road` (`road.gemspec`, MIT), with `road-build` as its executable.
  `Road::SPINEL` names the Spinel revision a release is verified on.
- Verified on Spinel master `b0c011c47` (was `300660eb1`), which fixes `case x when CONST`
  across namespaces.

## [0.1.0] - 2026-12-01

First server PoC (milestone M0, `docs/server-poc.md`).

- Road core: segment-tree router with `:params` and trailing `*splat`, 404/405 with
  `Allow`, `Request` (params, query, form, headers) and `Response` (html, json, text,
  redirect), `Road.call(env)` for Rack on CRuby.
- `Road::Server`: single-threaded HTTP/1.1 event loop with forked workers, keep-alive,
  pipelining, header/body limits, idle timeout and clean SIGTERM exit.
- Native transport over epoll (Linux) or kqueue (macOS) and raw descriptors through FFI.
- `Road::SQLite`: prepared statements over libsqlite3 through FFI, the sqlite3 gem on CRuby.
- Board example app, k6 load kit, guarded staging deploy and the temporary VPS tooling.
- Verified on Spinel `300660eb1`.

[Unreleased]: https://github.com/rubyspins/spin-road/compare/v0.21.1...HEAD
[0.21.1]: https://github.com/rubyspins/spin-road/compare/v0.21.0...v0.21.1
[0.21.0]: https://github.com/rubyspins/spin-road/compare/v0.20.2...v0.21.0
[0.20.2]: https://github.com/rubyspins/spin-road/compare/v0.20.1...v0.20.2
[0.20.1]: https://github.com/rubyspins/spin-road/compare/v0.20.0...v0.20.1
[0.20.0]: https://github.com/rubyspins/spin-road/compare/v0.19.1...v0.20.0
[0.19.1]: https://github.com/rubyspins/spin-road/compare/v0.19.0...v0.19.1
[0.19.0]: https://github.com/rubyspins/spin-road/compare/v0.18.2...v0.19.0
[0.18.1]: https://github.com/rubyspins/spin-road/compare/v0.18.0...v0.18.1
[0.18.0]: https://github.com/rubyspins/spin-road/compare/v0.17.1...v0.18.0
[0.17.1]: https://github.com/rubyspins/spin-road/compare/v0.17.0...v0.17.1
[0.17.0]: https://github.com/rubyspins/spin-road/compare/v0.16.2...v0.17.0
[0.16.2]: https://github.com/rubyspins/spin-road/compare/v0.16.1...v0.16.2
[0.16.1]: https://github.com/rubyspins/spin-road/compare/v0.16.0...v0.16.1
[0.16.0]: https://github.com/rubyspins/spin-road/compare/v0.15.0...v0.16.0
[0.15.0]: https://github.com/rubyspins/spin-road/compare/v0.14.2...v0.15.0
[0.14.2]: https://github.com/rubyspins/spin-road/compare/v0.14.1...v0.14.2
[0.14.1]: https://github.com/rubyspins/spin-road/compare/v0.14.0...v0.14.1
[0.14.0]: https://github.com/rubyspins/spin-road/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/rubyspins/spin-road/compare/v0.12.4...v0.13.0
[0.12.4]: https://github.com/rubyspins/spin-road/compare/v0.12.3...v0.12.4
[0.12.3]: https://github.com/rubyspins/spin-road/compare/v0.12.2...v0.12.3
[0.12.2]: https://github.com/rubyspins/spin-road/compare/v0.12.1...v0.12.2
[0.12.1]: https://github.com/rubyspins/spin-road/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/rubyspins/spin-road/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/rubyspins/spin-road/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/rubyspins/spin-road/compare/v0.9.1...v0.10.0
[0.9.1]: https://github.com/rubyspins/spin-road/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/rubyspins/spin-road/compare/v0.8.3...v0.9.0
[0.8.3]: https://github.com/rubyspins/spin-road/compare/v0.8.2...v0.8.3
[0.8.2]: https://github.com/rubyspins/spin-road/compare/v0.8.1...v0.8.2
[0.8.1]: https://github.com/rubyspins/spin-road/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/rubyspins/spin-road/compare/v0.7.2.pre1...v0.8.0
[0.7.2.pre1]: https://github.com/rubyspins/spin-road/compare/v0.7.1...v0.7.2.pre1
[0.7.1]: https://github.com/rubyspins/spin-road/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/rubyspins/spin-road/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/rubyspins/spin-road/compare/v0.5.2...v0.6.0
[0.5.2]: https://github.com/rubyspins/spin-road/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/rubyspins/spin-road/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/rubyspins/spin-road/compare/v0.4.3...v0.5.0
[0.4.3]: https://github.com/rubyspins/spin-road/compare/v0.4.2...v0.4.3
[0.4.2]: https://github.com/rubyspins/spin-road/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/rubyspins/spin-road/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/rubyspins/spin-road/compare/v0.3.3...v0.4.0
[0.3.3]: https://github.com/rubyspins/spin-road/compare/v0.3.2...v0.3.3
[0.3.2]: https://github.com/rubyspins/spin-road/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/rubyspins/spin-road/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/rubyspins/spin-road/compare/v0.2.3...v0.3.0
[0.2.3]: https://github.com/rubyspins/spin-road/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/rubyspins/spin-road/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/rubyspins/spin-road/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/rubyspins/spin-road/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/rubyspins/spin-road/releases/tag/v0.1.0

# Routing

Define HTTP routes, scope them with prefixes and filters, handle errors, and set request policies such as
headers, CORS, request IDs, and rate limits.

```ruby
require "road"

class Blog < Road
  before "/admin" do
    halt 401, "Sign in first" unless cookie("admin") == "yes"
  end

  get "/" do
    html Views.layout(title: "Blog") { Views.index(posts: Posts.latest(20)) }
  end

  on "/posts" do
    post do
      title = params["title"].to_s.strip
      halt 422, "Title is required" if title.empty?
      redirect "/posts/#{Posts.create(title)}", 303
    end

    get ":id(int)" do |id|
      post = Posts.find(id) or not_found!
      html Views.layout(title: post.title) { Views.show(post: post) }
    end
  end

  mount "/admin", Admin

  not_found { html Views.not_found }
  error { |e| html Views.oops }
end
```

To start it, `server.rb` runs `Road::Server.from_env(Blog.handler).run` on Ruby and natively. Under a Rack
server, put `run Blog` in `config.ru`.

## How routes work without metaprogramming

Sinatra runs each route block with `instance_exec`, so helpers are instance methods on a fresh app object.
Spinel cannot compile `instance_exec` of a stored block. Road gets the same look from plain Ruby: a block
written in a class body already has `self` set to the app class, so every helper (`params`, `html`, `halt`,
`json`) is a **class method** that reads and writes the active request through `Road::CURRENT`.

A native worker handles one request at a time on a single-threaded event loop. Apps that opt in to
[`road/threads`](operations.md#serving-concurrent-slow-requests-roadthreads) give each worker thread its
own request context.

On CRuby, `Road::CURRENT` uses the calling thread's context, restoring the outer one in `ensure` so
overlapping Rack threads and nested `App.call` or `App.serve` calls stay isolated. Still run Rack with one
thread per process (`puma -t 1:1` or a forking server): Road isolates its own request state, not your
database connections or app globals.

Three rules follow from this:

- Route blocks receive path captures as arguments, in order: `get "/u/:uid/p/:pid" do |uid, pid|`.
- Call helpers without a receiver. Use `req` and `res` when you want the request or response object.
- Write app-specific helpers as plain `def` methods in a module and mix them in with `extend AccountHelpers`.
  A plain `def` in the app class is an instance method, which route blocks cannot call.

## Verbs and path patterns

Road provides `get`, `post`, `put`, `patch`, `update`, `delete`, `options`, and `head`. `update` registers
both `PATCH` and `PUT` for the same block.

| Pattern segment | Matches | Block argument |
| --- | --- | --- |
| `posts` | Exact literal segment | — |
| `:id(int)` | 1 to 18 ASCII digits (fits a 64-bit Integer on both runtimes) | `Integer` (`params` keeps the `String`) |
| `:slug` | Any non-empty segment, percent-decoded | `String` |
| `*rest` | Trailing remainder of the path (must be the last segment) | `String` |

Routes live in a precomputed segment tree. Precedence is **static** > **`:name(int)`** > **`stem.:ext`** >
**`:param`** > **`*splat`**, with backtracking when a branch dead-ends.

- An unknown path answers `404`.
- A known path called with another method answers `405` with an `Allow` header.
- `HEAD` uses the `GET` route when there is no explicit `HEAD` route, and sends no body.

## Grouping with `on` and `mount`

`on "/prefix"` nests routes and filters to any depth. Patterns inside are relative, and an empty pattern
matches the prefix itself. Everything resolves into plain segment-tree patterns at boot, so nesting costs
nothing per request.

```ruby
on "/api" do
  before { halt 401 unless header("x-api-key") == ENV.fetch("API_KEY") }

  on "/posts" do
    get { Posts.all }
    get ":id(int)" do |id|
      Posts.find(id) or not_found!
    end
  end
end
```

`mount "/prefix", OtherApp` copies another Road class's routes and its `around`, `before`, and `after`
filters under the prefix at boot. The mounted app's `not_found`, `error`, and `default_headers` are not
copied; the mounting app handles those for every request.

## Optional segments and named routes

**Optional segments (`road/optional_routes`).** Require `road/optional_routes` to write optional `(...)`
groups and `.:format` suffixes. Road expands them into plain segment-tree routes at boot, so runtime
matching stays just as fast. Absent parameters arrive as `nil` in the block. Up to 6 optional groups are
allowed per route.

```ruby
require "road/optional_routes"

class App < Road
  get "/posts/:id(int)(.:format)" do |id, format|
    format == "json" ? json(Posts.find(id)) : html(Views.post(id: id))
  end

  get "/archive(/:year(int)(/:month(int)))" do |year, month|
    text "#{year || "all"}/#{month || "all"}"
  end
end
```

**Named routes (`road/paths`).** Add `as: :name` to a route (lowercase letters, digits, and `_`, starting
with a letter). `update` attaches `as:` to the `PATCH` route so the name stays unique. Run
`road paths ENTRY.rb [OUT.rb]` (`--check` in CI) to generate plain `def self.<name>_path(...)` methods on
`Paths` using `Road::PathHelpers` (`segment`, `splat`, and `with_query`), with no runtime `define_method`.
Inside a `Road` subclass, call `Paths.post_path(id)` directly.

```ruby
require "road/paths"

class App < Road
  get "/posts", as: :posts do
    html Views.index
  end

  get "/posts/:id(int)", as: :post do |id|
    html Views.show(id: id)
  end
end
```

## Filters

Filters run in declaration order for every request under their prefix (or every request when no prefix is
given), including 404s. Inside `on "/prefix"`, a filter's prefix is joined to the surrounding `on` prefix.
A prefix segment `:name` matches any non-empty segment, and `:name(int)` matches digits only.

- **`before(prefix = "") { }`** runs before the route. Calling `halt` or `redirect` stops later `before`
  filters and skips the route.
- **`after(prefix = "") { }`** runs after the route, including after `halt`, `redirect`, `404`, `405`, and
  errors raised in a route.
- **`around(prefix = "") { |req, rest| ... }`** wraps everything inside it on both runtimes. Call
  `res = rest.call` to run inner `around` blocks, `before` filters, the route (or 404/405), and `after`
  filters, and get back the `Road::Response`.

```ruby
around "/api" do |req, rest|
  halt 401, { error: "unauthorized" } unless req.header("x-api-key") == ENV.fetch("API_KEY")
  res = rest.call
  res["x-request-source"] = "road"
  res
end
```

The first `around` block registered is the outermost. A block that answers without calling `rest.call`
(`halt`, `redirect`, or writing `res`) skips inner `around` blocks, `before` filters, the route, and `after`
filters. Calling `rest.call` a second time returns the same `Response` without running anything again.

Exact request order: `default_headers` -> outer `around` -> inner `around` -> `before` -> route (or 404/405)
-> `after` -> inner `around` returns -> outer `around` returns -> session save -> request log.

## Missing pages and errors

- **`not_found { }`** runs for unmatched paths and explicit `not_found!` calls. The status is already `404`.
- **`error { |e| }`** runs when a route or filter raises a `StandardError`. Road logs the error to stderr,
  resets the response (dropping headers and cookies set before the failure), re-applies `default_headers`
  and any request ID header, and sets the status to `500`.

For both handlers, the last block registered wins, and returning a `Hash` or `Array` sends it as JSON when
the block wrote no body.

## Request policies

### Form method override

HTML forms only send `GET` and `POST`. Call `method_override` in the app class to let a `POST` form carrying
`_method` (`PUT`, `PATCH`, or `DELETE`, case-insensitive) dispatch under that method before filters, logs,
and the route run. It is off by default.

It applies only to `application/x-www-form-urlencoded` and `multipart/form-data` `POST` bodies, and only
when the matched path has a `PUT`, `PATCH`, or `DELETE` route. Query strings and other methods or content
types are ignored. Before dispatch, the server reads up to the highest `max_body:` among the candidate
routes at that path, then enforces the matched route's own limit (`413`).

### Default headers and Content-Security-Policy

`default_headers` sets headers at the start of every response — `404`, `405`, halts, and `500` included —
before filters and routes run, so a route can still overwrite or delete them. Later calls add or replace
names, and `nil` removes one.

Road sets two without being asked:

| Header | Value | What it stops |
| --- | --- | --- |
| `x-frame-options` | `SAMEORIGIN` | Other sites showing your pages in a frame (clickjacking) |
| `x-content-type-options` | `nosniff` | Browsers guessing that a file is a script |

```ruby
default_headers "x-frame-options" => "DENY" # stricter: no frames at all
default_headers "x-frame-options" => nil    # let other sites embed this app
content_security_policy default_src: :self, img_src: [:self, "data:", "https:"]
```

`content_security_policy` writes `content-security-policy` through `default_headers`. Symbols become quoted
keywords (`:self` -> `'self'`, `:unsafe_inline` -> `'unsafe-inline'`, `:none` -> `'none'`), Strings stay as
written, underscores in directive names become hyphens, an empty `Array` produces a directive with no
sources, and directive order is preserved. A later call replaces the policy. A `;`, CR, or LF raises
`ArgumentError`.

### CORS (`road/cors`)

Require `road/cors` and declare `cors` at the top of the app class (before your own filters):

```ruby
require "road/cors"

class Api < Road
  cors origins: ["https://app.example.com"],
       methods: %w[GET POST PUT DELETE],
       headers: ["Content-Type", "Authorization"],
       expose: ["X-Request-Id"],
       max_age: 600,
       credentials: true
end
```

Defaults: `methods:` allows all seven HTTP verbs, `headers: ["*"]`, `expose: []`, `max_age: 600`,
`credentials: false`.

A `before` filter answers preflights (`OPTIONS` with `Access-Control-Request-Method`) from an allowed origin
with `204`, the allowed methods, allowed headers (`"*"` echoes what was asked), and `max_age`. An `after`
filter adds `access-control-allow-origin` (and `access-control-allow-credentials` /
`access-control-expose-headers` on non-preflight replies) to every response for that origin, `404` and `500`
included. `origins: ["*"]` allows any origin; with `credentials: true` the origin is echoed back instead of
`*`, and `vary: origin` is added whenever the header depends on the origin. Other origins get no CORS
headers.

### Request logging and request IDs

- **`log_requests`** is off by default. When enabled, it prints one flushed line per request to stdout after
  the response finishes (`404`, halts, and `500` included): `GET /posts/1 200 0.215ms` (method, path without
  query, status, duration in milliseconds to three decimals). Pass a block (`log_requests { fake_seconds }`)
  to inject a clock in tests.
- **`request_ids`** is off by default. It creates one ID per request using a fork-isolated random prefix and
  monotonic counter (with no OpenSSL dependency), sets the response header on ordinary and error responses,
  exposes `request_id` and `req.request_id`, and appends `request_id=<id>` to request and error logs.

```ruby
request_ids header: "X-Request-Id", trust_proxy: :private
log_requests
```

An inbound header is accepted only when `trust_proxy:` allows it (`false` never, `true` always, `:private`
for loopback/private peers, or an `Array` of trusted proxy addresses) and the value is 1 to 128 bytes of
`[A-Za-z0-9._:-]`. Malformed or untrusted values are ignored. Pass a block (`request_ids { next_id }`) for
deterministic IDs in tests.

### Rate limiting (`road/rate_limit`)

Require `road/rate_limit` for an in-memory, per-process fixed-window limiter you can call in any route or
`before` filter:

```ruby
require "road/rate_limit"

class App < Road
  rate_limits max_keys: 10_000

  post "/login" do
    rate_limit "login", to: 10, within: 180
    # ...
  end

  post "/sign-in" do
    rate_limit("login", to: 10, within: 180) do |retry_after|
      flash["alert"] = "Try again in #{retry_after} seconds."
      redirect "/sign-in", 303
    end
  end

  before "/api" do
    rate_limit "api", to: 100, within: 60, by: current_user_id
  end
end
```

By default it keys on `client_ip` (never `ip`; IPv6 addresses are grouped by `/64`, and unknown peers share
`""`). Keys longer than 200 bytes are hashed. When allowed, `rate_limit` returns `true`. Over the limit, it
sets `Retry-After` and halts with `429 Too Many Requests`, or yields `retry_after` (whole seconds) to the
block without halting (returning `false` if the block does not halt).

It is thread-safe under `road/threads` and Puma. Memory stays bounded by `max_keys:` (default `10_000`;
`clock:` can also be injected for tests): when full, expired entries are dropped first, then 1% of entries
with the fewest hits first and blocked entries last (soonest to expire first), so a flood of new keys cannot
evict a blocked visitor and a flood of blocked keys cannot lock out everyone else.

**Per-process counts:** with `WORKERS=4` (or 4 Puma workers), each process counts for itself, so a visitor
can get up to four times the limit across workers. For a strict cross-process limit, enforce it at the
reverse proxy in front.

## Running a route on the event loop

With `THREADS` above zero (`road/threads`), every route runs on a pool thread (`on: :pool`, the default):
the event loop parses the request, hands it to the pool, and waits on a wake-up pipe. For a tiny route that
always finishes in microseconds, mark it `on: :loop` to skip the hand-off:

```ruby
get "/up", on: :loop do
  text "ok"
end

post "/photos", on: :pool do
  save(upload("file"))
end
```

Filters, sessions, params, `halt`, errors, and `404`s behave the same because it is the same dispatch. A
route that streams, sends a file, opens `events`, or upgrades to a WebSocket still runs its block on the
loop and hands the reply off as usual.

**While an `on: :loop` route runs, that worker serves nothing else.** Never mark a route that queries a
database, hashes a password, reads an upload, or calls another service. Extra `WORKERS` isolate other
workers, but open connections on the stalled worker still wait.

`on:` works beside `max_body:` and `as:` on every verb (`update` applies it to both `PATCH` and `PUT`). Any
value other than `:loop` or `:pool` raises `ArgumentError` at boot. Without `THREADS` every route already
runs on the loop; under Rack the option is ignored. Measure first: the gain is largest on CRuby, and when
the route's own work dominates, there is nothing to save.

## Limits and exceptions

- **Per-route body limit (`max_body:`).** Pass `max_body: bytes` on any verb (for example
  `post "/upload", max_body: 3 * 1024 * 1024`). A larger body gets `413 Content Too Large` before any filter
  or route runs, on both runtimes, decided from the request headers or as chunked bytes decode. The limit
  covers the whole body, including multipart boundaries and part headers.
- **Default body and header limits.** Routes without `max_body:` inherit `MAX_BODY` natively (64 KiB by
  default; raise via the `MAX_BODY` env var) and have no Road limit under Rack. The native server rejects
  request heads over `MAX_HEAD` (8 KiB) with `431`.
- **Chunked bodies and `Expect: 100-continue`.** The native server decodes `Transfer-Encoding: chunked`
  (spooling past `SPOOL_AT`, 1 MiB by default, and dropping trailers), answers `Expect: 100-continue` only
  after size and route checks pass (`417` for other `Expect` values), and answers `400` and closes on
  conflicting, repeated, or malformed framing. Under Rack, Road checks declared length and reads at most one
  byte past `max_body:` before dispatch, spooling past `SPOOL_AT`.
- **Validation errors at boot.** Invalid `max_body:`, invalid `on:`, non-trailing `*splat`, invalid `as:`
  route names, more than 6 optional groups, `;`/CR/LF in `content_security_policy`, and invalid `request_ids`
  options raise `ArgumentError` when the class loads.

## Probes

`probes/api/routing.rb`, `probes/api/typed.rb`, `probes/api/hooks.rb`, `probes/api/around.rb`,
`probes/around_http.rb`, `probes/rack/around_threads.rb`, `probes/api/default_headers.rb`,
`probes/api/content_security_policy.rb`, `probes/api/request_log.rb`, `probes/api/request_ids.rb`,
`probes/rack/request_ids.rb`, `probes/api/cors.rb`, `probes/api/rate_limit.rb`, `probes/rate_limit_http.rb`,
`probes/rack/rate_limit.rb`, `probes/api/method_override.rb`, `probes/rack/method_override.rb`,
`probes/api/optional_routes.rb`, `probes/api/paths.rb`, `probes/tools/paths_command.rb`,
`probes/loop_routes.rb`, `probes/body_limit.rb`, `probes/rack/body_limit.rb`, `probes/chunked.rb`,
`probes/api/chunked_decoder.rb`, `probes/rack/isolation.rb`.

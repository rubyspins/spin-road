# App API

Everything you can write in a Road app, to look up while you work. If you're new, start with
[Getting Started](getting-started.md) and come back when you have a question.

- [Routing](#routing-class-level), [reading the request](#request-helpers) and [answering it](#response-helpers)
- [Testing](#testing-routes-in-process)
- [Coming from Sinatra or Roda](#inventory-sinatra-and-roda-against-road)
- [Rack middleware](#rack-middleware) and what to use instead
- [Background workers](#background-workers) and [WebSockets](#websockets-and-nested-form-fields)
- [Form and query values as numbers](#typed-query-and-form-parameters)
- [Caching pages](#page-cache-static-cache-and-gzip) and [answering 304](#conditional-get-and-head)
- [Your program's own commands](#a-command-line-for-the-binary)
- [Type signatures](#type-signatures)

"Probe" in the tables names the script that checks a feature on Ruby and natively.

## What a Road app looks like

```ruby
require "road"
require_relative "repos/posts"
require_relative "views" # made from views/*.erb by road views

class Blog < Road
  POSTS = Posts.new

  before "/admin" do
    halt 401, "Sign in first" unless cookie("admin") == "yes"
  end

  get "/" do
    html Views.layout(title: "Blog") { Views.index(posts: POSTS.latest(20)) }
  end

  on "/posts" do
    post do
      title = params["title"].to_s.strip
      halt 422, "Title is required" if title.empty?
      redirect "/posts/#{POSTS.create(title)}", 303
    end

    get ":id(int)" do |id|
      post = POSTS.find(id) or not_found!
      html Views.layout(title: post.title) { Views.show(post: post) }
    end
  end

  on "/api" do
    get "/posts/:id" do |id|
      post = POSTS.find(id.to_i) or not_found!
      json post.to_h                    # a Hash or Array is encoded, a String is sent as is
    end

    post "/posts" do
      data = json_body                  # malformed JSON halts with 400
      status 201
      json({"id" => POSTS.create(data["title"].to_s)})
    end
  end

  get "/login" do
    set_cookie "admin", "yes", max_age: 3600
    redirect "/admin"
  end

  mount "/admin", Admin                 # another Road class, under a prefix

  not_found { html Views.not_found }
  error { |e| html Views.oops }         # any StandardError from a route or filter
end
```

To start it, `server.rb` runs `Road::Server.from_env(Blog.handler).run`, on Ruby and natively. For a Rack server, put
`run Blog` in a `config.ru`.

### How it reads like Sinatra without metaprogramming

Sinatra runs each route block with `instance_exec`, so `self` is a new app instance and
`params`, `halt` and `json` are instance methods. Spinel refuses that shape
(`instance_eval` of a stored block, see "Refusals" below). Road gets the same look from
plain Ruby: a block written in a class body already has `self` = the app class, so the
helpers are **class methods** that Road defines once. They read and write the request
in flight through `Road::CURRENT`, one context per process.

That works because a native Road process handles one request at a time: each worker is
a single-threaded event loop. Apps that need threads can
[ask for them](operations.md#serving-concurrent-slow-requests-roadthreads), and each thread then has its own request.

On CRuby, `Road::CURRENT` reads the calling thread's context. Each Rack call (and each
`serve`) sets a fresh one and restores the caller's afterwards, in an `ensure`. So
overlapping Rack threads and nested `App.call`s inside a route keep their own request,
response and session. That branch is CRuby-only and folds away before Spinel analyses
the file. Still run the Rack server with one thread per process (`puma -t 1:1`,
or any forking server). The isolation covers Road's own state, not your
database connections or app globals. Probe: `probes/rack/isolation.rb` (CRuby only).

The rules that follow from this:

- Route blocks receive the path parameters, in order: `get "/u/:uid/p/:pid" do |uid, pid|`.
- Helpers are called without a receiver. `req` and `res` are there when you need the
  objects themselves (`res.status`, `req.headers`).
- App-specific helpers are class methods. Write them as plain `def`s in a module and name it
  in the app class: `extend AccountHelpers`. A plain `def` in the app class itself is an
  instance method, which routes can't call.

## Reference

### Routing (class level)

| API | Meaning |
| --- | --- |
| `get/post/put/patch/delete/options/head pattern do \|*captures\| ... end` | A route. Segments: literal, `:name`, `:name(int)`, trailing `*rest`. Static beats `:name(int)` beats `:param` beats `*splat`, with backtracking. `:name(int)` matches 1 to 18 ASCII digits (a 64-bit Integer on both runtimes) and passes the block an Integer; `params` keeps the matched String; a filter prefix with `:name(int)` also only covers digits |
| `post "/upload", max_body: 3 * 1024 * 1024 do ... end` | A body limit for this route, in bytes (any verb). A larger body gets 413 before any filter or the route runs, on both runtimes, decided from the request head (or as chunked bytes decode) before exceeding the limit. Other routes keep the default: `MAX_BODY` natively (64 KiB), none from Road under Rack. The limit covers the whole body, multipart boundaries and headers included. Rack checks the declared length and reads at most one byte beyond the limit before dispatch, spooling large bodies to disk. The native server decodes `Transfer-Encoding: chunked` (spooling past `SPOOL_AT`, dropping trailers, answering `Expect: 100-continue` only after size and route checks pass) and answers 400 and closes on conflicting, repeated or malformed framing. Probes: `probes/body_limit.rb`, `probes/chunked.rb`, `probes/api/chunked_decoder.rb` (both runtimes), `probes/rack/body_limit.rb` |
| `on "/prefix" do ... end` | Nesting, resolved at boot. Inside, patterns are relative (`get ":id"`, `post do`), filters are scoped to the prefix. Nests to any depth |
| `mount "/prefix", OtherApp` | Copies another Road class's routes and filters under a prefix at boot |
| `before(prefix = nil) { }`, `after(prefix = nil) { }` | Filters, in declaration order, for every request under the prefix (all requests without one), including 404s. A prefix segment `:name` matches any one segment |
| `around(prefix = "") { \|req, rest\| res = rest.call; ...; res }` | Wraps everything inside it, on both runtimes: `rest.call` runs the inner around blocks, the before filters, the route (or 404/405) and the after filters, and returns the Response. The first registered is the outermost. Order: default headers, outer around, inner around, before, route, after, inner returns, outer returns, session save, log. A block that never calls `rest` answers by itself (`halt 401`, `redirect`, or writing the response): the route and the after filters do not run. `halt` and errors in a block are answered as in a route (the error handler, 500). A second `rest.call` returns the same Response and runs nothing again. Scoped by the same prefix rules as filters; mounted apps' around blocks come along. Probes: `probes/api/around.rb`, `probes/around_http.rb`, `probes/rack/around_threads.rb` |
| `not_found { }` | Runs for unmatched paths and `not_found!`; the status is already 404 |
| `error { \|e\| }` | Runs when a route or filter raises a `StandardError`; the response was reset and the status is 500. The error is logged to stderr first |
| `method_override` | Lets an HTML form send PUT, PATCH or DELETE: a POST whose form has `_method` takes that method before filters, logs and the route. Off by default. The query string, other methods and other bodies are ignored, and so is the form where the path has no PUT, PATCH or DELETE route. A POST may be read up to the highest `max_body` of the routes at its path, then the matched route's own limit applies (413) |
| `default_headers "x-frame-options" => "DENY", ...` | Headers every response starts with, set before filters and the route run, so they can overwrite or delete them. 404, 405, halts and 500s carry them too (an error puts them back after resetting the response). A later call adds or replaces names; a mounted app's are not used. Probe: `probes/api/default_headers.rb` |
| `content_security_policy default_src: :self, img_src: [:self, "data:", "https:"]` | Sets `content-security-policy` through `default_headers`: `default-src 'self'; img-src 'self' data: https:`. Symbols are quoted keywords (`:unsafe_inline`, `:none`), Strings stay as written, underscores in directive names become hyphens, and order is kept. A `;` or a line break raises `ArgumentError`. A later call replaces the policy. Probe: `probes/api/content_security_policy.rb` |
| `log_requests` | Off by default. Prints one line per request to stdout once the response is complete, 404s, halts and 500s included: `GET /posts/1 200 0.215ms` (method, path without the query, status, duration in ms with three decimals). When `request_ids` is enabled, appends `request_id=<id>`. An optional block replaces the monotonic clock (`log_requests { fake_seconds }`) for reproducible output. Probe: `probes/api/request_log.rb` |
| `request_ids header: "X-Request-Id", trust_proxy: false, &generator` | Off by default. Generates one ID per request (using a fork-isolated per-process prefix and monotonic counter with no OpenSSL linkage, or an optional `&generator` block for deterministic tests), sets the response header on ordinary and error paths (200, 404, 405, halts, 500s), exposes `request_id` and `req.request_id` via per-request `Road::Context`, and appends `request_id=<id>` to request and error logs. Accepts an inbound header only when allowed by `trust_proxy:` (`true`, `:private`, or an Array of proxy peer addresses) and matching 1..128 bytes of `[A-Za-z0-9._:-]`; malformed or untrusted values are ignored. Probes: `probes/api/request_ids.rb`, `probes/rack/request_ids.rb` |
| `cors origins: [...], methods:, headers: ["*"], expose: [], max_age: 600, credentials: false` | `require_relative ".../lib/road/cors"`. A before filter answers a preflight (`OPTIONS` with `Access-Control-Request-Method`) from an allowed origin with 204, the methods, the headers (`"*"` echoes what was asked) and the max age; an after filter adds `access-control-allow-origin` (and `vary: origin`, credentials, expose) to every response for that origin, 404s and 500s included. `origins: ["*"]` allows any origin, echoed back when `credentials: true`. Other origins get no CORS headers. Probe: `probes/api/cors.rb` |
| `rate_limit name, to:, within:, by: nil` (`road/rate_limit`) | Opt-in (`require "road/rate_limit"`). Per-process fixed-window rate limit for routes and `before` filters, keyed by `client_ip` by default (never `ip`; an IPv6 address by its /64, which is what one connection usually has; unknown peers share one key `""`) or by `by:` (e.g. an account ID). Over the limit, sets `Retry-After` and halts with `429 Too Many Requests`, or yields `retry_after` (seconds) to an optional block without halting so the app can answer its own way (for example a flash message and `redirect`). Thread-safe under `road/threads` and Puma. Bounded memory (`rate_limits max_keys: 10_000`): drops expired entries first, then those with the fewest hits, and blocked ones last, the soonest to end first. So a flood of new keys does not reset a blocked visitor, and a flood of blocked keys does not lock out the others. **In-memory per process:** with `WORKERS=4` (or 4 Puma workers), a visitor can get up to four times the limit across workers; for a strict cross-process limit, enforce it at the reverse proxy (see the Rack middleware table below). Probes: `probes/api/rate_limit.rb`, `probes/rate_limit_http.rb`, `probes/rack/rate_limit.rb` |

Unknown paths answer 404. A known path with another method answers 405 with `Allow`.
`HEAD` uses the `GET` route when there is no `HEAD` route, and sends no body.

### Request helpers

| Helper | Returns |
| --- | --- |
| `params` | Path captures, then urlencoded form fields, then query fields, merged into one `Hash[String, String]`; path wins |
| `query`, `form` | Query string, and the urlencoded body or a multipart body's text fields, parsed on first use |
| `upload(name)`, `uploads` | Files of a `multipart/form-data` body as `Road::Upload` (`filename`, `content_type`, `size`, `path`, `data`, `save_as(dest)`), or nil. Big files never sit in memory: a body over `SPOOL_AT` (1 MiB) is spooled to an owner-only temp file as it arrives, the multipart scanner reads it a chunk at a time, and each file part goes to its own temp file (`path`). `save_as(dest)` creates missing parent directories and moves (or writes) it there (mode 0644); unsaved temp files are removed after the response. `data` reads the whole file, so use `path` or `save_as` for big ones. The native server refuses bodies over `MAX_BODY` (64 KiB unless the env var raises it). Bracketed keys stay flat (`params["players[0][id]"]`). Probes: `probes/api/multipart.rb`, `probes/server/check.rb`; peak RSS: `bin/membench` |
| `req.route_pattern` | The matched route as the app wrote it, such as `/posts/:id`, also in filters and the `error` block. Nil when no route matched. Unlike `path`, it holds nothing from the visitor, so it is safe in logs and error reports. Probe: `probes/api/route_pattern.rb` |
| `req.body_path` | The file holding a spooled body, or nil |
| `json_body`, `json_body { ... }` | `JSON.parse` of the body; malformed JSON halts with 400, or runs the block: `json_body { halt 400, {error: "invalid JSON"} }`. A block that does not halt gives `json_body` its value. Probe: `probes/api/json_body.rb` |
| `body` | Raw body String |
| `header(name)` | Request header (`req.header(name)`), case-insensitive, or nil |
| `bearer_token` | With `road/jwt`: the token after `Bearer ` in the Authorization header, or nil when it is missing or has another scheme. Probe: `probes/api/bearer_token.rb` |
| `cookie(name)`, `cookies` | Request cookie (`req.cookie(name)`) or all cookies, parsed on first use |
| `path`, `request_method` | As received, or the method `method_override` took from a form |
| `host` | The Host header without its port (Rack: `SERVER_NAME` as fallback) |
| `ip` | The client address like Rack's `request.ip`: the rightmost `X-Forwarded-For` entry that is not a private or loopback address, else `X-Real-IP`, else Rack's `REMOTE_ADDR`. It believes forwarding headers from any sender; prefer `client_ip` for rate limiting or audit trails. Probe: `probes/api/client.rb` |
| `client_ip` | Direct socket peer unless the peer is a private or loopback proxy (`Road.proxy_address?`), in which case `X-Forwarded-For` (rightmost non-proxy hop) or `X-Real-IP` wins, falling back to the peer. Returns `""` when the peer is unknown, never trusting unverified forwarding headers. `Road::Server` resolves the peer lazily on first use with no cost for other requests. Behind nginx/Caddy, configure the proxy to set `X-Forwarded-For` (for example `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;`) or `X-Real-IP` and connect over loopback/private space. A proxy or CDN that connects from a public address counts as the visitor itself. Probes: `probes/api/web_helpers.rb`, `probes/api/rate_limit.rb`, `probes/rate_limit_http.rb` |
| `req` | The `Road::Request` itself |
| `memo(:key) { ... }` | The block's value, worked out once per request: later calls with the same key return it (nil and false too) without running the block. Each worker thread has its own, and every request starts empty, so `memo(:user) { Users.find(session_user_id) }` can sit behind filters and helpers. Probes: `probes/api/memo.rb`, `probes/isolation.rb` |

### Response helpers

| Helper | Effect |
| --- | --- |
| `text(s)`, `html(s)` | Body with `text/plain` / `text/html; charset=utf-8` |
| `json(value)` | A String is sent as encoded JSON; a Hash or Array is encoded with `JSON.generate` |
| `status(code)` | Sets the status |
| `content_type(type)`, `set_header(name, value)` | Response headers (names are lowercased) |
| `set_cookie(name, value, path: "/", domain: nil, max_age: nil, http_only: true, same_site: "Lax", secure: false)` | Adds a `set-cookie` line; the value is percent-encoded |
| `delete_cookie(name, path: "/", domain: nil, http_only: true, same_site: "Lax", secure: false)` | Expires a cookie with `Max-Age=0` |
| `halt(status = nil, body = nil)` | Stops the route or filter at once; the response is sent as it stands (after filters still run). A Hash or Array body is sent as JSON (`halt 404, {error: "not_found"}`) |
| `stream(content_type = nil) { \|out\| ... }` | Streams chunks as the block produces them (`out << chunk`, `out.write(chunk)`). HTTP/1.1 chunked (HTTP/1.0 closes) under `Road::Server`; enumerable body under Rack. `after` filters and session save run before the first byte; `HEAD` and `304` (`etag`) skip the block; errors halfway close without the final chunk and log to stderr; vanished/slow clients raise `Road::StreamClosed` (running `ensure`). Holds its worker while the block runs. `params` and `header` read the request inside the block; session changes made there are not saved. Probes: `probes/streaming.rb`, `probes/rack/streaming.rb` |
| `events(keep_alive: 15.0) { \|socket\| ... }` | `require "road/events"` (loaded automatically by `road/server`). Opens a `text/event-stream` response without holding the worker: `socket.send_event(data, event:, id:)`, `socket.retry(ms)`, `socket.comment(text)`, `socket.subscribe(channel)`, `socket.unsubscribe(channel)`, `socket.every(seconds) { \|s\| ... }`, `socket.on_close { \|s\| ... }`, `socket.last_event_id`, `socket.close`. The block reads its request when it opens; `every`, `on_close` and broadcasts run outside any request, so capture what they need first. `Road.broadcast(channel, data, event:, id:)` delivers across workers and the jobs process. Probes: `probes/events.rb`, `probes/rack/events.rb` |
| A route block returning a Hash or Array | Sent as JSON when the block wrote no body, like Roda's `json` plugin; also for `not_found` and `error` blocks. Other return values are ignored. Probe: `probes/api/returns.rb` |
| `redirect(location, status = 302)` | Sets `location` and halts |
| `not_found!` | Halts into the `not_found` handler |
| `res` | The `Road::Response` itself |

A nil domain omits the Domain attribute and keeps the cookie host-only. To share a session
across subdomains, pass a configured domain explicitly, with an optional leading dot.
Pass the same domain and path when deleting the cookie. Road validates the domain's syntax
before adding a header and uses `Max-Age=0` for deletion. Apps that previously sent a past
`Expires` date should account for that difference. Both helpers are also available on `res`.

```ruby
domain = ENV.fetch("SESSION_COOKIE_DOMAIN", "").strip
domain = nil if domain.empty?
set_cookie "session", token, domain: domain, secure: true
set_cookie "callback", state, path: "/auth", secure: true
# On logout
delete_cookie "session", domain: domain, secure: true
```

`halt` and `redirect` are exceptions (`Road::Halt < Exception`, so `rescue => e` in app
code does not swallow them). They cost an exception only on the requests that use them.

## Testing routes in process

`require "road/testing"` loads a small test client that works on CRuby and in a native
Spinel probe. It exercises the app through `App.serve` without opening a socket.

```ruby
require "road/testing"

class Notes < Road
  NOTES = []

  post "/notes" do
    note = json_body.fetch("note")
    NOTES << note
    status 201
    {"note" => note}
  end

  get "/notes" do
    {"notes" => NOTES}
  end
end

client = Road::Testing::Client.new(Notes)
created = client.request("POST", "/notes",
                         headers: {"Content-Type" => "application/json"},
                         body: '{"note":"Check the migration"}')
listed = client.get("/notes")

raise "expected to create the note" unless created.status == 201
raise "expected the note in the list" unless listed.body == '{"notes":["Check the migration"]}'.b
```

Pass an uppercase HTTP verb, a path with an optional query string, and String
header names and values. Supply a `Cookie` header explicitly when a request
needs one. The client returns redirects as responses.

Each result includes an integer `status` and a `body` with the raw bytes.
`header(name)` returns the first value or `nil`. `header_values(name)` returns
all values in wire order or an empty array. Both methods ignore header name case.
Repeated headers such as `Set-Cookie` stay separate. Results are independent
across requests. Streamed file responses and protocol upgrades raise
`Road::Testing::UnsupportedResponse`.

Run a probe under CRuby and compile the same file with Spinel's
`--strict-require` option. See [the client probe](../probes/api/test_client.rb) for
query decoding, explicit cookies, HEAD, and method errors.

## Inventory: Sinatra and Roda against Road

Classification: **must** is implemented now; **should** is next, in the planned order;
**later** waits for an app that needs it; **never** cannot be built the Sinatra/Roda way
on Spinel, and the table says what Road does instead.

### Routing

| Feature | Sinatra | Roda | Road | Notes |
| --- | --- | --- | --- | --- |
| Verb routes | `get "/x" do` | `r.get "x" do` | **must** (done) | All seven verbs |
| Named params | `:id` | `String` / `:id` matcher | **must** (done) | Captures are block args |
| Splat | `*` anywhere | `r.remaining_path` | **must** (done) | Trailing `*name` only |
| Nested / branch routing | — | `r.on`, `r.is` | **must** (`on`) | Resolved at boot into the segment tree, so it costs nothing per request. Code between branches (Roda's "load the post once for all sub-routes") is done with `before ":id"`-style filters or a helper |
| Mount sub-apps | `use`/`map` | `r.run App` | **must** (`mount`) | Routes and filters copied at boot; the mounted app's `not_found`/`error` handlers are not used |
| HEAD from GET | yes | `head` plugin | **must** (done) | |
| 404 / 405 + Allow | 404 only | `not_allowed` plugin | **must** (done) | |
| Typed constraints (`Integer`, regex) | regex, `mustermann` | `Integer` matcher | **should** (done) | `get "/items/:id(int)" do \|id\|` gets an Integer; a non-number tries the next route and ends in 404. Probe: `probes/api/typed.rb`. Arbitrary regexps per segment: later |
| Optional segments, `.format` | yes | yes | **should** (`road/optional_routes`, done) | `require "road/optional_routes"` expands optional `(...)` groups (`get "/posts(.:format)"`, `get "/posts/:id(int)(.:format)"`, nested optionals) into plain segment-tree routes at boot so runtime matching stays just as fast. Probe: `probes/api/optional_routes.rb` |
| Regexp routes | yes | yes | never | Patterns are segment literals so the router stays a precomputed tree; use `*rest` and parse |
| `pass` to the next route | yes | — | later | |
| Named routes / path helpers | — | `path` plugin | **should** (`road/paths`, done) | Add `as: :name` to routes; `road paths ENTRY.rb [OUT.rb]` (with `--check`) generates plain `def self.<name>_path(...)` methods (no runtime `define_method`), encoding segments and queries with `Road::PathHelpers` (`Road.query_component`). Plain `Paths.<name>_path` works directly inside `Road` subclasses. Probes: `probes/api/paths.rb`, `probes/tools/paths_command.rb` |

### Request and response

| Feature | Sinatra | Roda | Road | Notes |
| --- | --- | --- | --- | --- |
| `params` merged | yes | `r.params` | **must** | String values only. Nested `a[b]=` / arrays: later |
| Query, form, raw body | yes | yes | **must** (done) | |
| JSON body | `JSON.parse(request.body.read)` | `json_parser` plugin | **must** (`json_body`) | |
| JSON response | `json` (sinatra-contrib) | `json` plugin | **must** (done) | `json value`, or return a Hash/Array from the block; `halt 404, {error: ...}` |
| Headers in / out | `request.env`, `headers` | `r.env`, `response[]` | **must** | |
| Status, content type | `status`, `content_type` | `response.status=` | **must** | |
| Redirect | halts | halts | **must** | |
| `halt` | `throw :halt` | `r.halt` | **must** | Exception, not `throw` |
| Cookies | `request.cookies`, `response.set_cookie` | `cookies` plugin | **must** | |
| Multipart / file uploads | yes | yes | **must** (done) | `upload(name)`; raise `MAX_BODY` for photos. Nested `a[b]` keys: later |
| `send_file`, attachment | yes | `send_file` plugin | **must** (done) | `send_file(dir, name, cache_control)` streams a file under dir from disk (type from the extension); `res.send_path(type, path)` for an explicit type. Both advertise `Accept-Ranges: bytes` and honour single HTTP byte ranges (`bytes=a-b`, `bytes=a-`, `bytes=-n` -> `206` with `Content-Range`, out-of-range -> `416`, malformed/multi-range -> `200`), strong `If-Range` against `ETag`, and `HEAD` without a body, streaming only the requested slice from disk. Attachment disposition: `set_header "content-disposition", ...`. Probes: `probes/api/byte_ranges.rb`, `probes/rack/byte_ranges.rb` |
| Client IP, `X-Forwarded-For`, host | yes | `r.ip`, `r.host` | **must** (`ip`, `host`) | From proxy headers natively (the server does not see the peer); `ssl?`: later |
| Content negotiation (`provides`, `Accept`) | yes | `type_routing` | **should** (`road/formats`, done) | `require "road/formats"`: `accepts(:html, :json)` parses RFC 9110 `Accept` quality values and specificity, adds `Vary: Accept`, and halts with 406 when none matches. Probe: `probes/api/formats.rb` |
| ETag / Last-Modified / caching helpers | yes | `caching` | later | |

### Hooks and errors

| Feature | Sinatra | Roda | Road | Notes |
| --- | --- | --- | --- | --- |
| before / after filters | yes, with patterns | `hooks` plugin | **must** | Prefix-scoped; `:param` segments allowed (`before "/posts/:id"`) |
| around filters | Rack middleware | Rack middleware, `hooks` | **must** (`around`) | Wraps the request on both runtimes; what Rack middleware did for app behaviour |
| `not_found` handler | yes | `not_found` plugin | **must** | |
| `error` handler | per class or status | `error_handler` plugin | **must** | One handler; `case e` inside it for per-class handling. Per-class registration: later |
| Default response headers | `headers` in a filter | `default_headers` plugin | **must** (done) | `default_headers "x-frame-options" => "DENY"` |
| Request log | `Rack::CommonLogger` | `common_logger` plugin | **must** (`log_requests`) | Method, path, status and duration on stdout; no client IP or response size yet |
| CORS | `sinatra-cross_origin`, rack-cors | rack-cors | **must** (`cors`) | Built in, since Rack middleware doesn't run natively |

### Sessions, assets, views

| Feature | Sinatra | Roda | Road | Notes |
| --- | --- | --- | --- | --- |
| Signed cookie sessions | `enable :sessions` | `sessions` plugin | **should** (done) | `require_relative ".../lib/road/session"`, then `sessions secret: ENV.fetch("SESSION_SECRET")` (32 bytes or more; `cookie:`, `max_age:`, `secure:`, `renew:`, `legacy_cutoff:`). `session` is a Hash of String keys and values in one cookie, base64url(JSON) signed with HMAC-SHA256, written on change or when opted-in renewal is due. See [Sessions](sessions.md#signed-cookie-lifetime) for expiry and upgrades. Spinel master's own `openssl` and `securerandom` packages link the system libcrypto natively, with no threaded runtime. Apps that skip the file link no crypto. Probes: `probes/api/session.rb`, `probes/api/session_renewal.rb` |
| Server-side sessions | (Rack::Session::Pool) | (external) | **should** (done) | `require "road/server_sessions"` (and `"road/sqlite_sessions"` for SQLite), then `server_sessions backend`. The cookie holds an opaque identifier. Sessions expire on the server; `login_session(account)` rotates the identifier, and `logout_session`, `revoke_sessions(account)` and `expire(limit)` end sessions. A save never resurrects a revoked session, and a backend failure answers 500. See [sessions.md](sessions.md). Probes: `probes/api/server_sessions.rb`, and `probes/rack/server_sessions.rb` for overlapping Rack threads (CRuby only) |
| JSON Web Tokens | jwt gem | jwt gem | **must** (`road/jwt`) | HS256 only: `Road::JWT.encode(payload, secret)`, `decode(token, secret)` checks the algorithm, signature, `exp` and `nbf`. Probe: `probes/api/jwt.rb` |
| CSRF protection | rack-protection | `route_csrf` | **should** (done) | `csrf_protection` makes POST, PUT, PATCH and DELETE carry the session's token (`csrf_tag` in forms, or an `X-CSRF-Token` header), else 403. `same_origin_writes` refuses those from other sites by `Sec-Fetch-Site` and `Origin`, else 422; `subdomains: false` refuses your other subdomains too. [When to use both](sessions.md#forms-from-other-sites) |
| Flash messages | sinatra-flash | `flash` | **should** (`road/flash`, done) | `require "road/flash"`: `flash["notice"] = "Saved"` stored in the active session (cookie or server-side), shown once after the redirect and kept on a 5xx response (`flash.now`, `flash.keep`, `flash.discard`). Probe: `probes/api/flash.rb` |
| Form helpers | — | `forme` | **should** (`road/forms`, done) | `require "road/forms"`: `Road::Form` / `form_for` builds escaped labels, inputs, textareas, selects, checkboxes, inline/summary errors, includes `csrf_tag` on non-GET forms when sessions are active, keeps submitted values on 422, and never echoes passwords. Probe: `probes/api/forms.rb` |
| Translations / i18n | — | — | **should** (`road/i18n`, done) | `require "road/i18n"`: `road i18n [--check]` compiles `locales/*.json` into frozen Ruby hashes (`locales.rb`); `t("cart.items", count: 2)` supports CLDR plurals (`en`, `ja`, `uk`), single-pass `%{var}` interpolation, and `Accept-Language` selection. Probes: `probes/api/i18n.rb`, `probes/tools/i18n_command.rb` |
| Static files from `public/` | yes | `public` plugin | **should** (done) | `static "/assets", "public"` (`cache_control:` defaults to an hour) serves regular files with a Content-Type from the extension; `..`, `.`, empty segments and dotfiles are 404s. Files are streamed from disk per request; in production a proxy or CDN usually serves them. `cached_static` (`road/static_cache`) answers fingerprinted files from memory instead, gzipped when that is smaller. Probes: `probes/api/static.rb`, `probes/api/static_cache.rb` |
| Templates | ERB/Haml via Tilt | `render` via Tilt | **should** (done, precompiled) | Tilt evaluates templates at run time with `binding`, which Spinel refuses. `bin/road-views views` compiles `views/**/*.erb` into `views.rb`, one method of `Views` per template, keyword locals declared Rails-style (`<%# locals: (post:) %>`). `<%= %>` escapes, `<%== %>` is raw (partials), `<%= yield %>` takes the layout's block: `html Views.layout(title: t) { Views.show(post: post) }`. `bin/probe` fails when a generated file is stale. Probe: `probes/views`; the board uses it |
| Layouts | yes | yes | should | With precompiled templates |
| Escaping | `Rack::Utils.escape_html` | `h` plugin | **must** (done) | `Road.h` for HTML. `Road.query_component(value)` percent-encodes one query key or value (`a+b &雪` → `a%2Bb%20%26%E9%9B%AA`, space as `%20`, `+` as `%2B`), so the route's `params` read `value.to_s` back. Encode each key and value on its own, then `Road.h` the whole URL in an attribute: `href = "/workshops?q=#{Road.query_component(q)}&page=#{page + 1}"`, `%(<a href="#{Road.h(href)}">Next</a>)` |

### Streaming, app structure, configuration

| Feature | Sinatra | Roda | Road | Notes |
| --- | --- | --- | --- | --- |
| Streaming / SSE | `stream` | `streaming` | **should** (done) | `stream(type) { \|out\| ... }` (chunked HTTP/1.1, raw HTTP/1.0, Rack `StreamBody`) and `events { \|socket\| ... }` (non-blocking SSE on the event loop, `Road.broadcast`, `every` ticks, keep-alive comments, `Last-Event-ID`) |
| Background jobs | gems | gems | **must** (`Road::Server#every`) | `server.every(300) { Payments.refresh }` before `server.run`: one forked process beside the workers, so a job may block. Probe: `probes/server` |
| WebSockets | extensions | `websockets` | **should** (done) | `websocket(handler, protocols:)` with `Road.broadcast` and `every`, plus `require "road/cable"` (`cable(handler, origin:)`, `Road::Cable::Connection`) for Action Cable's JSON protocol. Probes: `probes/websocket.rb`, `probes/broadcast.rb`, `probes/cable.rb` |
| Rack middleware (`use`) | yes | yes | never natively | The native server has no Rack env. Filters cover what middleware does in small apps. On CRuby a `config.ru` may still wrap `Road.call` for development tools |
| Settings (`set :x, 1`, `settings.x`) | yes | `opts` | never | Accessors would be defined at runtime. Use constants and `ENV` |
| `helpers do ... end` | yes | `class_eval` blocks | never | Write plain `def`s in a module, and `extend Helpers` in the class body |
| Plugin system | extensions | `plugin :x` (runtime `extend`) | never | Features are files you `require` and modules you include by name |
| Configure blocks per environment | `configure :production` | — | never | `ENV` checks in plain Ruby |
| Code reload in development | sinatra-reloader | `rerun` | **should** (`road server`, done) | `road server` runs the app in the foreground on CRuby, reports the listening URL only after readiness, restarts on `.rb`/`.erb`/`.json` changes, keeps the previous working server running on a syntax error, and exposes `Road::DevServer` for `road spin-up`. Probe: `probes/tools/dev_server.rb` |
| Logging | `logger` | `common_logger` | should | A structured line per request with a request id, outside the hot path when off |

## Refusals that shaped the API

Spinel `b0c011c47` (and `300660eb1` before it) refuses each of these; reproducers live in the local research notes
(`probes/frameworks/repro`), run with `SPINEL_ROOT=... ./run`:

| Shape | Who uses it | Spinel says |
| --- | --- | --- |
| `instance_eval(&stored_block)` | Sinatra routes, Cuba, Syro | `unsupported call: ... CallNode` for the helper called inside the block |
| `define_method(name, &block)` with a non-literal block | Sinatra route compilation, Roda plugins | `Module#define_method with & of a block or Proc that is not a literal` |
| `Class.new(parent)` + `const_set` | Roda's per-app request/response classes | `const_set can only re-assign a constant the program already defines` |
| `DelegateClass(...)` superclass | Rack, Sinatra | `unsupported superclass expression` |
| `binding` | Tilt, ERB#result, Rack::Builder | `undefined local variable or method 'binding'` |

The shapes Road uses instead, each checked on the same revision:

- class-body blocks that call inherited class methods (the Sinatra look above);
- a block-yielding class method run at boot (`on`, nested `on`);
- stored blocks called with `call(*captures)`;
- keyword arguments with defaults (`set_cookie`);
- a custom exception class carrying state (`halt`);
- `JSON.parse` / `JSON.generate` of Hashes and Arrays.

## Performance

The segment tree does all matching; nesting and mounting only change which patterns
are added at boot. Per request, the new API adds two writes (the context), and one
empty-array check each for before and after filters. [benchmarks.md](benchmarks.md)
measures it against `main` (no measurable change) and against Rails, Sinatra, Hanami
and Roda.

## Rack middleware

`config.ru` can wrap a Road app in Rack middleware (`use Rack::Attack`), and on CRuby
that works. The native binary serves the Road app without `config.ru`, so that
middleware does not run there. Behaviour that must hold on both runtimes belongs
inside Road.

`road build` and `road-build` therefore refuse to build when `config.ru` adds Rack
middleware, before anything is compiled:

```
road-build: config.ru:3: adds Rack middleware Rack::Attack
road-build: The native binary serves the Road app without config.ru, so Rack middleware does not run there: ...
road-build: Move what both runtimes need into Road (around, before and after filters, csrf_protection, cors) ...
```

They read the `config.ru` beside the entry file and the one at the project root (the
nearest directory with a Gemfile), and never run it. They detect direct `use` calls
(parentheses, several lines, inside `if`, computed arguments) including explicit builders, plus `send(:use, ...)` and `send("use", ...)`.
They also refuse what they cannot check: a `config.ru` that does not parse, a `use` whose
class is computed, `eval`. Arguments are never printed. They cannot see middleware added
by another file that `config.ru` loads. `--allow-rack-middleware` builds anyway, for that
build only, and still prints what was found. `road doctor` warns without failing.

**Existing apps whose native build now fails:** move each middleware as below, or keep it
for CRuby only and add `--allow-rack-middleware` to the native build command.

Where each kind belongs:

| What the middleware does | Where it goes |
| --- | --- |
| Checks or changes something before the route (auth, a header check, a redirect) | `before` |
| Adds to every response (headers) | `after`, or `default_headers` |
| Needs both sides: runs code around the route, decides whether the route runs at all, times it, or changes the response the route made | `around` |
| CORS, CSRF, sessions | Road's own `cors`, `csrf_protection`, `sessions`/`server_sessions` |
| Development tools (`Rack::Lint`, a profiler, `better_errors`) | Keep them in a CRuby-only `config.ru`, and build natively with `--allow-rack-middleware` |
| TLS, compression, request rate limits across processes, IP allow lists | The proxy in front (nginx, Caddy, a load balancer): they hold for every process and runtime |

A shared request policy, before and after:

```ruby
# config.ru, CRuby only
use ApiKeyCheck      # 401 unless X-Api-Key matches
use RequestSource    # adds x-request-source to every response
run App

# app.rb, both runtimes
class App < Road
  around "/api" do |req, rest|
    halt 401, {error: "unauthorized"} unless req.header("x-api-key") == ENV.fetch("API_KEY")
    res = rest.call
    res["x-request-source"] = "road"
    res
  end
end
```

## Background workers

`Server#every(seconds) { … }` runs a job in a process forked beside the workers. For a
process of the app's own, under a process manager or in its own container, use
`Road::Worker` (`require "road/worker"`):

```ruby
exit Road::Worker.new("mail", interval: 0.5).run { Confirmations.deliver_pending > 0 }
```

The block runs again at once while it returns `true`, and otherwise after `interval`
seconds. An error is printed to stderr and the loop goes on. SIGTERM and SIGINT let the
pass in progress finish, and `run` returns 0. Probe: `probes/worker.rb`.

## WebSockets and nested form fields

A Road native server can upgrade a GET route by calling `websocket(handler)` after
authorization. A handler receives `opened(socket)`, `received(socket, data)`, and
`closed(socket)`. Send text with `socket.send_text(string)` or bytes with
`socket.send_binary(string)`. Upgraded connections are owned by the server loop,
which handles masking, fragmentation and ping/pong.

`websocket(handler, protocols: ["v2", "v1"])` agrees on a subprotocol: the first name in
the list that the client also offers goes into the answer and `socket.protocol`. With no
match the socket still opens, without a protocol. Names must be HTTP tokens.

To push without a request, use one of these:

- `socket.subscribe(channel)` and `Road.broadcast(channel, message)`. A broadcast from
  any route, any worker process or the jobs process (`every`) reaches every subscribed
  socket in every worker as a text frame. Between processes it travels as one AF_UNIX
  datagram per worker, or several when it is over 2000 bytes. The channel and message
  together take at most `Road::Broadcast::MAX` (64 KiB), and anything larger raises
  `ArgumentError`. When the payload is bigger, send an id and let each socket read the rest. A worker whose inbox
  is full (256 KiB of unread messages) misses that message, and the sender is not
  blocked. Unsubscribing happens when the socket closes.
- `socket.subscribe(channel) { |message| ... }` runs the block for each broadcast instead of
  forwarding it, so a socket can skip a message or send its own, larger text. It returns a
  handle: `socket.unsubscribe(handle)` drops that block, `socket.unsubscribe(channel)`
  everything on the channel. An error in a block is logged and the others still run. The
  block runs outside the socket's own request, so read session values before subscribing.
- `socket.every(seconds)` calls the handler's `tick(socket)` every `seconds` (0.05 at
  least) from the worker's event loop, until `socket.every(0)` or the socket closes.
  Use it to poll shared state.

Under Rack, Road takes the socket through `rack.hijack` (Puma has it) and runs the
connection on a thread of its own. Frames, ping, `every` and `Road.broadcast` all behave
as on the native server, but only within that process. Puma's workers are separate
processes, so state they share needs `every(seconds)` polling. A Rack server without
`rack.hijack` makes the route answer 501 and log why, never a 101 with nothing behind it.
Probe: `probes/rack/websocket.rb`.

Without a `Road::Server` (tests), a broadcast reaches only the current process.
State kept in memory, such as a room's member list, still belongs to one worker.
Probe: `probes/broadcast.rb`.

Require `road/cable` for Action Cable's JSON protocol (`actioncable-v1-json`) over
`Road::WebSocket`. Mount it with `cable(handler, origin: base_url)` (negotiates
`actioncable-v1-json` and halts with `403` when a request carries a non-matching
`Origin` header; `origin:` accepts a String or an Array of Strings). Subclass
`Road::Cable::Connection` and override only the app-specific hooks:

- `connected`: runs after `welcome` and the 3-second ping timer (`ping_seconds:`
  overrides the interval) are set up.
- `alive?`: checked on each ping tick; returning `false` sends
  `disconnect` (`reason: "unauthorized"`, `reconnect: false`) and closes with `1000`.
- `subscribed(identifier, params)`: called for a new `subscribe` command (up to
  `max_subscriptions`, default 32); return a `Road::Cable::Subscription` (or subclass)
  already listening on its stream to confirm, or `nil` to reject. Repeated subscribes
  for the same identifier confirm again.
- `perform(subscription, action, data)`: called for a `message` command on an active
  subscription.
- `unsubscribed(subscription)`: called when a subscription is unsubscribed, rejected
  or the socket closes.

Commands larger than `max_command` (default 16 KB) close with `1009`; malformed or
non-Hash JSON closes with `1003`. Subclasses use `socket`, `subscriptions`,
`deliver(identifier, message)`, `deliver_json(identifier, json)`, `reject(identifier)`,
`unsubscribe(identifier)` and `disconnect(reason: "remote", reconnect: true)`.
Probes: `probes/cable.rb`, `probes/rack/cable.rb`.

Require `road/nested_params` and call `Road::NestedParams.parse(encoded)` for
URL-encoded bracket fields such as `answer[name]=A&choices[]=red&choices[]=blue`.
Malformed keys, conflicting shapes and oversized field counts raise
`Road::NestedParams::Invalid`. The regular request helpers provide flat form fields.

## Typed query and form parameters

Require `road/typed_params` to read integers or booleans from an explicit
parameter hash. Use `req.query` for query fields, `req.form` for URL-encoded form
fields, or `params` for Road's usual merge. In the merged hash path captures win
over form fields, which win over query fields. Within each source the last
duplicate wins. The reader leaves the hash and its values unchanged.

```ruby
require "road/typed_params"

class Matches < Road
  post "/matches" do
    save_match
  end

  def self.save_match
    input = Road::TypedParams.new(req.form)
    duration = input.integer("duration", default: 30, min: 0, max: 120)
    ranked = input.boolean("ranked", default: false)
    json({"duration" => duration, "ranked" => ranked})
  rescue Road::TypedParams::Invalid => error
    status 422
    json({"invalid_field" => error.field})
  end
end
```

A missing key returns its `default:` (nil by default). A present value must be
a string. Integers accept only ASCII decimal digits with an optional leading
sign, in the inclusive range −999999999999999999 to 999999999999999999. Leading
zeroes are allowed. `min:` and `max:` optionally narrow the range and include
their endpoints. Booleans accept exactly `"true"`, `"false"`, `"1"`, and `"0"`.
An invalid value raises `Road::TypedParams::Invalid`. The exception exposes the
field name through `field` and omits the raw value from its message.

## Page cache, static cache and gzip

Use `static "/", "public"` to serve files directly at the root URL. The empty
prefix works the same way. Explicit app routes take precedence over the file
route. Both prefixes also work with `cached_static`.

Require `road/page_cache` to keep rendered HTML pages in each worker's memory.
Give `page_cache` a block that returns an Integer that changes whenever any cached
page may change; for SQLite, `Road::SQLiteVersion` reads `PRAGMA data_version` on a
read-only connection of its own, which changes after any other connection commits.
Wrap a page's queries and rendering in `cached_page`, after its access checks.

```ruby
require "road/page_cache"
require "road/sqlite"

class App < Road
  DATA = Road::SQLiteVersion.new("app.sqlite3")
  page_cache(megabytes: 64) { DATA.version }

  get "/rooms/:id(int)" do |id|
    halt 404 unless member?(id)
    cached_page(etag: true, vary: ["turbo-frame"]) { html render_room(id) }
  end
end
```

- A page is kept per GET or HEAD request: path and query, `Cookie`, `Accept`, `Host`,
  `X-Forwarded-Proto`, whether the client takes gzip, and the headers named in `vary:`,
  which are also added to the response's `Vary` with `Accept-Encoding`.
- A hit skips the block and replays the body with its `content-type`, `cache-control`,
  `vary` and `content-language`. Clients that take gzip get it compressed once, when the
  page was kept.
- Only 200 `text/html` answers that set no cookie and leave the session as it was are
  kept. Files, streams and halts are never kept.
- The version is read before the lookup and again before a page is kept, so a change
  committed while it rendered is not kept. A new version empties the worker's cache. When
  the route's access check has read the version already, pass it on with `version:` and a
  kept page asks the database once.
- `etag: true` adds a weak ETag of the HTML and answers a matching `If-None-Match` with
  304, from the cache or not.
- Each worker keeps at most `megabytes` of pages and `entries:` entries (default `4096`),
  oldest dropped first, and none over 1 MB. `megabytes: 0` renders every time. Forked
  workers start empty.
- For pages built from reusable fragments (such as messages in a chat room), emit each
  cached fragment with `Road.page_part(key, html)` inside `cached_page`. On a page-cache
  miss, Road splices cached raw-deflate blocks for consecutive fragment runs (using a
  32 KiB preset dictionary per piece when a run shifts) and for the surrounding layout
  segments, and computes the weak ETag from the parts' digests instead of recompressing
  or rehashing the whole page. Outside `cached_page`, or with `megabytes: 0`,
  `Road.page_part` returns `html` as is. Unfragmented pages up to 128 KiB also reuse
  their whole-page gzip and ETag by body.

Fingerprinted files can come from memory the same way. `cached_static` takes the
paths `static` takes and keeps each file it serves in the worker, read once and gzipped
once:

```ruby
require "road/static_cache"

class App < Road
  cached_static "/assets", "public/assets"   # megabytes: 32, entries: 1024
end
```

- Answers carry `cache_control:`, a year and immutable by default. A file is never read
  again, so give each one a content hash in its name.
- A file that gzip makes smaller is answered with `vary: accept-encoding`, and gzipped
  for clients that take gzip; others, like images, are kept once.
- Range requests, files over 1 MB and `megabytes: 0` are sent from disk as `static`
  does. Past `megabytes` or `entries`, the oldest file is dropped.

`road/gzip` is usable on its own: `Road::Gzip.compress(bytes)` returns gzip bytes,
the same on both runtimes (zlib natively, `Zlib` on CRuby),
`Road::Gzip.deflate_block(bytes, dict = nil)`, `Road::Gzip.crc32(bytes)`,
`Road::Gzip.crc32_combine(crc1, crc2, len2)` and `Road::Gzip.trailer(crc, size)` build
spliced gzip streams, and `Road::Gzip.accepted?(header("accept-encoding"))` says whether
the client takes gzip.

## Running a route on the event loop

With `THREADS` above zero, every route runs on a pool thread: the loop parses the
request, hands it over and waits for the answer over a wake-up pipe. For a route that
finishes in microseconds that trip costs more than the route. `on: :loop` runs it on
the loop instead.

```ruby
get "/up", on: :loop do                 # answered right here
  text "ok"
end

post "/photos", on: :pool do            # a worker thread, which is also the default
  save(upload("file"))
end
```

Everything else is the same: filters, sessions, params, `halt`, errors and 404s behave
as they do in the pool, because it is the same dispatch. Only the hand-off is gone. A
route that streams, sends a file, opens events or upgrades still runs once, on the loop;
the pool then finishes its reply.

**While an `on: :loop` route runs, that process serves nothing else.** Mark only a route
that always finishes in microseconds. A database query, a password hash, an upload or an
HTTP call belongs in the pool: put it there, and a slow route then delays nothing but
itself.

`on:` sits beside `max_body:` and `as:` on `get`, `post`, `put`, `patch`, `update`,
`delete`, `head` and `options`. `update` applies it to both the PATCH and the PUT. Any
value but `:loop` or `:pool` raises when the route is defined. Without `THREADS` every
route already runs on the loop, so the option changes nothing; under Rack the server
schedules requests itself and the option is ignored.

A slow one holds up only its own worker: `WORKERS=3` runs three processes, and the other
two keep accepting and answering. Requests on the stalled worker's open connections still
wait, so workers limit the damage and do not make a slow loop route safe.

The gain is largest on CRuby, where the global lock makes a hand-off expensive. Measure
your own route before marking it: when the work is the cost, there is nothing to save.

## Cached GETs on the event loop

The server can answer a cache hit without routing it, with or without a thread pool.
**Hits skip routing, filters and session loading.** Only register a public path or
verify authorization inside the lookup. Keep lookups short. Leave file reads, rendering
and other blocking work to the route.

```ruby
require "road/static_cache"

class App < Road
  ASSETS = cached_static "/assets", "public/assets"
end

server = Road::Server.from_env(App.handler)
server.cached_get("/assets/") do |req, res|
  App::ASSETS.serve_cached(req.path.delete_prefix("/assets/"), req, res)
end
server.run
```

The first matching prefix gets a fresh request and response with default headers.
Return `true` for a complete in-memory 200 without cookies. Road adds the request ID
and uses the normal socket writer. A miss or exception takes the normal path.
GET and HEAD are tried; requests with bodies, Range, logging, observers and custom
request ID generators are not. A lookup that sets an `etag` also answers
`If-None-Match` from the loop; without one, a conditional request takes the normal
path, so the route decides. The regular route must work on its own.

With `THREADS` above zero a hit is answered inline only when it arrived on its own:
a pipelined request is dispatched normally so the pipeline's tail is not served out of
order. Without a pool every hit is answered inline.

### Kept pages on the loop

`Road::PageCache#serve_cached` answers a page `cached_page` kept, so a page hit costs
no more than an asset hit. The lookup must do the route's access check itself and pass
the same `vary:` names, or the key will not match and every request will be a miss.

```ruby
server.cached_get("/rooms/") do |req, res|
  id = req.path.delete_prefix("/rooms/")
  next false unless id.match?(/\A[0-9]+\z/)

  version = App::DATA.version                      # read it once
  next false unless App.member?(req.cookie("session"), id.to_i, version)

  App.router.page_cache.serve_cached(req, res, vary: App::PAGE_VARY, version: version)
end
```

Pass `version:` when the lookup has already read the data version: reading it again
means a second `PRAGMA data_version` under a lock, which with a thread pool contends
with every worker doing the same.

Use it only where access depends on nothing but the cookie and the data the version
covers, because the lookup is all that stands between a client and a kept page. Any
committed change empties the cache, so a revoked membership or a signed-out session
takes effect on the very next request. A page that sets a cookie or changes the
session (a flash) is never kept, so it is never served this way.

## Conditional GET and HEAD

Require `road/conditional_get` to enable `etag(tag, weak: false)`. Call it in a
GET or HEAD route after checking authorization and confirming the selected
representation exists. Set cache metadata before the call and render after it.

```ruby
require "road/conditional_get"

class Items < Road
  get "/items/:id(int)" do |id|
    show_item(id)
  end

  def self.show_item(id)
    item = find_item(id)
    not_found! unless item
    halt 403 unless allowed_to_read?(item)

    variant = header("accept") == "text/plain" ? "text" : "json"
    set_header "cache-control", "private, max-age=0"
    set_header "vary", "accept"
    etag "item-#{id}-#{item.revision}-#{variant}-render1"

    if variant == "text"
      text item.title
    else
      json({"id" => id, "title" => item.title})
    end
  end
end
```

Supply an unquoted string. Road quotes it and adds the `W/` prefix when
`weak: true`. Invalid tag bytes such as whitespace, control characters and
double quotes raise `ArgumentError`, as does calling the helper for methods
other than GET or HEAD. For a strong tag, choose a key that changes when the
response bytes change. Include any relevant representation variant, such as
format or language, and change the render version when serialization changes.

On a 200 response, a matching `If-None-Match` halts the route with 304. Road
uses weak comparison, accepts tag lists and the `*` wildcard, and ignores
malformed values. A 304 keeps the ETag and cache metadata, with an empty body
and no Content-Length. This helper handles application-provided validators
and `If-None-Match` only. See [RFC 9110 §13.1.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.2).

## A command line for the binary

Require `road/cli` in the entry file to give a compiled service a small command line.
A server that does not require it loads none of this. Commands and tasks are
registered by name and dispatched by name: Road never scans files or calls a method
named by user input.

```ruby
require_relative "../app"
require_relative "../../../lib/road/server"
require_relative "../../../lib/road/cli"
require_relative "../../../lib/road/schema_status" # optional; needs road/sqlite

cli = Road::CLI.new("board", revision: ENV.fetch("BOARD_REVISION", "dev"))
cli.command("serve", "Serve HTTP until SIGTERM") { |args| Road::Server.from_env(Board.handler).run; 0 }
cli.default("serve")                    # what runs with no arguments
cli.command("db status", "Compare the schema with this build") do |args|
  Road::SchemaStatus.report(ENV.fetch("BOARD_DB"), Posts::SCHEMA_VERSION)
end
cli.task("count", "Print the number of posts") { |args| puts Board::POSTS.count; 0 }
cli.require_env("BOARD_DB")             # a doctor check
cli.check("database") { File.exist?(ENV.fetch("BOARD_DB", "")) ? "" : "database file does not exist" }
exit cli.run(ARGV)
```

| Command | What it does |
| --- | --- |
| no arguments | The `default` command, or a usage error when there is none |
| `help` | Every command, sorted, with its summary |
| `version` | `NAME REVISION`, `road VERSION`, `runtime spinel` (or `ruby X.Y.Z` on CRuby) and `spinel-pin`, the compiler revision this Road is verified on. Only the runtime line differs between CRuby and the binary |
| `doctor` | Runs each check: `ok NAME` or `fail NAME: problem`, then a summary |
| `task list`, `task NAME [ARGS]` | The application tasks |
| `routes` | Registered with `cli.routes(App.router)`: every route from the routing table, sorted, with mounted prefixes and typed segments as declared. `HEAD /x (via GET)` marks the HEAD a GET route answers; an explicit `head` route has no mark |
| a registered command | Its block, with the remaining arguments. A name may have several words (`db status`) |

Exit statuses: 0 success, 1 a failed check or task, 2 a usage error (unknown command
or task, wrong arguments). A command or task block gets the remaining arguments as an
Array of Strings and returns its exit status. A check block returns `""` when the
prerequisite holds, or a problem that names what is missing. Doctor prints the
check's name and that problem, never an environment value, secret or database URL.
`help`, `version` and `doctor` start no workers and run no migrations. An unknown
command fails before any app command runs. Registering a command, task or check
twice, or a command that would shadow `help`, `version`, `doctor` or `task`, raises
`ArgumentError` at boot.

`Road::SchemaStatus.read(path)` returns the database's `schema_info.version` (where
Sequel and `Spinoff::Migration` keep it), 0 without that table, or -1 when the file is
missing. `report(path, expected)` prints one line and returns 0 when the versions
match, otherwise 1. It never creates the file and sets `PRAGMA query_only` before
reading. Spinoff still opens the connection read-write, so SQLite may touch a WAL
database's `-shm` file. Register `db migrate` only in apps whose binary owns its
migrations.

Probe: `probes/cli/app.rb`, driven by `probes/cli/check.rb` on both runtimes.

## Type signatures

Editors and type checkers that read RBS know Road's core out of the box, because the gem ships
`sig/road.rbs`. It covers the routing DSL and the request and response helpers an app class calls
(`get`, `post`, `on`, `mount`, `before`, `params`, `json`, `halt`, `redirect` ...), and
`Road::Request`, `Road::Response`, `Road::Upload` and `Road::Halt`. The server, views, forms,
sessions, assets, i18n, WebSockets, events and the generators have none yet.

Spinel can take them too. It trusts a signature and emits native code from it, so a wrong
signature is a wrong native program; pass `--strict-rbs`, which refuses a build where the
code contradicts or silently drops one, and `--no-inline-rbs`:

```sh
spinel --strict-require --no-inline-rbs --rbs "$(dirname "$(gem which road)")/../sig" --strict-rbs app.rb -o app
```

Parameters, headers, cookies and uploads are declared `Hash[untyped, untyped]`, the form
Road builds them in natively, though their keys are Strings.

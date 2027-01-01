# The 1.x contract (proposed)

This is what Road promises from 1.0 on, and how each promise is checked. Until 1.0 ships,
this page is a proposal. 0.x minor releases may still break the API. The CHANGELOG names
every break.

## Stability levels

- **Stable.** The API is frozen for every 1.x release. A break needs 2.0. Before an API
  is removed, it is deprecated for at least one minor release, with a CHANGELOG
  Deprecated entry and a one-time warning on CRuby. Every stable API has a probe in the
  parity gate.
- **Experimental.** The API works and is probed, but a 1.x minor release may change it.
  The CHANGELOG says how to move. Use it if you will follow the CHANGELOG.
- **Private.** Not part of the API, even when it is reachable from app code: constants
  and methods not listed here or in [road-api.md](road-api.md), and everything under
  `Road::Server` other than the methods listed below. These can change in any release.

**Runtime columns.** *Rack* means CRuby 3.4 or later behind any Rack 3 server, one thread
per process (see "Rack threads" below). *Native* means a binary built by `road-build`
with the Spinel revision in `Road::SPINEL`. *Both* means the same bytes on both
runtimes, checked by the probe.

## Supported versions

| Dependency | Supported | Checked by |
|---|---|---|
| CRuby | 3.4, 4.0, 4.1 (`required_ruby_version >= 3.4`) | `bin/probe --ruby-only` per version (workflow `ruby`) |
| Spinel | exactly `Road::SPINEL` (one revision per Road release) | `bin/probe` refuses any other; `road doctor` |
| spin-off (optional) | `~> 0.17.0`, needed only for `road/sqlite`, `road/sqlite_sessions`, `road/schema_status` | `bin/probe` (bundle at v0.17.0); `bin/installed-pair` |
| rack | 3.x on CRuby | the Gemfile pins 3.2.9 for the probes |
| sqlite3 gem | 2.x, CRuby side of spin-off | the Gemfile pins 2.10.2 |
| libsqlite3 | 3.37 or later, native | macOS system 3.43.2; Debian 12/13 |
| libcrypto | OpenSSL 3, native, only for sessions and JWT | Homebrew openssl@3; Debian libssl3 |
| Platforms (native) | macOS arm64, Linux amd64 | `bin/probe` on each before a tag |

Linux arm64 and macOS x86_64 build, but no release is checked on them. They are not
supported.

## App API

### Routing and dispatch: stable, both runtimes

| API | Probe |
|---|---|
| `get/post/put/patch/delete/options/head`, `:name`, `:name(int)`, `*rest` | [api/routing](../probes/api/routing.rb), [api/typed](../probes/api/typed.rb) |
| Route precedence: static beats `:name(int)` beats `:name` beats `*splat`, with backtracking | [api/routing](../probes/api/routing.rb) |
| `on "/prefix"` nesting, `mount "/prefix", App` | [api/routing](../probes/api/routing.rb) |
| 404 for unknown paths; 405 with `Allow`; HEAD answered by GET without a body | [api/routing](../probes/api/routing.rb), [api/conditional_get](../probes/api/conditional_get.rb) |
| `before`/`after` with an optional prefix; `not_found`; `error { \|e\| }`; `halt`; `redirect`; `not_found!` | [api/hooks](../probes/api/hooks.rb) |
| `Road::Halt < Exception` (`rescue => e` does not catch it) | [api/hooks](../probes/api/hooks.rb) |
| A route that returns a Hash or Array is sent as JSON | [api/returns](../probes/api/returns.rb) |
| `default_headers`, with `x-frame-options: SAMEORIGIN` and `x-content-type-options: nosniff` unless changed or removed with `nil` | [api/default_headers](../probes/api/default_headers.rb) |
| `content_security_policy` | [api/content_security_policy](../probes/api/content_security_policy.rb) |
| `method_override`: opt-in `POST` form (`application/x-www-form-urlencoded` or `multipart/form-data`) `_method` rewrite to `PUT`, `PATCH` or `DELETE` before filters, logs and `request_method`; widens pre-read `body_limit` across candidate methods and enforces the final route's limit (413) | [api/method_override](../probes/api/method_override.rb), [rack/method_override](../probes/rack/method_override.rb) |
| `log_requests` line format | [api/request_log](../probes/api/request_log.rb) |

### Request and response: stable, both runtimes

| API | Probe |
|---|---|
| `params` (path wins, then form, then query), `query`, `form`, `body`, `json_body` (400 on bad JSON, or its block), `header`, `path`, `request_method`, `host` | [api/request](../probes/api/request.rb), [api/json_body](../probes/api/json_body.rb) |
| `ip`: rightmost public `X-Forwarded-For`, then `X-Real-IP`, then `REMOTE_ADDR`. Natively it needs a proxy | [api/client](../probes/api/client.rb) |
| `text`, `html`, `json`, `status`, `content_type`, `set_header` | [api/request](../probes/api/request.rb), [road](../probes/road/probe.rb) |
| `upload`, `uploads`, `Road::Upload`, spooling above 1 MiB, `MAX_BODY` natively, a route's `max_body:` (413 on both runtimes, before the route; the route's limit replaces MAX_BODY for it) | [api/multipart](../probes/api/multipart.rb), [server](../probes/server/check.rb) |
| `memo(key) { }`: once per request, nil and false kept, empty for each request and nested call, per worker thread | [api/memo](../probes/api/memo.rb), [isolation](../probes/isolation.rb) |
| `Road.h(text)` (HTML), `Road.query_component(value)` (one query key or value: every byte but `A-Z a-z 0-9 - . _ ~` as `%XX`, so `params` give `value.to_s` back) | [api/request](../probes/api/request.rb) |
| `static "/assets", "public"`, `send_file`, `res.send_path` | [api/static](../probes/api/static.rb) |
| HTTP byte ranges on files (`Range`, `Accept-Ranges: bytes`, `Content-Range`, `If-Range` with strong `ETag`, `206`, `416`, `HEAD`; malformed or multi-range falls back to `200`; streamed without buffering) | [api/byte_ranges](../probes/api/byte_ranges.rb), [rack/byte_ranges](../probes/rack/byte_ranges.rb), [server](../probes/server/check.rb) |
| Conditional GET (`road/conditional_get`): `etag(tag, weak:)`, `if_none_match`, 304 | [api/conditional_get](../probes/api/conditional_get.rb) |
| Static cache (`road/static_cache`): `cached_static` from memory, gzip when smaller with `vary`, Range, big files and `megabytes: 0` from disk, the entry limit, the same 404s as `static` | [api/static_cache](../probes/api/static_cache.rb) |
| Page cache (`road/page_cache`): `page_cache`, `cached_page(etag:, vary:, version:)`, `Road.page_part(key, html)` spliced gzip and part-based ETag, version changes, what is never kept, the byte budget; `Road::Gzip` bytes and deflate blocks; `Road::SQLiteVersion`; `serve_cached` on the event loop | [api/page_cache](../probes/api/page_cache.rb), [api/page_parts](../probes/api/page_parts.rb), [road_sqlite](../probes/road_sqlite.rb), [loop_cache](../probes/loop_cache.rb) |
| `Road::Testing` client (`App.serve` and its test client) | [api/test_client](../probes/api/test_client.rb) |

### Cookies and sessions: stable, both runtimes

| API | Semantics | Probe |
|---|---|---|
| `set_cookie`, `delete_cookie` | The value is percent-encoded. Defaults: `path: "/"`, `HttpOnly`, `SameSite=Lax`. Deletion is `Max-Age=0`. A nil `domain` keeps the cookie host-only, and the domain syntax is checked before writing. | [api/cookie_domain](../probes/api/cookie_domain.rb) |
| `cookie`, `cookies` | Parsed on first use | [api/request](../probes/api/request.rb) |
| `sessions secret:` (`road/session`) | Signed cookie holding base64url(JSON) of a `Hash[String, String]` (HMAC-SHA256); details below | [api/session](../probes/api/session.rb), [api/session_renewal](../probes/api/session_renewal.rb), [rack/session_renewal](../probes/rack/session_renewal.rb) |
| `csrf_protection`, `csrf_token` | A per-session token, checked on unsafe methods: 403 without it | [api/session](../probes/api/session.rb) |
| `same_origin_writes` | Refuses unsafe methods from other sites with 422, by `Sec-Fetch-Site`, else `Origin`. Needs no session. Requests with neither header pass, and so does `same-site` unless `subdomains: false`. | [api/web_helpers](../probes/api/web_helpers.rb) |
| `server_sessions` and its helpers (`road/server_sessions`, `road/sqlite_sessions`) | Opaque cookie identifier backed by a store; details below and in [sessions.md](sessions.md) | [api/server_sessions](../probes/api/server_sessions.rb), [rack/server_sessions](../probes/rack/server_sessions.rb) |
| The `SessionStore` hooks `load_session(ctx)`, `save_session(ctx)` | **Experimental.** The names changed after 0.5.2. | [api/session](../probes/api/session.rb) |
| OpenSSL without `road/session` | HMAC works independently. Accessing a disabled session raises. | [api/openssl_no_sessions](../probes/api/openssl_no_sessions.rb) |

**Cookie sessions (`road/session`).** The secret must be 32 bytes or more. The cookie is
written on change, or when opted-in `renew:` is due. Renewal requires `0 < renew < max_age`
in seconds and signs a server-enforced expiry; with renewal on, `legacy_cutoff:` rejects
untimed cookies starting at the supplied Unix timestamp. Setting `nil` removes a value, and
saving any other non-String key or value raises.

**Server sessions (`road/server_sessions`, `road/sqlite_sessions`).** Login rotates the
opaque identifier, a save never brings back a revoked session, and a backend failure answers
500. A signed-out session that holds only its CSRF token is not stored: the token is kept in
a `<cookie>.csrf` cookie, which login and logout delete. Every `sweep_every`-th new session
(default 100) deletes up to that many expired sessions. `Road::SQLiteSessions.new(path)` or
`.new { path }` resolves the path when each process first opens its connection (`install`
included) and keeps it until `close`.

### Request order: stable, both runtimes

One request runs these steps in this order. [api/request_order](../probes/api/request_order.rb)
traces them through the app on both runtimes, and the native trace must equal the CRuby
one; [rack/request_order](../probes/rack/request_order.rb) adds the Rack layer on CRuby.

| # | Step | Runs | When it stops the request |
|---|---|---|---|
| 1 | Rack middleware (`config.ru`, CRuby only) | outermost: before Road reads anything, and after the session is saved | its own answer; Road never runs |
| 2 | Body limit (`max_body:` or `MAX_BODY` natively) | before Road's dispatch, from the request head (and as decoded bytes arrive for chunked bodies) | 413 (400 on malformed framing, 417 on unsupported `Expect`); nothing below runs, no session loads |
| 3 | `default_headers` | written first, so later steps may change them | — |
| 4 | `around` blocks covering the path, first declared outermost | around 5–8 | an answer without `rest.call` skips 5–8, and its after filters with them; a second `rest.call` does not run 5–8 again |
| 5 | `before` filters covering the path, in declaration order (`csrf_protection` and `same_origin_writes` are two) | | `halt` (or `redirect`) skips the rest of 5 and 6 |
| 6 | The route, or 405, or `not_found` | | `halt` and `redirect` answer; an exception invokes `error` (default 500) |
| 7 | `after` filters covering the path, in declaration order | also after a halt, a redirect, a 404, a 405 and a 500 | — |
| 8 | The rest of each `around` block, innermost first | | an exception invokes `error` (default 500) |
| 9 | Session save | once per request, when a step used the session, unless the answer is 5xx | a store error answers 500 |

The session loads on first use, in any of steps 4 to 8, never before: a request that does not
touch it loads nothing. A signed cookie is written on change or when opted-in renewal is due.

**Authentication and CSRF.** The filters run in the order they are declared, so the order
is the app's choice. Declaring the sign-in check first:

```ruby
before "/api" do
  halt 401, {error: "unauthorized"} if UNSAFE.include?(request_method) && session["user"].nil?
end
csrf_protection
```

answers a signed-out write 401, and a signed-in one with a missing or wrong token 403. A
valid token runs the route once. Declaring `csrf_protection` first answers both 403,
and the sign-in check never runs for a request without a token. GET, HEAD and OPTIONS
pass CSRF. Both orders are in the probe.

**What a 500 keeps.** An exception in the route, an `after` filter or an `around` block
resets the response: headers and cookies set before it are dropped, `default_headers`
are written again and the error handler runs. A route error still reaches the after
filters. A raising after filter skips later after filters. If an around block raises
before calling `rest.call`, the inner steps never run. Outer blocks that called
`rest.call` resume normally. The final status controls saving the session. A 5xx skips
the save even when an earlier step changed the session. Side effects the route made before raising (a database write) are
not undone: use a transaction.

### Optional features: separate requires

| Feature | Level | Runtime | Probe |
|---|---|---|---|
| `road/cors` (`cors origins:, ...`) | stable | both | [api/cors](../probes/api/cors.rb) |
| `road/password` (`Road::Password.digest`, `verify`, `refuse`, `needs_rehash?`, `use`, `argon2_available?`) | experimental | both (see notes below) | [api/password](../probes/api/password.rb), [api/argon2](../probes/api/argon2.rb), [rack/argon2](../probes/rack/argon2.rb), [isolation](../probes/isolation.rb) |
| `road/bcrypt` (`Road::Password.verify` also takes the `$2a$`, `$2b$` and `$2y$` digests of a Rails app, cost 4 to 16; needs the `bcrypt` gem, natively [our port](road-cli.md#gems-that-bring-c-code)) | experimental | both | [bcrypt](../probes/bcrypt/app.rb), [rack/bcrypt](../probes/rack/bcrypt.rb) |
| `road/jwt` (HS256 only; `encode`, `decode` with `exp`/`nbf`, refuses `alg` other than HS256; `bearer_token`) | stable | both | [api/jwt](../probes/api/jwt.rb), [api/bearer_token](../probes/api/bearer_token.rb) |
| `road/typed_params` | stable | both | [api/typed_params](../probes/api/typed_params.rb) |
| `road/nested_params` (`Road::NestedParams.parse`, `Invalid`) | stable | both | [nested_params](../probes/nested_params.rb) |
| `road/template` and `bin/road-views` (precompiled ERB, and Haml and Slim through spin-weave) | stable | both | [views](../probes/views/probe.rb); the generated views are checked against their templates |
| `road/sqlite` (`Road::SQLite`, an alias of `Spinoff::SQLite`; `Road::SQLiteError`; `Road::SQLitePool` per-thread helper) | stable alias; `SQLitePool` experimental | both | [road_sqlite](../probes/road_sqlite.rb), [isolation](../probes/isolation.rb) |
| `road/schema_status` | experimental | both | [cli](../probes/cli/check.rb) |
| `road/cli` (`Road::CLI`: command, default, task, check, require_env, routes; the built-in help, version and doctor commands; exit 0/1/2) | stable | both | [cli](../probes/cli/check.rb) |
| `road/websocket` (`websocket(handler, protocols: nil)`, `opened`/`received`/`closed`, `send_text`, `send_binary`, `socket.protocol`) | experimental | both (see notes below) | [websocket](../probes/websocket_check.rb), [api/websocket_subprotocols](../probes/api/websocket_subprotocols.rb), [rack/websocket](../probes/rack/websocket.rb) |
| `road/cable` (`cable(handler, origin: nil)`, `Road::Cable::Connection`, `Road::Cable::Subscription`) | experimental | both. Action Cable JSON protocol (`actioncable-v1-json`): welcome, 3 s ping timer, 16 KB / bad-JSON close (1009/1003), subscription registry (limit 32, duplicate confirm, reject, unsubscribe, close cleanup), `deliver`/`deliver_json`, `disconnect`, and optional `Origin` check (403) | [cable](../probes/cable_check.rb), [rack/cable](../probes/rack/cable.rb) |
| `stream(content_type = nil) { \|out\| ... }` | experimental | both. HTTP/1.1 chunked (HTTP/1.0 raw until close) under `Road::Server`; streaming `StreamBody` under Rack. Holds its worker in single-threaded mode, or runs on a pool thread with per-chunk backpressure under `road/threads`. `after` filters and session save run before the first byte; `HEAD` and `304` skip the block; vanished/slow clients stop the block via `Road::StreamClosed` | [streaming](../probes/streaming_check.rb), [concurrency](../probes/concurrency.rb), [rack/streaming](../probes/rack/streaming.rb) |
| `road/events` (`events(keep_alive: 15.0) { \|socket\| ... }`) | experimental | both. Runs on `Road::Server`'s event loop without holding the worker; under Rack uses `rack.hijack` when present else a streaming `RackBody`. Supports `send_event(data, event:, id:)`, `retry(ms)`, `comment(text)`, `subscribe`, `every`, `on_close`, `last_event_id`, `close`, and keep-alive comments | [events](../probes/events_check.rb), [rack/events](../probes/rack/events.rb) |
| `socket.subscribe` / `socket.unsubscribe` / `Road.broadcast` (`Road::Broadcast::MAX`, 64 KiB) | experimental | both (see notes below) | [broadcast](../probes/broadcast.rb), [api/broadcast_hook](../probes/api/broadcast_hook.rb), [events](../probes/events_check.rb), [rack/websocket](../probes/rack/websocket.rb), [rack/events](../probes/rack/events.rb) |
| `socket.every(seconds)` and the handler's `tick(socket)` | experimental | both | [broadcast](../probes/broadcast.rb), [rack/websocket](../probes/rack/websocket.rb) |
| `around(prefix = "") { \|req, rest\| ... }` | experimental | both. The first wrapper is outermost. Calling `rest.call` twice runs the inner chain once. An early response skips the inner chain. | [around](../probes/api/around.rb), [HTTP](../probes/around_http.rb), [Rack threads](../probes/rack/around_threads.rb) |
| `road/worker` (`Road::Worker.new(name, interval:).run { }`: again at once while the block returns true; errors logged; TERM/INT finish the pass and exit 0) | experimental | both | [worker](../probes/worker.rb), [outbox](../examples/outbox/check.rb) (an outbox relay built on it) |
| `road/threads` (`THREADS=N`, `QUEUE_LIMIT`, bounded pool + 503, per-thread `Road::Context`/observers/`Road::SQLiteSessions`, `Road.thread_id`, `Road::Lock`) | experimental | both | [isolation](../probes/isolation.rb), [concurrency](../probes/concurrency.rb), [closed_connections](../probes/closed_connections_check.rb) |
| `on: :loop` / `on: :pool` on a route: with `THREADS`, `:loop` runs the route on the event loop instead of a pool thread, with the same filters, sessions and errors; the pool finishes a reply that streams, sends a file or upgrades. Any other value raises at definition. No pool, or Rack: no effect | experimental | both (`Road::Server` only) | [loop_routes](../probes/loop_routes.rb) |
| `server.cached_get(prefix) { \|req, res\| ... }`: GET/HEAD answered on the event loop, before routing, filters and sessions, with or without a thread pool; `Road::PageCache#serve_cached` for pages `cached_page` kept | experimental | both (`Road::Server` only) | [loop_cache](../probes/loop_cache.rb), [concurrency](../probes/concurrency.rb) |
| `road/flash` (`flash["notice"] = ...`, `flash.now`, `flash.keep`, `flash.discard`: works with cookie and server sessions, preserved on 5xx) | experimental | both | [api/flash](../probes/api/flash.rb) |
| `road/paths` (`as: :name` on routes, `Road::PathHelpers.generate`/`segment`/`splat`/`with_query`, `road paths [--check]`) | experimental | both (CLI CRuby only) | [api/paths](../probes/api/paths.rb), [tools/paths_command](../probes/tools/paths_command.rb) |
| `road/pagination` (`page_number`, `page_href`, `query_with`, `link_pages`: a page number that is always from 1 to 1,000,000, links that keep and re-encode the other parameters, `Link` with `next` and `prev`) | experimental | both | [api/pagination](../probes/api/pagination.rb) |
| `road/forms` (`Road::Form`, `form_for`: escaped labels/fields/errors, automatic CSRF on non-GET when sessions are active, 422 value preservation) | experimental | both | [api/forms](../probes/api/forms.rb) |
| `road/formats` (`accepts(:html, :json)`: RFC 9110 `Accept` quality negotiation, `Vary: Accept`, 406) | experimental | both | [api/formats](../probes/api/formats.rb) |
| `road/optional_routes` (optional `(...)` groups and `.:format` suffixes expanded into plain segment-tree routes at boot) | experimental | both | [api/optional_routes](../probes/api/optional_routes.rb) |
| `road/i18n` (`translations Locales, default:`, `t(key, count:, ...)`, CLDR plurals for `en`/`ja`/`uk`, `road i18n [--check]`) | experimental | both (CLI CRuby only) | [api/i18n](../probes/api/i18n.rb), [tools/routes_command](../probes/tools/routes_command.rb), [tools/i18n_command](../probes/tools/i18n_command.rb) |
| `road/assets` (`assets`, `Road::Assets`: confined static + SPA asset serving with immutable fingerprinted caching, ETag/304 revalidation, and API 404 separation) | experimental | both | [api/assets](../probes/api/assets.rb), [rack/assets](../probes/rack/assets.rb) |
| `road/rate_limit` (`rate_limit name, to:, within:, by: nil`, `rate_limits max_keys:, clock:`: in-memory per-process fixed-window limiter keyed by `client_ip` or `by:`, 429 + `Retry-After` or custom block, bounded memory, thread-safe under `road/threads` and Puma) | experimental | both | [api/rate_limit](../probes/api/rate_limit.rb), [rate_limit_http](../probes/rate_limit_http.rb), [rack/rate_limit](../probes/rack/rate_limit.rb) |

**Passwords (`road/password`).** Defaults to PBKDF2-HMAC-SHA256 at 600,000 iterations.
Opt-in Argon2id (`$argon2id$v=19$m=19456,t=2,p=1$salt$hash`) uses OpenSSL 3.2+ `EVP_KDF`
natively, or OpenSSL 3.2+ with `fiddle` / optional `gem "argon2"` on CRuby (builds and
PBKDF2 work everywhere). Argon2id checks strict bounds before allocation and limits work
with a per-process `max_concurrent` semaphore.

**WebSockets (`road/websocket`).** Runs natively under `Road::Server`, and under Rack
through `rack.hijack` (Puma) with one thread per socket; without `rack.hijack` the route
answers 501. `protocols:` selects the first server token offered by the client (whole,
case-sensitive HTTP tokens; accepts with no header when none matches).

**Pub/sub (`subscribe`, `unsubscribe`, `Road.broadcast`).** Covers
`socket.subscribe(channel)` / `socket.subscribe(channel) { |message| ... }`,
`socket.unsubscribe(channel_or_handle)`, and
`Road.broadcast(channel, message, event: nil, id: nil)` (`Road::Broadcast::MAX`, 64 KiB).
Without a block, `subscribe` forwards `message` directly and returns `socket`. With a block,
it invokes the block per broadcast (isolated from other sockets on error) and returns a
handle for selective `unsubscribe(handle)`; `unsubscribe(channel)` drops all subscriptions
on that channel, and closing drops every handle. Under `Road::Server`, broadcasts reach
every forked worker and the jobs process through one non-blocking datagram inbox per worker
(a full inbox drops the message for that worker). Under Rack, broadcasts reach the current
process only; Puma's workers do not share them.

### Instrumentation hooks: experimental, both runtimes

Each app holds one optional observer (default `nil`), with no dependency on `spin-profiler`.
Checked by [api/observer](../probes/api/observer.rb) and [rack/observer](../probes/rack/observer.rb).

- **Registration and opt-out.** Set `App.observer = sink` at boot (`App.observer` reads it; `App.observer = nil` detaches). Attaching calls `sink.hello("road", "request,phase")`. An in-flight request finishes on the observer captured at its start; a replacement or detach takes effect on the next request. When `App.observer` is `nil`, dispatch skips observer callbacks, timestamps, formatting and allocations.
- **Callbacks.** Plain methods only (no `respond_to?`, `send` or shared superclass), passed strings and integers only: `hello(host, capabilities)`, `request_start(method, route)`, `request_finish(status, outcome)`, `phase_start(name)` and `phase_finish(outcome)`. `method` is an allowlisted HTTP verb else `"OTHER"`; `route` is the canonical declared template (`"/posts/:id(int)"`, `"/files/*name"`) or `"(unmatched)"` (404/405), never concrete path segments, query strings, headers, cookies, bodies or exception text. `outcome` is `"ok"`, `"halted"` or `"error"`.
- **Supported phases and nesting.** Automatic phases: `around` (inclusive of inner phases), `before`, `handler`, `not_found`, `error`, `after`, `session.load` and `session.save`. Road never infers auth or template rendering from filters or helpers; wrap unobservable work explicitly with `phase("render") { ... }` (zero-cost pass-through when detached). Nested `App.call`/`App.serve` sharing one observer emits a `nested_request` phase so the outer request stays balanced; distinct observers each get a request.
- **Boundary and exclusions.** The request span starts after route lookup (needed for the canonical template) and finishes in `ensure` after session save. Early transport rejections (`config.ru` middleware, `max_body:`/`MAX_BODY` 413, `MAX_HEAD` 431, `Expect` 417, malformed 400), response body transmission (`send_file`/socket writes), `log_requests` formatting and post-upgrade WebSocket callbacks (`101` ends HTTP request tracing) are outside this boundary. Background callbacks (`Server#every`, `Road::Worker`, WebSocket handlers) start separate traces.
- **Isolation and fork.** Road rescues `StandardError` from every observer callback (counted in `App.observer_errors`) and blocks observer re-entry so observer failures or recursion never alter responses. `App.reset_after_fork` (called automatically in `Road::Server` workers/jobs and on PID change) resets Road's per-process observer bookkeeping; callers still reset their sink (`sink.reset_after_fork`) in forked children.

### Server: `Road::Server`, native

| API | Level | Probe |
|---|---|---|
| `Road::Server.from_env(handler).run`; `BIND`, `PORT`, `WORKERS`, `IDLE_TIMEOUT`, `MAX_BODY`, `SHUTDOWN_TIMEOUT`, `WRITE_TIMEOUT` | stable | [server](../probes/server/check.rb), [streaming](../probes/streaming_check.rb) |
| Non-blocking per-connection writes and file streaming (5 s write-stall limit; a slow reader never stalls other clients) | stable | [server](../probes/server/check.rb), [lifecycle](../probes/lifecycle/check.rb) |
| Chunked request bodies (`Transfer-Encoding: chunked`) and `Expect: 100-continue`, with memory-to-disk spooling at `SPOOL_AT`, live `max_body:`/`MAX_BODY` 413 enforcement, dropped trailers, and strict 400 anti-smuggling checks | stable | [chunked](../probes/chunked_check.rb), [api/chunked_decoder](../probes/api/chunked_decoder.rb), [body_limit](../probes/body_limit_check.rb), [refusals](../probes/refusals_check.rb): a client still sending gets to read the 413 |
| Readiness line, graceful SIGTERM with its deadline, crashed-worker restart, orphan exit ([operations.md](operations.md)) | stable | [lifecycle](../probes/lifecycle/check.rb) |
| `server.every(seconds) { }` jobs: one jobs process per scheduler. Runs may repeat. Shutdown waits up to the deadline | stable | [server](../probes/server/check.rb), [lifecycle](../probes/lifecycle/check.rb) |
| Each worker dispatches one request at a time by default (scales with `WORKERS`); opt in to `require "road/threads"` and `THREADS=N` for per-worker thread pools | stable (default); experimental (`road/threads`) | [lifecycle](../probes/lifecycle/check.rb), [concurrency](../probes/concurrency.rb) |
| Streaming responses (`stream`) and Server-Sent Events (`events`) | experimental | [streaming](../probes/streaming_check.rb), [events](../probes/events_check.rb) |
| Rack middleware natively | **never**: use `around` | — |

### Rack threads

On CRuby, every Rack call keeps its own request context, including overlapping threads
and nested `App.call`s. This is checked by [rack/isolation](../probes/rack/isolation.rb).
The supported setup is still one thread per process (`puma -t 1:1`): app state shared
across threads (class instance variables, caches) is not made thread-safe by Road.

## Tools: CRuby only

| Tool | Level | Check |
|---|---|---|
| `road` (new, generate migration, generate resource, generate authentication, generate password-reset, generate email-confirmation, generate two-factor, db migrate, db seed, routes, views, paths, i18n, emails, server, build, test, verify, setup, agents, doctor) | experimental in 1.0: generators may grow | `bin/cli-check`, [tools/paths_command](../probes/tools/paths_command.rb), [tools/i18n_command](../probes/tools/i18n_command.rb), [tools/dev_server](../probes/tools/dev_server.rb), [tools/db_migrate](../probes/tools/db_migrate.rb), [tools/generate_resource](../probes/tools/generate_resource.rb), [tools/generate_resource_access](../probes/tools/generate_resource_access.rb), [tools/generate_password_reset](../probes/tools/generate_password_reset.rb), [tools/generate_email_confirmation](../probes/tools/generate_email_confirmation.rb), [tools/generate_two_factor](../probes/tools/generate_two_factor.rb), [tools/test_database](../probes/tools/test_database.rb), [tools/verify](../probes/tools/verify.rb), [tools/emails](../probes/tools/emails.rb), [tools/generate_resource_lists](../probes/tools/generate_resource_lists.rb), [tools/agent_guide](../probes/tools/agent_guide.rb), [tools/agents_command](../probes/tools/agents_command.rb), [tools/setup_command](../probes/tools/setup_command.rb), [tools/doctor_command](../probes/tools/doctor_command.rb) |
| `road build` and `road-build` refuse when `config.ru` (beside the entry or at the project root) adds Rack middleware or cannot be checked; `--allow-rack-middleware` builds anyway. `road doctor` warns. config.ru is parsed, never run | stable | [rack/middleware_warning](../probes/rack/middleware_warning.rb), `bin/cli-check` |
| `road-build ENTRY -o OUT` | stable | `bin/installed-pair`, `bin/starter-check` |
| `road-build` with gems that bring C code, named in `spin.toml` | experimental | `bin/probe` (`c_package`), `probes/tools/build_spin_manifest.rb` |
| `road-views` and `road views [--check] [--module NAME] [VIEWS_DIR] [OUT.rb]`: one parser, the same bytes; VIEWS_DIR defaults to `views`, OUT.rb to `VIEWS_DIR.rb`; `--check` writes nothing and exits 1 on a missing or stale file. Both ship as gem executables | stable | [tools/views_command](../probes/tools/views_command.rb), `bin/probe` (generated/...), `bin/cli-check` |

## Gates

| Gate | Command | Where | When |
|---|---|---|---|
| CRuby fast check | `bin/probe --ruby-only` | 3.4, 4.1 on Ubuntu (hosted); 4.0 weekly | every PR |
| Native parity | `SPINEL_ROOT=... bin/probe` | macOS arm64 and Linux amd64; hosted runners when the compiler builds there, else a required local run | every PR that touches lib/ or probes/, and before a tag |
| Installed packages | `bin/installed-pair`, `bin/starter-check`, `bin/cli-check` | macOS arm64 | before a tag |
| Compiler canary | `bin/probe --edge` | any | advisory, weekly |
| spin-off release | `bin/spinoff-check --latest` | any | fails weekly once RubyGems has a spin-off outside the range |
| Load and benchmarks | `probes/bench/run`, `bin/membench` | local | never a gate (not deterministic) |

**What fails a gate:**

- A probe whose CRuby output differs from `probes/expected/NAME.txt`.
- A native output that differs from the CRuby output.
- A probe without an expected file, or an expected file without a probe.
- A refused or failed native build.
- A Spinel checkout at another revision.
- A `Road::VERSION` that disagrees with the CHANGELOG.
- A spin-off range, `Gemfile.lock` or doc that disagrees with the others (`bin/spinoff-check`).

Each run's `build/matrix.json` records the platform, the Ruby, the compiler revision and
version string, and every check's status and diagnostic. Archive it with the candidate's
package checksums (`bin/support/installed-gems.sh` prints them) as the evidence for a
release.

## Upgrading to 1.0

For apps upgrading from 0.5.x:

- **Custom `SessionStore` subclasses:** rename `load(ctx)` to `load_session(ctx)` and
  `save(ctx)` to `save_session(ctx)`. The built-in stores are already renamed.
- **spin-off:** move to `~> 0.17.0` if you use `road/sqlite`.
- **Spinel:** rebuild your compiler at the new `Road::SPINEL`. `road doctor` checks it.
- **Apps made from the starter:** in the original inventory example, the starter's `bin/check` exited 0 when a
  test failed. Take the new `bin/check` from `road new`.

## Reporting a problem

Report a bug on the repository's issue tracker with the smallest probe that shows it:
the CRuby output, the native output, and `road doctor`.

Do not report security problems in public issues. Report them privately through
[GitHub's private vulnerability reporting](https://github.com/rubyspins/spin-road/security).
Include the affected version and the runtime (Rack or native).

Never attach credentials, session secrets or app databases to a report.

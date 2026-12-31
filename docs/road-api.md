# App API

Quick lookup for everything you can write in a Road app. If you are new, start with
[Getting Started](getting-started.md). Each topic has its own guide with examples, defaults, and limits:

| Topic | What it covers |
| --- | --- |
| [Routing](routing.md) | Verbs, `:id(int)`, `on`, `mount`, filters, errors, CORS, logging, request IDs, rate limits, `on: :loop`, body limits |
| [Requests and responses](requests-and-responses.md) | `params`, JSON, typed/nested params, uploads, cookies, files and byte ranges, `halt`, `stream`, escaping, forms, flash, i18n |
| [Caching](caching.md) | Conditional `304` (`etag`), `cached_static`, `page_cache`, `Road.page_part`, `road/gzip`, event-loop `cached_get` |
| [Live pages](live-pages.md) | Server-Sent Events (`events`), WebSockets (`websocket`), `Road.broadcast`, Action Cable (`cable`) |
| [Workers and commands](workers-and-commands.md) | `Server#every`, `Road::Worker`, and `Road::CLI` for compiled binaries |
| [Testing](testing.md) | In-process testing on CRuby and Spinel with `Road::Testing::Client` |
| [Coming from Sinatra or Roda](coming-from-sinatra-or-roda.md) | What is the same, what differs by design, and replacing Rack middleware |
| [Sessions](sessions.md) | Signed cookies, SQLite server-side sessions, CSRF, `same_origin_writes`, and passwords |

Every helper in a route or filter is a class method on `Road` reading the active request through
`Road::CURRENT`. Write app helpers as plain `def`s in a module and `extend` your app class with it
([why](routing.md#how-routes-work-without-metaprogramming)).

## Routing and app setup

| API | What it does |
| --- | --- |
| `get`, `post`, `put`, `patch`, `update`, `delete`, `options`, `head` | Define a route (`max_body:`, `as:`, `on:`) — [Routing](routing.md#verbs-and-path-patterns) |
| `on "/prefix" { }` | Nest routes and filters under a prefix at boot — [Grouping](routing.md#grouping-with-on-and-mount) |
| `mount "/prefix", OtherApp` | Copy another Road app's routes and filters under a prefix — [Grouping](routing.md#grouping-with-on-and-mount) |
| `road/optional_routes` | Optional `(...)` route groups and `.:format` suffixes — [Optional segments](routing.md#optional-segments-and-named-routes) |
| `road/paths` (`as: :name`, `Road::PathHelpers`) | Named routes and generated `Paths.<name>_path` helpers — [Named routes](routing.md#optional-segments-and-named-routes) |
| `before(prefix = "") { }`, `after(prefix = "") { }` | Prefix-scoped filters in declaration order — [Filters](routing.md#filters) |
| `around(prefix = "") { \|req, rest\| ... }` | Wrap filters and route on both runtimes — [Filters](routing.md#filters) |
| `not_found { }`, `error { \|e\| }` | Custom 404 and 500 handlers — [Missing pages and errors](routing.md#missing-pages-and-errors) |
| `method_override` | Let POST forms send PUT, PATCH, or DELETE via `_method` — [Method override](routing.md#form-method-override) |
| `default_headers`, `content_security_policy` | Headers applied to every response, two safe ones by default — [Default headers](routing.md#default-headers-and-content-security-policy) |
| `cors` (`road/cors`) | Built-in CORS preflight and response headers — [CORS](routing.md#cors-roadcors) |
| `log_requests`, `request_ids` | Structured request logs and `X-Request-Id` propagation — [Logging and IDs](routing.md#request-logging-and-request-ids) |
| `rate_limit`, `rate_limits` (`road/rate_limit`) | Per-process fixed-window rate limiter — [Rate limiting](routing.md#rate-limiting-roadrate_limit) |
| `on: :loop` / `on: :pool` | Run microsecond routes on the event loop when `THREADS > 0` — [Event loop routes](routing.md#running-a-route-on-the-event-loop) |
| `observer`, `observer=`, `observer_errors`, `phase(name)`, `reset_after_fork` | Optional instrumentation hooks — [Contract](contract.md#instrumentation-hooks-experimental-both-runtimes) |
| `App.serve`, `App.call(env)`, `App.handler`, `App.router` | Native, Rack, and `Road::Server` entry points — [Routing](routing.md) |

## Request helpers

| Helper | What it returns |
| --- | --- |
| `params`, `query`, `form`, `param_values(name)` | Merged String params, query fields, form fields, repeated values — [Parameters](requests-and-responses.md#parameters-and-bodies) |
| `req.path_params`, `req.param(name)`, `req.form?`, `req.multipart?` | Path captures and content-type checks — [Parameters](requests-and-responses.md#parameters-and-bodies) |
| `body`, `req.body_path` | Raw body String or path to a spooled temp file — [Parameters](requests-and-responses.md#parameters-and-bodies) |
| `json_body`, `json_body { ... }` | Parsed JSON body (halts `400` or runs block on error) — [Parameters](requests-and-responses.md#parameters-and-bodies) |
| `header(name)`, `req.headers`, `cookie(name)`, `cookies` | Request headers and cookies — [Headers and cookies](requests-and-responses.md#headers-cookies-and-request-metadata) |
| `path`, `request_method`, `host`, `base_url`, `local_path?` | Request URL, method, origin, and safe redirect check — [Metadata](requests-and-responses.md#headers-cookies-and-request-metadata) |
| `req.route_pattern`, `request_id`, `req.request_id` | Matched route template and per-request ID — [Metadata](requests-and-responses.md#headers-cookies-and-request-metadata) |
| `client_ip`, `ip`, `req.remote_addr`, `Road.proxy_address?` | Verified client peer vs forwarding headers — [Client address](requests-and-responses.md#client-address) |
| `memo(:key) { ... }` | Per-request memoization (caches `nil` and `false`) — [Memoization](requests-and-responses.md#per-request-memoization) |
| `upload(name)`, `uploads`, `Road::Upload` | Multipart files spooled above `SPOOL_AT` — [File uploads](requests-and-responses.md#file-uploads) |
| `Road::TypedParams` (`road/typed_params`) | Strict `integer` and `boolean` parameter parsing — [Typed parameters](requests-and-responses.md#typed-query-and-form-parameters-roadtyped_params) |
| `Road::NestedParams.parse` (`road/nested_params`) | Bracketed form field parsing — [Nested fields](requests-and-responses.md#nested-bracket-fields-roadnested_params) |
| `bearer_token` (`road/jwt`) | Token from `Authorization: Bearer ...` — [Metadata](requests-and-responses.md#headers-cookies-and-request-metadata) |
| `req` | Active `Road::Request` object — [Requests](requests-and-responses.md#reading-the-request) |

## Response helpers

| Helper | What it does |
| --- | --- |
| `text(s)`, `html(s)`, `json(value)` | Set body and `Content-Type` (returning a `Hash`/`Array` also sends JSON) — [Writing the response](requests-and-responses.md#writing-the-response) |
| `status(code)`, `content_type(type)`, `set_header(name, value)` | Set status code and response headers — [Writing the response](requests-and-responses.md#writing-the-response) |
| `halt(status, body)`, `redirect(location, status = 302)`, `not_found!` | Stop early via `Road::Halt < Exception` — [Writing the response](requests-and-responses.md#writing-the-response) |
| `set_cookie(...)`, `delete_cookie(...)` | Percent-encoded cookies with optional domain and `Max-Age=0` deletion — [Cookies](requests-and-responses.md#cookies) |
| `static`, `send_file`, `res.send_path`, `assets` (`road/assets`) | Stream files from disk with HTTP byte ranges — [Files and byte ranges](requests-and-responses.md#files-and-byte-ranges) |
| `stream(content_type = nil) { \|out\| ... }` | Chunked streaming response (`Road::StreamClosed` on disconnect) — [Streaming](requests-and-responses.md#streaming-responses) |
| `Road.h(text)`, `Road.query_component(value)` | HTML and query-component escaping — [Escaping](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |
| `accepts(*formats)` (`road/formats`) | RFC 9110 `Accept` content negotiation (`Vary: Accept`, `406`) — [Negotiation](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |
| `flash` (`road/flash`), `form_for` / `Road::Form` (`road/forms`) | One-time flash messages and escaped HTML forms — [Forms and flash](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |
| `translations`, `t`, `locale` (`road/i18n`), `road views` | Compiled JSON translations and precompiled ERB views — [i18n and views](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |
| `page_number`, `page_href(number)`, `query_with(name, value)`, `link_pages(page)` (`road/pagination`) | Page number, links that keep the other parameters, and the `Link` header — [Lists in pages](pagination.md) |
| `res` | Active `Road::Response` (`res.status`, `res.write`, `res.body=`, `res.file`) — [Responses](requests-and-responses.md#writing-the-response) |

## Caching

| API | What it does |
| --- | --- |
| `etag(tag, weak: false)`, `req.if_none_match` (`road/conditional_get`) | Conditional GET/HEAD and `304 Not Modified` — [Conditional GET](caching.md#conditional-get-and-head) |
| `cached_static` (`road/static_cache`) | Fingerprinted static files gzipped in memory — [Static cache](caching.md#static-files-in-memory) |
| `page_cache`, `cached_page`, `Road.page_part` (`road/page_cache`) | In-memory HTML page cache with fragment splicing and invalidation — [Page cache](caching.md#page-cache) |
| `Road::SQLiteVersion` (`road/sqlite`) | SQLite `PRAGMA data_version` tracker for `page_cache` — [Page cache](caching.md#page-cache) |
| `Road::Gzip` (`road/gzip`) | Cross-runtime gzip compression and `Accept-Encoding` check — [Gzip](caching.md#standalone-gzip) |
| `server.cached_get(prefix)`, `serve_cached` | Answer asset and page hits on the event loop — [Cached GETs](caching.md#cached-gets-on-the-event-loop) |

## Live pages

| API | What it does |
| --- | --- |
| `events(keep_alive: 15.0) { \|socket\| ... }` (`road/events`) | Non-blocking Server-Sent Events on the event loop — [SSE](live-pages.md#server-sent-events) |
| `websocket(handler, protocols: nil)` (`road/websocket`) | WebSockets with subprotocols, timers, and `Road::WebSocket::Text` — [WebSockets](live-pages.md#websockets) |
| `socket.subscribe`, `socket.unsubscribe`, `Road.broadcast` | Cross-worker pub/sub for WebSockets and SSE — [Broadcasting](live-pages.md#broadcasting-across-workers) |
| `cable(handler, origin: nil)`, `Road::Cable::Connection` (`road/cable`) | Action Cable JSON protocol (`actioncable-v1-json`) — [Action Cable](live-pages.md#action-cable) |

## Sessions, authentication, and security

| API | What it does |
| --- | --- |
| `sessions`, `session` (`road/session`) | HMAC-SHA256 signed cookie sessions with optional sliding renewal — [Sessions](sessions.md#signed-cookie-lifetime) |
| `server_sessions`, `login_session`, `logout_session`, `revoke_sessions`, `session_account` (`road/server_sessions`, `road/sqlite_sessions`) | Server-side sessions with rotation and revocation — [Server-side sessions](sessions.md#server-side-sessions) |
| `csrf_protection`, `csrf_token`, `csrf_tag`, `same_origin_writes` | Cross-site write and CSRF protection — [Forms from other sites](sessions.md#forms-from-other-sites) |
| `Road::Password` (`road/password`), `road/bcrypt` | PBKDF2 / Argon2id password hashing and Rails bcrypt migration — [Passwords](sessions.md#passwords), [Accounts](authentication.md#coming-from-rails) |
| `Road::JWT` (`road/jwt`), `Road::Signed` (`road/signed`) | HS256 JWTs and purpose-scoped signed tokens — [Utilities](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |

## Workers, CLI, testing, and utilities

| API | What it does |
| --- | --- |
| `server.every(seconds) { }` | Periodic jobs in a forked process beside workers — [Scheduled jobs](workers-and-commands.md#scheduled-jobs-with-serverevery) |
| `Road::Worker` (`road/worker`) | Standalone background worker loop with `SIGTERM` handling — [Workers](workers-and-commands.md#standalone-workers-with-roadworker) |
| `Road::CLI` (`road/cli`), `Road::SchemaStatus` (`road/schema_status`) | Subcommands, tasks, routes, and doctor checks for compiled binaries — [Binary CLI](workers-and-commands.md#a-command-line-for-the-binary) |
| `Road::Testing::Client` (`road/testing`) | In-process route testing on CRuby and Spinel — [Testing](testing.md) |
| `Road::SQLite`, `Road::SQLitePool`, `Road::SQLiteError` (`road/sqlite`) | SQLite connection alias and per-thread pool — [Operations](operations.md#serving-concurrent-slow-requests-roadthreads) |
| `road/threads`, `Road.thread_id`, `Road::Lock`, `Road::Semaphore` | Opt-in per-worker thread pool — [Operations](operations.md#serving-concurrent-slow-requests-roadthreads) |
| `Road::Text.time_ago`, `pluralize`, `truncate`, `word_wrap` (`road/text`) | "3 hours ago" and other text for pages and email — [Time zones and text](time-and-text.md) |
| `Road::UserAgent` (`road/user_agent`) | Browser and OS parsing from `User-Agent` — [Utilities](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |

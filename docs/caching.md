# Caching

Save work on repeat reads with conditional `304` responses, in-memory static assets, gzipped HTML page
caches that invalidate on database writes, and event-loop lookups that answer hits without routing.

```ruby
require "road/page_cache"
require "road/session"
require "road/sqlite"

class App < Road
  sessions secret: ENV.fetch("SESSION_SECRET")
  DATA = Road::SQLiteVersion.new("app.sqlite3")
  page_cache(megabytes: 64) { DATA.version }

  get "/rooms/:id(int)" do |id|
    halt 404 unless member?(id)
    cached_page(etag: true, vary: ["turbo-frame"]) { html render_room(id) }
  end
end
```

## Conditional GET and HEAD

Require `road/conditional_get` for `etag(tag, weak: false)` and `req.if_none_match`. Call `etag` in a `GET`
or `HEAD` route after checking authorization and confirming the resource exists. Set cache metadata before
calling it, and render the body after it:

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
      json({ "id" => id, "title" => item.title })
    end
  end
end
```

- Pass an unquoted string; Road quotes it and adds `W/` when `weak: true`.
- For a strong tag, choose a key that changes whenever the response bytes change — include format, language,
  or a render version when serialization changes.
- On a `200` response, a matching `If-None-Match` halts with `304 Not Modified`, keeping the `ETag` and
  cache headers, with an empty body and no `Content-Length`. Road uses weak comparison, accepts tag lists
  and `*`, and ignores malformed header values (see
  [RFC 9110 §13.1.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-13.1.2)).

## Static files in memory

Require `road/static_cache` to keep fingerprinted files in each worker's memory, read once and gzipped once:

```ruby
require "road/static_cache"

class App < Road
  cached_static "/assets", "public/assets" # megabytes: 32, entries: 1024
end
```

- Use `"/"` or `""` to serve at the root URL; explicit app routes take precedence. The same path-safety 404
  rules apply as with `static`.
- Responses carry `cache_control:` (`"public, max-age=31536000, immutable"` by default). Because a cached
  file is never re-read from disk, give each file a content hash in its name.
- Files that gzip makes smaller are kept in both forms and answered with `vary: accept-encoding` (gzipped
  for clients that accept gzip); already-compressed files such as images are kept once.
- Range requests, files over 1 MiB, files that do not fit the budget, and `megabytes: 0` fall back to disk
  just as `static` does. Past `megabytes:` or `entries:`, the oldest file is dropped first.

## Page cache

Require `road/page_cache` to keep rendered HTML pages in each worker's memory. Pass `page_cache` a block
returning an `Integer` that changes whenever cached pages may be stale. For SQLite, `Road::SQLiteVersion`
reads `PRAGMA data_version` on a read-only connection of its own, which advances after any other connection
commits. Wrap queries and rendering in `cached_page`, keeping access checks outside it.

- **Cache key:** `GET` or `HEAD`, path and query, `Cookie`, `Accept`, `Host`, `X-Forwarded-Proto`, whether
  the client accepts gzip, and any header named in `vary:` (which is also added to the response's `Vary`
  header alongside `Accept-Encoding`).
- **Cache hit:** skips the block and replays the body with its `content-type`, `cache-control`, `vary`,
  `content-language`, and `content-encoding` (compressed once when stored).
- **What is kept:** only non-empty `200` `text/html` answers that set no cookie, leave the session
  unchanged, and have no `content-encoding`, file, stream, or event stream. Because `cached_page` checks the
  session for changes when caching is active, configure `sessions` or `server_sessions` in the app.
- **Invalidation:** the version is read before lookup and again before storing, so a write committed during
  rendering is never cached. A new version empties the worker's cache. Pass `version:` when your access
  check already read it so a hit queries the database once.
- **ETags:** `etag: true` adds a weak ETag of the HTML and answers matching `If-None-Match` with `304`,
  cached or not.

### Reusable page fragments

For pages built from repeated fragments (such as messages in a chat room), wrap each fragment with
`Road.page_part(key, html)` inside `cached_page`:

```ruby
cached_page(etag: true) do
  items = messages.map { |m| Road.page_part("msg:#{m.id}:#{m.updated_at}", Views.message(m)) }.join
  html Views.layout { items }
end
```

On a page-cache miss, Road splices cached raw-deflate blocks for consecutive fragment runs (using a 32 KiB
preset dictionary per piece when a run shifts) and for the surrounding layout segments, and computes the
weak ETag from the parts' digests instead of recompressing or rehashing the whole page. Outside
`cached_page`, or with `megabytes: 0`, `Road.page_part` returns `html` unchanged. Unfragmented pages up to
128 KiB also reuse their whole-page gzip and ETag by body.

## Standalone gzip

Require `road/gzip` to compress or inspect `Accept-Encoding` directly (identical bytes on CRuby and
natively):

- `Road::Gzip.compress(bytes)` returns gzip bytes (or `""` on failure).
- `Road::Gzip.accepted?(header("accept-encoding"))` returns whether the client accepts gzip.
- `Road::Gzip.deflate_block(bytes, dict = nil)`, `Road::Gzip.crc32(bytes)`,
  `Road::Gzip.crc32_combine(crc1, crc2, len2)`, and `Road::Gzip.trailer(crc, size)` build spliced gzip
  streams.

## Cached GETs on the event loop

`Road::Server#cached_get` answers a cache hit directly from the event loop without routing it, with or
without a thread pool. **Hits skip routing, filters, and session loading.** Register only public paths or
verify authorization inside the lookup, and keep lookups short — leave disk I/O, rendering, and blocking
work to the regular route.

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

Every matching prefix is tried in registration order with a fresh `Road::Request` and `Road::Response`
(pre-populated with `default_headers`) until one returns `true`. Return `true` only for a complete in-memory
`200` with no cookies, file, stream, events, or upgrade; Road adds the request ID (when enabled) and writes
the reply through the normal socket writer. A miss or raised exception falls through to normal dispatch, so
the regular route must always work on its own.

- Tried only for HTTP/1.1 `GET` and `HEAD` requests with no body, `Connection: close`, `Range`, or `Upgrade`
  header, and skipped when `log_requests`, an `observer`, or a custom `request_ids` generator is enabled.
- If the lookup sets `etag`, `If-None-Match` is answered `304` on the loop; without an `etag`, conditional
  requests fall through so the route decides.
- With `THREADS` above zero, hits answer inline only when the request arrived alone; pipelined requests go
  through normal dispatch so the pipeline stays in order. Without a pool, every hit answers inline.

### Kept pages on the loop

`Road::PageCache#serve_cached` answers a page that `cached_page` kept, so a page hit costs no more than an
asset hit. The lookup must perform the route's access check itself and pass the same `vary:` names, or the
cache key will not match:

```ruby
server.cached_get("/rooms/") do |req, res|
  id = req.path.delete_prefix("/rooms/")
  next false unless id.match?(/\A[0-9]+\z/)

  version = App::DATA.version
  next false unless App.member?(req.cookie("session"), id.to_i, version)

  App.router.page_cache.serve_cached(req, res, vary: App::PAGE_VARY, version: version)
end
```

Pass `version:` whenever the lookup already read it: reading it again means a second locked
`PRAGMA data_version` call, which contends across threads under `road/threads`.

Use this only when access depends solely on the cookie and data covered by the version. Any committed write
empties the cache, so a revoked membership or sign-out takes effect on the next request. Pages that set a
cookie or touch the session (such as a flash) are never kept and therefore never served this way.

## Limits and exceptions

- `etag` raises `ArgumentError` on non-GET/HEAD requests or invalid tag bytes (whitespace, control
  characters, double quotes).
- `page_cache` defaults to `megabytes: 64`, `entries: 4096`; keys over 4,096 bytes and entries over 1 MiB
  (including key, headers, and 1 KiB overhead) are not cached. Oldest entries are dropped first. Forked
  workers start empty. `megabytes: 0` renders every time.
- `page_cache` raises `ArgumentError` if no version block is given or `megabytes:`/`entries:` are out of
  range, and `TypeError` if the version block returns a non-Integer.
- `cached_static` defaults to `megabytes: 32`, `entries: 1024`, max file size 1 MiB. Invalid
  `megabytes:`/`entries:` raise `ArgumentError`.

## Probes

`probes/api/conditional_get.rb`, `probes/api/static_cache.rb`, `probes/api/page_cache.rb`,
`probes/api/page_parts.rb`, `probes/road_sqlite.rb`, `probes/loop_cache.rb`, `probes/concurrency.rb`.

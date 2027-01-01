# Requests and Responses

Read parameters, JSON bodies, headers, cookies, and file uploads from a request, then answer with HTML,
JSON, files, cookies, redirects, or a streaming body.

```ruby
require "road"

class Api < Road
  get "/posts/:id(int)" do |id|
    post = Posts.find(id) or not_found!
    set_header "cache-control", "private, max-age=60"
    json post.to_h
  end

  post "/posts" do
    data = json_body { halt 400, { error: "invalid_json" } }
    title = data["title"].to_s.strip
    halt 422, { error: "title is required" } if title.empty?
    status 201
    { id: Posts.create(title) }
  end
end
```

## Reading the request

### Parameters and bodies

| Helper | Returns |
| --- | --- |
| `params` | Merged `Hash[String, String]`: path captures win over form fields, which win over query fields |
| `query` | Query string fields, parsed on first use (last duplicate wins) |
| `form` | URL-encoded body or multipart text fields, parsed on first use |
| `param_values(name)` | All values for a repeated form or query key such as `"user_ids[]"` |
| `req.path_params`, `req.param(name)` | Path captures only (`{"id" => "42"}` or `"42"`) |
| `body` | Raw request body as a `String` |
| `req.body_path` | Path to the temp file holding a spooled body, or `nil` |
| `json_body`, `json_body { ... }` | `JSON.parse` of the body; malformed JSON halts with `400`, or runs the block (a block that does not halt gives `json_body` its return value) |

### Headers, cookies, and request metadata

| Helper | Returns |
| --- | --- |
| `header(name)`, `req.headers` | Case-insensitive request header (`nil` if absent), or all headers by lowercase name |
| `cookie(name)`, `cookies` | One request cookie, or all cookies parsed on first use |
| `path`, `request_method` | Request path, and HTTP method (after `method_override` if enabled) |
| `host`, `base_url` | `Host` without port (Rack: `SERVER_NAME` fallback); `http://host` or `https://host` honoring `X-Forwarded-Proto` |
| `local_path?(value, max_bytes: 1000)` | `true` for a safe same-site relative path (starts with `/`, not `//`, no backslash or control bytes) |
| `req.route_pattern` | Matched route template as written (`"/posts/:id"`), or `nil` when unmatched; safe for logs and error reports |
| `request_id`, `req.request_id` | Per-request ID when [`request_ids`](routing.md#request-logging-and-request-ids) is enabled, else `nil` |
| `bearer_token` | With `road/jwt`: token after `Bearer ` in `Authorization`, or `nil` |
| `req` | The `Road::Request` object itself (`req.form?`, `req.multipart?`, `req.remote_addr`) |

### Client address

- **`client_ip`** returns the direct socket peer unless that peer is a private or loopback proxy
  (`Road.proxy_address?`), in which case `X-Forwarded-For` (rightmost non-proxy hop) or `X-Real-IP` wins,
  falling back to the peer. It returns `""` when the peer is unknown and never trusts unverified forwarding
  headers. `Road::Server` resolves the peer lazily on first use with no cost for other requests. Behind
  nginx or Caddy, set `X-Forwarded-For` (for example `proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;`)
  or `X-Real-IP` and connect over loopback or private space. A proxy or CDN connecting from a public address
  counts as the visitor itself.
- **`ip`** behaves like Rack's `request.ip`: rightmost non-proxy `X-Forwarded-For` entry (else leftmost),
  else `X-Real-IP`, else Rack's `REMOTE_ADDR` (`nil` natively when no forwarding header is present). Because
  it trusts forwarding headers from any sender, prefer `client_ip` for rate limiting and audit trails.

### Per-request memoization

`memo(:key) { ... }` computes a value once per request and returns it on later calls with the same key —
including `nil` and `false` — without running the block again. Each worker thread keeps its own map, and
every request starts empty, so helpers and filters can share lookups cleanly:

```ruby
def self.current_user
  memo(:user) { Users.find(session["user_id"]) }
end
```

## Typed and nested parameters

### Typed query and form parameters (`road/typed_params`)

Require `road/typed_params` to read integers or booleans from an explicit parameter hash (`req.query`,
`req.form`, or `params`). The reader leaves the hash unchanged.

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
    json({ "duration" => duration, "ranked" => ranked })
  rescue Road::TypedParams::Invalid => error
    status 422
    json({ "invalid_field" => error.field })
  end
end
```

- A missing key returns `default:` (`nil` by default). A present value must be a `String`.
- `integer` accepts ASCII decimal digits with an optional leading sign, in the inclusive range
  −999999999999999999 to 999999999999999999. Leading zeros are allowed. `min:` and `max:` narrow the range
  inclusively.
- `boolean` accepts `"true"`, `"false"`, `"1"`, and `"0"`.
- Invalid values raise `Road::TypedParams::Invalid` (`< ArgumentError`), which exposes the field name via
  `error.field` and omits the raw input from its message.

### Nested bracket fields (`road/nested_params`)

Regular request helpers keep bracketed names flat (`params["players[0][id]"]`). Require `road/nested_params`
and call `Road::NestedParams.parse(encoded)` to parse URL-encoded bracket fields such as
`answer[name]=A&choices[]=red&choices[]=blue` into nested Hashes and Arrays. Malformed keys, conflicting
shapes, nesting deeper than 16 levels (`MAX_DEPTH`), or more than 4,096 fields (`MAX_FIELDS`) raise
`Road::NestedParams::Invalid`.

## File uploads

`upload(name)` returns one file from a `multipart/form-data` body as a `Road::Upload` (or `nil` when absent
or left empty); `uploads` returns all uploaded files as a `Hash`.

A `Road::Upload` has `name`, `filename`, `content_type`, `size`, `path`, `data`, and `save_as(dest)`.

```ruby
post "/photos", max_body: 10 * 1024 * 1024 do
  photo = upload("photo") or halt 422, { error: "photo is required" }
  photo.save_as("uploads/#{photo.filename}")
  status 201
  { saved: photo.filename, bytes: photo.size }
end
```

Big uploads never sit whole in memory: a body over `SPOOL_AT` (1 MiB by default) spools to an owner-only
temporary file as it arrives, the multipart scanner reads it a chunk at a time, and each file part goes to its
own temporary file (`path`). `save_as(dest)` moves (or chunk-copies across filesystems) it with mode `0644`,
and creates missing parent directories.
Unsaved temp files are removed after the response. `data` reads the whole file into memory, so use `path` or
`save_as` for large uploads.

The native server refuses bodies over `MAX_BODY` (64 KiB by default); set `max_body:` on the route or raise
`MAX_BODY` in the environment.

## Writing the response

| Helper | Effect |
| --- | --- |
| `text(s)`, `html(s)` | Sets body with `text/plain` or `text/html; charset=utf-8` |
| `json(value)` | Sends a `String` as-is with `application/json`; encodes a `Hash` or `Array` with `JSON.generate` |
| Return a `Hash` or `Array` | Encoded as JSON when the route, `not_found`, or `error` block wrote no body |
| Return a `String` | **Not sent**, unlike Sinatra and Roda: use `text` or `html`. On CRuby, Road warns once for each such route |
| `status(code)` | Sets the HTTP status code |
| `content_type(type)`, `set_header(name, value)` | Sets response headers (names lowercased; CR or LF raises `ArgumentError`) |
| `halt(status = nil, body = nil)` | Stops the route or filter at once (`after` filters still run); a `Hash` or `Array` body is sent as JSON |
| `redirect(location, status = 302)` | Sets `location` and halts |
| `not_found!` | Halts into the `not_found` handler (`404`) |
| `res` | The `Road::Response` object itself (`res.status`, `res.write`, `res.body=`, `res.file`, `res.send_path`) |

`halt`, `redirect`, and `not_found!` raise `Road::Halt < Exception`, so `rescue => e` in app code does not
swallow them. They cost an exception only on requests that call them.

## Cookies

```ruby
domain = ENV.fetch("SESSION_COOKIE_DOMAIN", "").strip
domain = nil if domain.empty?
set_cookie "session", token, domain: domain, secure: true
set_cookie "callback", state, path: "/auth", secure: true

# On logout
delete_cookie "session", domain: domain, secure: true
```

- `set_cookie(name, value, path: "/", domain: nil, max_age: nil, http_only: true, same_site: "Lax", secure: false)`
  percent-encodes `value` and adds a `set-cookie` line.
- `delete_cookie(name, path: "/", domain: nil, http_only: true, same_site: "Lax", secure: false)` expires the
  cookie with `Max-Age=0`. (Apps that previously sent a past `Expires` date should note this difference.)
- A `nil` `domain` omits the `Domain` attribute and keeps the cookie host-only. To share a cookie across
  subdomains, pass `domain:` explicitly (an optional leading dot is allowed); pass the same `domain:` and
  `path:` when deleting it. Road validates domain syntax before adding the header. Both helpers are also
  available on `res`.

## Files and byte ranges

- **`static(prefix, root, cache_control: "public, max-age=3600")`** serves regular files under `root` at
  `prefix`. Use `"/"` or `""` for the root URL; explicit app routes take precedence. Paths containing `..`,
  `.`, empty segments, backslashes, NUL bytes, or dotfiles answer `404`. `Content-Type` comes from the
  extension (falling back to `application/octet-stream`). Files stream from disk per request; for fingerprinted
  files served from memory, see [`cached_static`](caching.md#static-files-in-memory).
- **`send_file(dir, file, cache_control)`** and **`res.send_path(type, path)`** stream a file from disk
  without reading it whole. Add `set_header "content-disposition", 'attachment; filename="report.csv"'` for
  downloads.
- **Byte ranges:** file responses advertise `Accept-Ranges: bytes` and honour single HTTP byte ranges
  (`bytes=a-b`, `bytes=a-`, `bytes=-n` -> `206` with `Content-Range`, out-of-range -> `416`, malformed or
  multi-range -> `200`), strong `If-Range` against `ETag`, and `HEAD` without a body, streaming only the
  requested slice from disk.
- **Built frontend assets (`road/assets`):** `assets(dir = nil, name: nil, ...)` serves built frontend files
  identically on Rack and natively, with immutable caching on fingerprinted `/assets/*` files, ETag/304
  revalidation on HTML and unhashed files, and optional SPA fallback (`index.html`) that keeps API routes
  separate.

## Streaming responses

`stream(content_type = nil) { |out| ... }` writes chunks as the block produces them with `out << chunk` or
`out.write(chunk)`:

```ruby
get "/export.csv" do
  stream("text/csv; charset=utf-8") do |out|
    out << "id,title\n"
    Posts.each { |post| out << "#{post.id},#{post.title}\n" }
  end
end
```

- Under `Road::Server`, HTTP/1.1 uses chunked transfer encoding and HTTP/1.0 streams until close; under Rack
  it returns an enumerable `StreamBody`. `X-Accel-Buffering: no` is set by default.
- `after` filters and session save run before the first byte is sent; session changes made inside the stream
  block are not saved. `params` and `header` read the request inside the block.
- `HEAD` requests and `304` responses (`etag`) skip the block.
- Errors halfway through log to stderr and close without the final chunk so clients detect truncation.
  Clients that vanish, or take nothing for `WRITE_TIMEOUT` (default 5 s), raise `Road::StreamClosed < Exception`,
  running `ensure` blocks.
- In single-threaded mode, `stream` holds its worker while the block runs. With `road/threads` (`THREADS=N`),
  it runs on a pool thread with per-chunk backpressure. For long-lived push streams that do not hold a worker,
  use [`events`](live-pages.md#server-sent-events).

## Escaping, negotiation, forms, flash, i18n, and views

- **HTML and URL escaping.** `Road.h(value)` escapes `& < > " '` for HTML text and attributes.
  `Road.query_component(value)` percent-encodes one query key or value (space as `%20`, `+` as `%2B`) so
  `params` reads `value.to_s` back. Encode each key and value on its own, then `Road.h` the full URL in an
  attribute:

  ```ruby
  href = "/workshops?q=#{Road.query_component(q)}&page=#{page + 1}"
  %(<a href="#{Road.h(href)}">Next</a>)
  ```

- **Content negotiation (`road/formats`).** `accepts(:html, :json)` parses RFC 9110 `Accept` quality values
  and media-range specificity, adds `Vary: Accept`, and halts with `406 Not Acceptable` when none matches.
- **Flash messages (`road/flash`).** `flash["notice"] = "Saved"` stores one-time messages in the active
  session (cookie or server-side), shown once after a redirect and kept on `5xx` responses (`flash.now`,
  `flash.keep`, `flash.discard`).
- **Form helpers (`road/forms`).** `form_for` and `Road::Form` build escaped labels, inputs, textareas,
  selects, checkboxes, and inline or summary errors, include the CSRF token on non-GET forms when sessions
  are active, keep submitted values after a `422`, and never echo passwords.
- **Translations (`road/i18n`).** `road i18n [--check]` compiles `locales/*.json` into frozen Ruby hashes
  (`locales.rb`). Call `translations Locales, default: "en"` in the app, then `t("cart.items", count: 2)`
  for CLDR plurals (`en`, `ja`, `uk`) and single-pass `%{var}` interpolation. Use `locale` / `locale=` and
  `Road::I18n.from_accept_language` to pick the visitor's language.
- **Precompiled views (`road views`).** `road views` compiles the ERB files in `views/` into `views.rb` with one
  method per template and Rails-style keyword locals (`<%# locals: (post:) %>`). `<%= %>` escapes, `<%== %>`
  is raw, and `<%= yield %>` takes a layout block:
  `html Views.layout(title: title) { Views.show(post: post) }`. A view can pass a block too:
  `<%== Views.card(title: title) do %>…<% end %>`. Haml and Slim files compile with the
  [spin-weave](https://github.com/rubyspins/spin-weave) gem.
- **Signed tokens, JWTs, and User-Agent.** `road/signed` provides purpose-scoped HMAC-SHA256 tokens with
  optional expiry (`Road::Signed#generate` / `verify`). `road/jwt` provides HS256 JWTs (`Road::JWT.encode` /
  `decode`, checking `alg`, signature, `exp`, and `nbf`) and `bearer_token`. `road/user_agent` parses
  browser, version, platform, and OS from a `User-Agent` header (`Road::UserAgent`).

## Limits and exceptions

- `set_header`, `content_type`, `set_cookie`, and `redirect` raise `ArgumentError` if a header name or value
  contains CR or LF. `set_cookie` raises `ArgumentError` on invalid `domain:` syntax.
- `json_body` halts with `400` on malformed JSON unless a block is given.
- `Road::TypedParams` raises `Road::TypedParams::Invalid` on out-of-range or malformed values.
- `Road::NestedParams.parse` raises `Road::NestedParams::Invalid` past 16 nesting levels or 4,096 fields, or
  on malformed or conflicting keys.
- `stream` raises `Road::StreamClosed` (`< Exception`) if the client disconnects or stalls past
  `WRITE_TIMEOUT`.
- `accepts` halts with `406 Not Acceptable` when no offered format matches `Accept`.

## Probes

`probes/api/request.rb`, `probes/api/json_body.rb`, `probes/api/returns.rb`, `probes/api/client.rb`,
`probes/api/web_helpers.rb`, `probes/api/route_pattern.rb`, `probes/api/memo.rb`, `probes/isolation.rb`,
`probes/api/typed_params.rb`, `probes/nested_params.rb`, `probes/api/multipart.rb`, `probes/server/check.rb`,
`probes/api/cookie_domain.rb`, `probes/api/static.rb`, `probes/api/byte_ranges.rb`,
`probes/rack/byte_ranges.rb`, `probes/api/assets.rb`, `probes/rack/assets.rb`, `probes/streaming.rb`,
`probes/rack/streaming.rb`, `probes/api/formats.rb`, `probes/api/flash.rb`, `probes/api/forms.rb`,
`probes/api/i18n.rb`, `probes/tools/i18n_command.rb`, `probes/views/probe.rb`, `probes/api/jwt.rb`,
`probes/api/bearer_token.rb`, `bin/membench`.

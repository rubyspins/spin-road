# Coming from Sinatra or Roda

If you know Sinatra or Roda, you can already read a Road app. Road keeps their feel — route blocks, `on`
scopes, `params`, `halt`, and returning a `Hash` for JSON — while leaving out the runtime metaprogramming
that Spinel cannot compile.

```ruby
require "road"

module AuthHelpers
  def current_user
    memo(:user) { Users.find(session["user_id"]) }
  end
end

class App < Road
  extend AuthHelpers

  on "/posts" do
    get ":id(int)" do |id|
      post = Posts.find(id) or not_found!
      { id: post.id, title: post.title }
    end
  end
end
```

## What works the same

### Routing

| Sinatra / Roda | Road | Where to read more |
| --- | --- | --- |
| `get "/x" do` / `r.get "x" do` | `get`, `post`, `put`, `patch`, `update`, `delete`, `options`, `head` | [Routing](routing.md#verbs-and-path-patterns) |
| `:id`, `Integer` matcher | `:id` (`String`), `:id(int)` (`Integer`, 1–18 digits) | [Routing](routing.md#verbs-and-path-patterns) |
| `*` / `r.remaining_path` | Trailing `*rest` | [Routing](routing.md#verbs-and-path-patterns) |
| `r.on` / `r.is` | `on "/prefix"` (resolved at boot into the segment tree) | [Routing](routing.md#grouping-with-on-and-mount) |
| `use` / `map` / `r.run App` | `mount "/prefix", OtherApp` | [Routing](routing.md#grouping-with-on-and-mount) |
| Optional segments, `.:format` | `require "road/optional_routes"` | [Routing](routing.md#optional-segments-and-named-routes) |
| Roda `path` plugin | `as: :name` + `road paths` (`road/paths`) | [Routing](routing.md#optional-segments-and-named-routes) |
| `HEAD` from `GET`, `404` / `405` + `Allow` | Built in | [Routing](routing.md#verbs-and-path-patterns) |

### Requests, responses, hooks, and caching

| Sinatra / Roda | Road | Where to read more |
| --- | --- | --- |
| `params`, `request.body`, `json_parser` | `params`, `query`, `form`, `body`, `json_body` | [Requests and responses](requests-and-responses.md#reading-the-request) |
| Return a `String` | `text(string)` or `html(string)`: a returned `String` is not sent | [Requests and responses](requests-and-responses.md#writing-the-response) |
| `json` plugin / `sinatra-contrib` | `json(value)`, or return a `Hash`/`Array` from a block | [Requests and responses](requests-and-responses.md#writing-the-response) |
| `throw :halt` / `r.halt` | `halt`, `redirect`, `not_found!` (`Road::Halt < Exception`) | [Requests and responses](requests-and-responses.md#writing-the-response) |
| `request.cookies`, `set_cookie` | `cookie`, `cookies`, `set_cookie`, `delete_cookie` | [Requests and responses](requests-and-responses.md#cookies) |
| Multipart uploads, `send_file` | `upload`, `uploads`, `send_file`, `res.send_path` (with byte ranges) | [Requests and responses](requests-and-responses.md#file-uploads) |
| `provides` / `type_routing` | `accepts(:html, :json)` (`road/formats`) | [Requests and responses](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |
| `before` / `after` / middleware hooks | `before`, `after`, `around` | [Routing](routing.md#filters) |
| `not_found`, `error_handler` | `not_found { }`, `error { \|e\| }` | [Routing](routing.md#missing-pages-and-errors) |
| `default_headers`, `Rack::CommonLogger`, `rack-cors` | `default_headers`, `content_security_policy`, `log_requests`, `request_ids`, `cors`, `rate_limit` | [Routing](routing.md#request-policies) |
| `caching` plugin / ETags | `etag` (`road/conditional_get`), `page_cache` (`road/page_cache`), `cached_static` (`road/static_cache`) | [Caching](caching.md) |

### Sessions, views, and live features

| Sinatra / Roda | Road | Where to read more |
| --- | --- | --- |
| `enable :sessions` / `sessions` | `sessions` (`road/session`), `server_sessions` (`road/server_sessions`, `road/sqlite_sessions`) | [Sessions](sessions.md) |
| `rack-protection` / `route_csrf` | `csrf_protection`, `same_origin_writes` | [Sessions](sessions.md#forms-from-other-sites) |
| `jwt` gem | `Road::JWT` (`road/jwt`), `bearer_token` | [Requests and responses](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |
| `sinatra-flash`, `forme`, `h` plugin | `road/flash`, `road/forms`, `road/i18n`, `Road.h`, `Road.query_component` | [Requests and responses](requests-and-responses.md#escaping-negotiation-forms-flash-i18n-and-views) |
| `public` plugin | `static`, `cached_static`, `assets` (`road/assets`) | [Requests and responses](requests-and-responses.md#files-and-byte-ranges) |
| `stream`, WebSockets, background jobs | `stream`, `events`, `websocket`, `cable`, `Server#every`, `Road::Worker` | [Live pages](live-pages.md), [Workers and commands](workers-and-commands.md) |
| `sinatra-reloader` / `rerun` | `road server` / `road spin-up` | [The road command](road-cli.md#road-server) |

## What is different by design

Road omits features that rely on runtime code generation or `binding`, so the same source compiles natively:

| Sinatra / Roda habit | Why Road skips it | What to use in Road |
| --- | --- | --- |
| `helpers do ... end` (`instance_exec` / `class_eval`) | Spinel cannot compile stored `instance_exec` blocks or runtime `define_method` | Write plain `def` methods in a module and `extend Helpers` in the app class |
| `set :x, 1`, `settings.x`, `opts` | Accessors would be defined at runtime | Plain Ruby constants and `ENV` |
| `configure :production` | Runtime environment blocks | Plain `if ENV["APP_ENV"] == ...` in Ruby |
| `plugin :x` (runtime `extend`) | Dynamic module loading | Explicit `require "road/..."` files |
| Tilt / ERB `result(binding)` | Spinel has no `binding` | `road views` compiles ERB ahead of time into `views.rb` with layouts (`<%= yield %>`), and Haml and Slim with the spin-weave gem |
| Regexp routes and `pass` | Keeps the router a precomputed segment tree | Match a trailing `*rest` and parse inside the route |
| Code between Roda `r.on` branches | `on` is resolved at boot, not per request | `before "/posts/:id"` filters or per-request `memo(:post) { ... }` helpers |
| Per-class `error MyError` | One error handler keeps dispatch simple | `case e` inside `error { \|e\| ... }` |
| Nested `params["a"]["b"]` by default | Keeps `params` a flat `Hash[String, String]` | `Road::NestedParams.parse` (`road/nested_params`) and `Road::TypedParams` (`road/typed_params`) |
| `Rack::Builder` / `use` middleware | The native binary runs without `config.ru` | `around`, `before`, `after`, and Road's built-ins (below) |

### Performance note

The segment tree handles all matching; `on` and `mount` only change which patterns are added at boot. Per
request, Road's routing adds two context writes and one empty-array check each for `before` and `after`
filters. [Benchmarks](benchmarks.md) measures Road next to Rails, Sinatra, Hanami, and Roda.

## Rack middleware

`config.ru` can wrap a Road app in Rack middleware (`use Rack::Attack`), and on CRuby that works. The native
binary serves the Road app directly without `config.ru`, so Rack middleware does not run there. Behaviour
that must hold on both runtimes belongs inside Road.

`road build` and `road-build` therefore refuse to build when `config.ru` adds Rack middleware, before
compiling anything:

```
road-build: config.ru:3: adds Rack middleware Rack::Attack
road-build: The native binary serves the Road app without config.ru, so Rack middleware does not run there: ...
road-build: Move what both runtimes need into Road (around, before and after filters, csrf_protection, cors) ...
```

They check the `config.ru` beside the entry file and the one at the project root (the nearest directory with
a `Gemfile`), parsing it with Prism without ever running it. They detect direct `use` calls (with
parentheses, across lines, inside `if`, or on explicit builders) and `send`/`public_send`/`__send__` with
`:use` or `"use"`. They also refuse what they cannot verify: a `config.ru` that does not parse, a `use`
whose class is computed, or `eval`/`instance_eval`/`class_eval`/`module_eval`. Arguments are never printed.
They cannot see middleware added by another file that `config.ru` loads.

Pass `--allow-rack-middleware` to build anyway for that run (findings are still printed). `road doctor`
warns without failing.

### Where each kind belongs

| What the middleware does | Where it goes |
| --- | --- |
| Checks or changes something before the route (auth, header check, redirect) | `before` |
| Adds headers to every response | `after` or `default_headers` |
| Runs around the route, decides whether it runs, times it, or modifies its response | `around` |
| CORS, CSRF, sessions | Road's `cors`, `csrf_protection`, `sessions` / `server_sessions` |
| Development tools (`Rack::Lint`, a profiler, `better_errors`) | Keep in a CRuby-only `config.ru` and build natively with `--allow-rack-middleware` |
| TLS, compression, cross-process rate limits, IP allow lists | The reverse proxy in front (nginx, Caddy, load balancer) so they hold across all processes |

A shared request policy moved from `config.ru` into `around`:

```ruby
# config.ru (CRuby only)
use ApiKeyCheck      # 401 unless X-Api-Key matches
use RequestSource    # adds x-request-source to every response
run App
```

```ruby
# app.rb (both runtimes)
class App < Road
  around "/api" do |req, rest|
    halt 401, { error: "unauthorized" } unless req.header("x-api-key") == ENV.fetch("API_KEY")
    res = rest.call
    res["x-request-source"] = "road"
    res
  end
end
```

## Probes

`probes/rack/middleware_warning.rb`, `probes/api/around.rb`, `probes/around_http.rb`,
`probes/rack/around_threads.rb`.

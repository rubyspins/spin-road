# Sessions

HTTP has no memory. Each request arrives as if it were the first, so an app that wants to remember a visitor needs a
session: a small Hash that comes back with that visitor's next request.

```ruby
session["theme"] = "dark"   # on one request
session["theme"]            # "dark" on the next
```

Keys and values are Strings, so store `id.to_s`: saving anything else raises, and the visitor gets a 500. Set a value to
`nil` to remove it.

Road can keep that Hash in two places. **In a signed cookie**, it needs no database: the browser carries the data, and the
signature shows if anyone changed it. **On the server**, the cookie holds only a random identifier, and you can end a
session whenever you want.

Choose server-side sessions when people sign in, because only those can sign someone out everywhere. If you use
[`road generate authentication`](authentication.md), that is already done for you. Your code uses the same `session` either
way.

| | Signed cookies (default) | Server-side |
|---|---|---|
| Require | `road/session` | `road/server_sessions`, plus a backend such as `road/sqlite_sessions` |
| Setup | `sessions secret: …` | `server_sessions backend, …` |
| Where the data is | in the cookie, signed (readable by the user) | in the backend; the cookie holds a random identifier |
| Size | about 4 KB | 64 KiB of JSON |
| Log out one session | clear the browser cookie (copies keep their original validity) | `logout_session`: gone on the server |
| Log out every device | rotate the secret (logs out everyone) | `revoke_sessions(account)` |
| Database | none | one indexed read per request that uses the session |

## Signed cookie lifetime

How long should Road remember someone? By default, it sends a cookie when the session changes. `max_age:` sets how many
seconds the browser keeps it after each write. Without `max_age:`, it is a browser
session cookie. The old cookie format has no server-side expiry.

To keep active sessions signed in, set `renew:` to a positive number of seconds less
than `max_age:`.

```ruby
require "road/session"

class App < Road
  sessions secret: ENV.fetch("SESSION_SECRET"), secure: true,
           max_age: 30 * 86_400, renew: 86_400
end
```

In this example Road reissues a nonempty session when a request uses a cookie
issued at least one day earlier. Session changes still write immediately, clearing the
session deletes the cookie, and 5xx responses skip saving. Road marks responses that
issue a timed cookie `Cache-Control: private, no-store`. The renewal interval applies
to the cookie each request presents. If overlapping requests present the same cookie
when renewal is due, both can issue a replacement.

Each new cookie carries a signed expiry 30 days after it was written. At that
deadline Road reads that copy as an empty session. Regular use can extend the
session indefinitely. Logging out clears the browser's copy. Other copies can
still be used and renewed until their own expiry. Use server-side sessions when
logout must revoke a session or when you need a fixed lifetime.

Existing signed cookies have no timestamp. Road accepts them and upgrades each
nonempty session the next time a request uses it and saves successfully. Set
`legacy_cutoff:` to a Unix timestamp in seconds to retire old-format cookies without
rotating the signing secret. Starting at that timestamp, an untimed cookie loads as
an empty session. Use `legacy_cutoff: 0` to reject all untimed cookies immediately.
Timed cookies keep their own expiry. The cutoff requires `renew:` and defaults to
`nil`, which accepts old-format cookies while the signing secret is trusted.

During a rolling upgrade, update all instances before enabling renewal, since older
Road versions cannot read the timed format.

Tests can pass `clock: Road::ManualClock.new(epoch_seconds)` and call
`clock.advance(seconds)` between requests.

## Forms from other sites

Another site can post a form to yours, and the browser may send your cookies with it. Two
checks refuse such writes (POST, PUT, PATCH and DELETE):

```ruby
class App < Road
  sessions secret: ENV.fetch("SESSION_SECRET")
  same_origin_writes
  csrf_protection
end
```

| | `same_origin_writes` | `csrf_protection` |
|---|---|---|
| Asks | which site the browser says the request came from | whether it carries this session's token |
| Needs | nothing: no session, no form field | a session, and `csrf_tag` in each form or an `X-CSRF-Token` header |
| Refuses with | 422 `{"error":"cross_site"}` | 403 `Invalid CSRF token` |
| Lets through | your other subdomains (unless `subdomains: false`), and requests with neither header, such as `curl` | only requests with the token |

An app with sessions should use both, as Rails does by default. Rails also refuses forms from
your other subdomains: `same_origin_writes subdomains: false` does the same.

`same_origin_writes` alone suits an app with no forms to put a token in, such as a JSON API called
by its own pages. It does not sign anyone in: check that separately.

It reads `Sec-Fetch-Site` and allows `same-origin` and, unless `subdomains: false`, `same-site`. Browsers leave that header out
on plain HTTP, except on localhost, and old ones never send it. Then `Origin` must equal the app's own
address (`base_url`), so a proxy that ends HTTPS must pass on `Host` and set
`X-Forwarded-Proto: https`, or those browsers get a 422. Probe: `probes/api/web_helpers.rb`.

## Server-side sessions

```ruby
require "road/server_sessions"
require "road/sqlite_sessions"

SESSIONS = Road::SQLiteSessions.new(ENV.fetch("SESSIONS_DB", "db/sessions.sqlite3"))
# or resolve the path when a process first opens it, after tests or config have run:
SESSIONS = Road::SQLiteSessions.new { App.database_path }

class App < Road
  STORE = server_sessions SESSIONS, max_age: 14 * 24 * 3600, secure: true
  csrf_protection

  post "/login" do
    account = Accounts.authenticate(params["email"], params["password"]) # the app decides
    halt 401, "Wrong email or password" unless account
    login_session(account.id.to_s)
    redirect "/"
  end

  post "/logout" do
    logout_session
    redirect "/"
  end

  post "/password" do
    Accounts.change_password(session_account, params["password"])
    revoke_sessions(session_account) # every device, this one included
    redirect "/login"
  end
end
```

Create the table once with `SESSIONS.install`, for example in the app's `migrate`
command. `install` runs `CREATE TABLE IF NOT EXISTS road_sessions …` with an index on
the account and one on the expiry time. The table can live in the app's own database
file or in a file of its own.

Expired sessions are cleaned up on their own: every `sweep_every`-th new session (100
by default) also deletes up to that many expired ones. Pass `sweep_every: 0` to turn this
off and run `App::STORE.expire(1000)` from a job instead (`server_sessions` returns the
store). Expired sessions already read as empty; cleaning up only reclaims the space.

A signed-out visitor who has nothing in the session but its CSRF token gets no row.
This covers any page that renders `csrf_tag`, such as a login form. The token travels
in a cookie of its own, `<cookie>.csrf` (HttpOnly, with the same Path, Domain, Secure
and Max-Age), and is checked against the form field or `X-CSRF-Token` header as usual.
The first change beyond the token, or a login, creates the stored session and deletes
that cookie. Logging out deletes it too. Anonymous traffic therefore cannot grow the
table, at the cost of one more cookie for signed-out visitors. Probe:
`probes/api/server_sessions.rb`.

### Rules

- **Identifiers.** Each is 32 random bytes, base64url-encoded into 43 characters. The
  backend stores the SHA-256 of the identifier, never the identifier itself.
- **Creation.** A session is stored the first time it changes. A request that only reads,
  or never touches the session, creates nothing.
- **Expiry.** It is absolute: `max_age` seconds after creation or the last
  `login_session`. The cookie's `Max-Age` is the same. The clock can be injected
  (`clock: Road::ManualClock.new(t)`) for tests.
- **Login.** `login_session(account)` deletes the old identifier and issues a new one with
  the same data and the account. It also drops the CSRF token, so a token planted before
  login is useless afterwards. `session_account` returns that account, or `""` when the
  session has not been logged in. What an account is (a user id, an email) is the app's
  choice.
- **Logout.** `logout_session`, or `session.clear`, deletes the session on the server and
  deletes the cookie with the same `path` and `domain` used to set it.
- **Revoking.** `revoke_sessions(account)` deletes every session of the account and
  returns how many. Revoking does not need a request: `SESSIONS.session_revoke(account)`
  works from a console or a job.
- **Stale saves.** A request that loaded a session which another request then logged
  out, revoked or rotated saves nothing and sends no cookie. The save is an `UPDATE`
  that matches no row, so a revoked session stays revoked, and the browser keeps
  whatever cookie the other request gave it.
- **Failures.** When the backend raises (`Spinoff::SQLiteError`, including
  `DatabaseBusy` past the busy timeout), the request answers 500 through the app's
  `error` handler. Road never falls back to an empty session or a signed cookie, so a
  broken store cannot log users in as nobody or skip a revocation.

### Database cost (SQLite, per request)

Measured by `probes/api/server_sessions.rb`, counting this process's statements:

| Request | Statements |
|---|---:|
| does not touch `session` | 0 |
| reads the session | 1 (`SELECT … WHERE id_digest = ? AND expires_at > ?`) |
| changes it | 2 (that `SELECT` plus an `UPDATE`) |
| first change of a new visitor | 1 (`INSERT`) |
| `login_session` | 3 (`SELECT`, `DELETE`, `INSERT`) |

Each worker opens its own connection on first use (WAL, `synchronous=NORMAL`,
`busy_timeout` 2000 ms by default), and a forked child opens a new one.

### Other backends

A backend is any object with these six methods. Each takes the identifier's SHA-256 hex
digest and Integer seconds:

- `session_read(digest, now)` returns a `Road::SessionRecord` or nil.
- `session_create(digest, account, data, expires_at, now)`
- `session_update(digest, data, now)` returns true, or false when no live session is
  there.
- `session_delete(digest)`
- `session_revoke(account)` returns the number of sessions removed.
- `session_expire(now, limit)` returns the number of sessions removed.

`Road::MemorySessions` keeps sessions in one process's memory, which suits tests and a
single-worker app.

## Moving from signed cookies

Server sessions use a new cookie name (`road.sid`). Old signed cookies are therefore
ignored and cannot be confused with session identifiers. To remove them from browsers,
name the old cookie in `retire:`:

```ruby
class App < Road
  server_sessions SESSIONS, retire: "road.session" # was: sessions secret: ENV["SESSION_SECRET"]
end
```

When a request carrying the old cookie touches the session, Road deletes that cookie.
Users are logged out once, by design: carrying a signed session over would trust data
the new store never issued. If you must keep them logged in, read the old cookie in a
`before` filter with `Road::SignedCookies#decode` and the old secret, then call
`login_session` for the account it names. Do that only while the old secret is still
trusted.

## Custom stores

Subclass `Road::SessionStore` and implement `load_session(ctx)` and `save_session(ctx)`.
Don't name them `load` and `save`: Spinel can mix up `load` with
`OpenSSL::X509::Certificate.load` and refuse to compile the app.

## Passwords

[`road generate authentication`](authentication.md) writes accounts and sign-in for you. To write your own,
`road/password` hashes passwords the same way on both runtimes:

```ruby
require "road/password"

stored = Road::Password.digest(password)          # sign-up: keep this string
if Road::Password.verify(password, stored)        # login
  stored = Road::Password.digest(password) if Road::Password.needs_rehash?(stored)
  login_session(account)
end
Road::Password.refuse(password)                   # no such account: false, after the same work
```

PBKDF2-HMAC-SHA256, 600,000 iterations (OWASP's figure for this algorithm), a random salt
per password, and a string that names its scheme and cost: `needs_rehash?` is true for
older costs and other schemes, so an app can raise the cost and upgrade each record at
its next successful login. For accounts from a Rails app, `road/bcrypt`
[checks their digests too](authentication.md#coming-from-rails). An app with its own older format verifies that itself, only
when `Road::Password.parse(stored)` is nil, and then stores `digest(password)`. Measured
on an M1 Max, one verify costs about 69 ms on CRuby and 146 ms natively, per login.

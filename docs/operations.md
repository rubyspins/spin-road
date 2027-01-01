# Running Road::Server: start, stop, restart

What the server promises when it starts, when it is told to stop, and when one of its
processes dies. `probes/lifecycle/check.rb` checks every promise below against a real
server on loopback, on CRuby and on the native build. The two outputs must match.

## Processes

`WORKERS=1` with no jobs is one process: it listens and serves. With `WORKERS` above 1,
or with any `every` job, a parent process listens, forks the workers and one jobs
process, and supervises them. The parent serves nothing.

### On CRuby

`Road::Server.from_env(App.handler).run` serves on CRuby too. Add `gem "nio4r"` for an app that keeps many
connections open: the server then waits with epoll or kqueue, whose cost doesn't grow with idle connections.
Without the gem it uses `IO.select`, which looks at every connection each time. Puma already brings nio4r.
`ROAD_TRANSPORT=select` keeps `IO.select` anyway.

### Open files

Every connection takes an open file. When a worker has none left, its connections keep working, new ones wait
until others close (macOS drops them instead), and the log says so once. Raise the limit where you expect many connections: `ulimit -n`, or
`LimitNOFILE=` under systemd.

## Ready

The listening socket is open before the `listening on HOST:PORT workers=N` line is
printed and before any worker is forked. From then on, connections queue in the kernel's
backlog, so a client never sees a refused connection during start-up. If a proxy or load
balancer checks health, give the app a cheap route of its own (`get "/up" { { ok: true } }`),
and keep work such as migrations out of it. Migrations run before the server starts
(`app migrate` as systemd's `ExecStartPre`; see [deploy-many-apps.md](deploy-many-apps.md)).

## Stopping: SIGTERM

SIGTERM starts a graceful stop with a deadline of `SHUTDOWN_TIMEOUT` seconds (default 5).
Each worker does the following:

1. It stops accepting. The worker closes its copy of the listener, and the parent closes
   its own, so new connections are refused once every worker has closed. A replacement
   process can bind the port again immediately.
2. It closes what is idle: keep-alive connections with no request under way.
3. It closes WebSockets and SSE streams. Each WebSocket gets a close frame with code 1001
   (going away) and runs `closed`; each SSE stream gets its final chunk on HTTP/1.1 and runs
   `on_close`.
4. It finishes what is under way, until the deadline:
   - A request whose handler is running gets its whole response.
   - A request still arriving, including a large upload, is answered if the rest arrives
     before the deadline.
   - A file response or `stream` response being sent finishes if it completes before the
     deadline; otherwise it stops without the final chunk and runs its `ensure` block.
     With `road/threads`, the worker waits up to half a second past the deadline for it.

   A connection closes after its last response, even if it asked for keep-alive.
5. It exits 0 when nothing is left, or at the deadline. Whatever is left at the deadline
   is cancelled:
   - An upload that has not fully arrived never reaches the app. Its temporary file is
     removed, and its client gets no response.
   - A download whose client stopped reading is cut. The client receives fewer bytes than
     the `Content-Length` header announced, so an HTTP client reports an error instead
     of saving a short file.

The jobs process lets a job that is already running finish, and starts no other.

The parent passes SIGTERM to its workers and the jobs process and waits for them. A
process still running one second after the deadline is killed with SIGKILL, and the
parent logs `process PID still running ... killing it` to stderr. The parent then
exits 0. Repeated SIGTERMs change nothing. This matters because systemd's default
`KillMode=control-group` sends SIGTERM to every process of the unit, and the parent
passes on another.

### Measured stop times

The probe sets `SHUTDOWN_TIMEOUT=2`. Times run from the first SIGTERM to the parent's exit
and are the same on CRuby and native within a few hundredths of a second (December 2026,
Spinel 2cee0d01). Linux amd64 ran emulated in Docker on the same Mac.

| What was open at SIGTERM | macOS arm64 | Linux amd64 |
| --- | --- | --- |
| Idle keep-alive connection, 1 / 2 workers | 0.01 s / 0.04 s | 0.01 s / 0.03 s |
| Handler sleeping 0.8 s (response delivered) | 0.78–0.79 s | 0.80–0.83 s |
| SIGTERM to every process at once, handler sleeping 0.8 s | 0.8 s, response delivered | 0.8 s, response delivered |
| Upload stalled halfway (cancelled, temporary file removed) | 2.05 s | 2.03–2.06 s |
| Download, client stopped reading, 2 workers | 3.0 s (deadline plus the parent's second) | 2.03 s |
| Download, client stopped reading, 1 worker | 5.0 s (the write's stall limit) | 2.02 s |
| WebSocket open (1001 sent) | 0.01–0.04 s | 0.01–0.03 s |
| Job running 0.9 s (the job finishes) | 0.87 s | 0.93 s |
| Worker killed: replacement serving | 1.03–1.07 s | 1.01–1.02 s |

Over four start/stop cycles, the process and descriptor counts were the same every
time, and no temporary file was left.

### Limits

- The app's code is not interrupted. A handler that runs past the deadline finishes in a
  single-process server. In a multi-process server, the parent kills it one second
  after the deadline, and its client gets no response.
- Writes are non-blocking: unsent bytes and streaming files stay queued per connection
  until the socket is writable, so a client that stops reading never delays other clients.
  A connection that makes no write progress for 5 s (`WRITE_STALL`) is closed; during a
  graceful stop it is cut at `SHUTDOWN_TIMEOUT` (even with one worker).
- SIGKILL of a single-process server, an out-of-memory kill of it, or a power cut skips all of this. The next start finds
  the database as SQLite left it (committed or rolled back, never half written) and
  stale upload files in `TMPDIR`. Point `TMPDIR` at a directory that is emptied on boot,
  such as systemd's `PrivateTmp=yes`.

## Deadlines for the service manager

Give the service manager more time than the server needs: `SHUTDOWN_TIMEOUT` plus a
couple of seconds.

- **systemd:** `TimeoutStopSec` defaults to 90 s, which is enough. `KillMode=mixed` sends
  SIGTERM to the parent only and SIGKILL to the whole unit at the timeout. The default
  `KillMode=control-group` also works, because repeated SIGTERMs are ignored.
- **docker / podman:** `stop` sends SIGTERM to PID 1 and SIGKILL after 10 s (`-t` changes
  this). Keep `SHUTDOWN_TIMEOUT` under it, or raise `-t`. Run the binary as PID 1 or
  under an init that forwards signals (`--init`).

## Restart and deploy

`systemctl restart` stops the old process and then starts the new one. Requests that
arrive between the two are refused, and nginx answers them with 502. Road does not hand
its listening socket to a new process. If those 502s matter, run two units of the app on
two ports in one nginx `upstream` block and restart them one at a time. nginx then
retries refused idempotent requests on the other unit (`proxy_next_upstream error`, the
default). Both units must share the database safely and must not both run the same jobs.

## A process that dies

If a worker exits on its own (a crash, an out-of-memory kill), the parent logs
`worker PID exited ...` and starts another after one second. The pause stops a worker
that crashes at start-up from spinning the parent. In the meantime, the other workers
keep serving. The killed worker's in-flight request is lost: its client sees the
connection close with no response.

If the jobs process dies, the parent starts another, also after one second.

If the parent itself dies without stopping its children (SIGKILL, an out-of-memory
kill), each worker notices within a second that its parent has changed, and the jobs
process within 50 ms. Each then stops as it would at SIGTERM, within the same deadline.
Without this, orphaned workers kept serving on the port, and a restarted server shared
the port with them. The probe kills the parent of two workers and a jobs process: all
three are gone, and the port is released, after 0.96 s on CRuby and native.

## Serving concurrent slow requests (`road/threads`)

By default each `Road::Server` worker runs one request at a time on Spinel's
single-threaded runtime (fastest throughput and lowest memory). When routes wait on
slow queries, external HTTP calls or password hashes, opt in to a per-worker thread pool:

```ruby
require "road"
require "road/server"
require "road/threads"

Road::Server.from_env(App.handler).run   # THREADS=8 QUEUE_LIMIT=256
```

- **Why opt in:** even with `WORKERS=16`, a single 1 s route stalls keep-alive
  connections pinned to the same worker (~920 ms p99). With `WORKERS=1 THREADS=8`,
  1 or 7 concurrent 1 s requests keep another route's p99 within 3% of baseline
  (0.21–0.22 ms), while apps without `require "road/threads"` keep the single-threaded
  runtime (linking Spinel's threaded archive costs 5–9% on `probes/bench/run`).
- **Queue and ordering:** the event loop keeps all sockets and hands complete requests to
  the pool, returning responses over a wake-up pipe. Pipelined requests on one connection
  stay strictly ordered. When active plus queued requests reach `THREADS + QUEUE_LIMIT`
  (default `max(THREADS * 32, 256)`), requests needing a pool slot answer `503 Service Unavailable`.
  [Explicit cached GET hits](caching.md#cached-gets-on-the-event-loop) can still run on
  the loop. They skip filters, so verify access in the lookup itself.
  Setting `THREADS > 0` without `require "road/threads"` fails at boot.
- **WebSockets stay on the event loop:** `received`, `closed` and `every` callbacks run
  there, not in the pool, so a slow one stops every connection of that worker.
- **Isolation and SQLite:** each thread gets its own `Road::Context` (params, cookies,
  sessions, observers) and its own `Road::SQLiteSessions` connection. App code using
  `Road::SQLite` directly can use `Road::SQLitePool.new(path) { |db| ... }` to keep one
  connection per process and per thread (or key `Spinoff::Database` connections by
  `Road.thread_id`), because a Spinoff connection belongs to one thread.

## Jobs: once per scheduler, at least once in practice

`every` runs in exactly one jobs process, however many workers there are; the probe
checks this with three workers. It does not run a job exactly once:

- A job that is killed (by the deadline, a crash or a restart) runs again from the start
  at its next interval, in a new process.
- A deploy runs the old and the new jobs process one after the other, never at the same
  time. A job that runs every N seconds can still run twice within N across a restart,
  because the new process starts its own clock.
- Two servers (two hosts, or a staging copy pointed at the same database) run their jobs
  twice.

So write jobs to be idempotent. Each run should do "whatever is still due" (select the
rows not yet done and mark them inside one transaction), not "the next N", and should
tolerate finding the work already done.

For work a request owes after it commits (a confirmation mail, a webhook), record it in
the request's own transaction and deliver it from a separate `Road::Worker` process:
[examples/outbox](../examples/outbox/README.md) is a complete, tested recipe with leases,
retries, a terminal failure, crash recovery and an idempotency key for the receiver.

## Streaming (`stream`) and Server-Sent Events (`events`)

- **`stream` holds its worker** for as long as the producing block runs in single-threaded
  mode (size `WORKERS` for the expected number of concurrent exports, or opt in to
  `road/threads` with `THREADS=N` so `stream` runs on a pool thread with per-chunk
  backpressure while other requests keep serving). Writes stall at most `WRITE_TIMEOUT`
  seconds (default 5) before stopping the block via `Road::StreamClosed` (which runs
  `ensure` blocks) and closing the socket.
- **`events` does not hold the worker.** Open SSE connections live on the worker's event
  loop beside WebSockets, deliver `Road.broadcast` across workers and the jobs process, and
  run `every` ticks. `IDLE_TIMEOUT` does not close them; instead Road sends a `: keep-alive`
  comment every `keep_alive:` seconds (default 15) to keep proxies alive and detect vanished
  clients.
- **Headers go out first.** `after` filters and `save_session` run before the first byte.
  An error halfway through a stream or event callback logs to stderr and closes the socket
  without the final `0\r\n\r\n` chunk so HTTP/1.1 clients detect the truncation.

### nginx buffering

nginx buffers upstream responses by default, which delays SSE events and spools large
`stream` exports to disk. Road sets `X-Accel-Buffering: no` by default on both `stream`
and `events` (overridable via `set_header`), which nginx honours per response. For SSE and
streaming locations, also keep HTTP/1.1 upstream connections without `Connection: close`
and set `proxy_read_timeout` above your `keep_alive:` interval:

```nginx
location /events {
  proxy_pass http://127.0.0.1:4592;
  proxy_http_version 1.1;
  proxy_set_header Connection "";
  proxy_buffering off;
  proxy_cache off;
  proxy_read_timeout 3600s;
}
```

## Password hashing: Argon2id memory and availability

`Road::Password` defaults to PBKDF2-HMAC-SHA256 (`600,000` iterations) and offers opt-in
Argon2id (`Road::Password.use(:argon2id)`, OWASP `m=19456` KiB / 19 MiB, `t=2`, `p=1`):

- **Availability:** Argon2id delegates to OpenSSL 3.2+ (`EVP_KDF_fetch("ARGON2ID")`) with
  no compiler pin change. Debian 13 (OpenSSL 3.5) and macOS Homebrew `openssl@3` (3.6+)
  support it natively and on CRuby (via `fiddle`: add `gem "fiddle"` to the Gemfile on Ruby 4.0, which no longer ships it by default); Ubuntu 24.04 (OpenSSL 3.0) and LibreSSL
  do not (CRuby can still add `gem "argon2"`). Apps build on older OpenSSL and PBKDF2
  keeps working; calling `Road::Password.use(:argon2id)` on an unsupported host fails at
  boot with `Road::Password::UnsupportedError` instead of downgrading.
- **Memory limit:** Each OWASP Argon2id hash allocates 19 MiB in addition to the worker's
  base RSS. `Road::Password` bounds concurrent derivations per process via a semaphore
  (`max_concurrent: 2` by default, configurable in `use(:argon2id, max_concurrent: N)`).
  Size container RAM for `WORKERS × (base RSS + max_concurrent × memory)`.
- **Measured (Apple M1 Max, macOS, OpenSSL 3.6.5 native / 4.1.1 CRuby):**
  - Single OWASP Argon2id verify (`m=19456, t=2, p=1`): **23.0 ms** native (26.6 MB peak
    RSS) / **21.8 ms** CRuby, vs **71.4 ms** native / **68.1 ms** CRuby for PBKDF2 600k.
  - 8 concurrent native threads (`road/threads`): **65.4 MB** peak RSS (91.3 ms total)
    with default `max_concurrent: 2`, vs **177.3 MB** peak RSS uncapped (`max_concurrent: 8`).
- **Measured (Linux Debian 13, 2 vCPU container, OpenSSL 3.5.9, CRuby 4.0.10):**
  - Single OWASP Argon2id verify (`m=19456, t=2, p=1`): **39.8 ms** (25.1/s, 42.1 MB
    VmHWM), vs **131.2 ms** (7.6/s) for PBKDF2 600k; 8 concurrent threads with
    `max_concurrent: 2` completed in **220.6 ms** (36.3/s).

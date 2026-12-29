# Deploying

Deploying a Road app means copying one file. The server needs no Ruby, no gems and none of your source code. And because
a small app uses so little memory, one modest server can run many of them.

This guide sets up one app on Linux with systemd and nginx. For the next app, do the same again with another name and port:
every app gets its own program, its own service and its own SQLite file, so a problem in one stays there.

## Build the program

```sh
bundle exec road build server.rb -o build/app
```

Build on the same operating system and kind of processor as your server.

One file does both jobs. `app migrate` brings the database up to date and exits. `app serve`, or just `app`, answers
requests until it is told to stop. The commands are in your [`server.rb`](../examples/starter/server.rb), and
[you can add more](workers-and-commands.md#a-command-line-for-the-binary).

## Set up the service

Give systemd this unit. `ExecStartPre` migrates the database before every start. If a migration fails, the app stays down,
which is better than serving pages from a half-changed database.

```ini
[Service]
ExecStartPre=/opt/bookstore/app migrate
ExecStart=/opt/bookstore/app serve
Environment=PORT=18080
Environment=WORKERS=1
Environment=SHUTDOWN_TIMEOUT=5
Environment=BOOKSTORE_DB=/var/lib/bookstore/bookstore.sqlite3
KillMode=mixed
DynamicUser=yes
PrivateTmp=yes
StateDirectory=bookstore
MemoryMax=256M
```

From now on, a deploy is two steps: copy the new program over the old one, and `systemctl restart` the service. Requests
that are already running get `SHUTDOWN_TIMEOUT` seconds to finish ([what happens exactly](operations.md#stopping-sigterm)).

## Choose the settings

- **Port**: one per app. nginx sends each host name to its app's port.
- **Database**: one SQLite file in the service's `StateDirectory`. Only that app opens it.
- **Workers**: `WORKERS=1` by default. One native worker is a single-threaded event loop that
  serves thousands of requests a second ([benchmarks.md](benchmarks.md)). Raise it only for an
  app whose CPU use shows it needs more.
- **Logs**: `log_requests` prints one `GET /path 200 0.215ms` line per request to stdout,
  which journald keeps per unit.
- **Uploads**: the server refuses bodies over `MAX_BODY` (64 KiB), so raise it per app
  (`Environment=MAX_BODY=10485760` for 10 MB photos, matching nginx's
  `client_max_body_size`). Bodies over `SPOOL_AT` (1 MiB) go to owner-only temp files in
  `TMPDIR`, and `send_file` streams from disk, so a 1 GB upload and download peaks at 48 MB
  natively (`bin/membench`).

## Memory

A small native app with SQLite and one worker starts at 5.5 MB and uses 7.2 MB after 200
requests (RSS, Road 0.12.3, macOS arm64), so many apps fit on one small server.

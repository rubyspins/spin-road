# Deploying many small Road apps

Each app compiles to its own native executable, runs as its own service on its own port, and
keeps its own SQLite file. The server needs no Ruby, gems or app source.

## One app, one binary

The entry file is the app's whole program, and `ARGV[0]` picks the command.
[The starter's `server.rb`](../examples/starter/server.rb), which `road new` copies, is the
worked example: `migrate` brings the database up to date and exits 0, and `serve` (the default)
serves until SIGTERM.

For more commands, use `road/cli`. It adds `help`, `version`, `doctor`, `task NAME` and the
app's own commands; see [road-api.md](road-api.md#a-command-line-for-the-binary).

Build it with the pinned Spinel, on the target OS and CPU or a machine that matches it:

    road build server.rb -o build/app

It refuses a Spinel checkout at another revision than `Road::SPINEL`, and swaps the new
executable into place with a rename, so a running service never sees half of one.

## One app, one unit, one port, one database

Deploy is: copy the binary, run `app migrate`, restart the unit. With systemd, migrate is an
`ExecStartPre`, so every restart migrates first, and a failed migration keeps the service down
instead of serving a half-migrated schema:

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

`systemctl stop` and `restart` send SIGTERM, which lets requests under way finish within
`SHUTDOWN_TIMEOUT` ([operations.md](operations.md)). `KillMode=mixed` sends it to the main
process only, which passes it on to its workers.

Per app:

- **Port**: one per app, fixed in the unit. The edge proxy (nginx) maps each host name to it.
- **Database**: one SQLite file in the unit's `StateDirectory`. Only that app opens it.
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

# Workers and Commands

Run scheduled jobs beside your web workers, build standalone worker processes with clean `SIGTERM` handling,
and give a compiled binary its own command line.

```ruby
require "road/worker"

worker = Road::Worker.new("mail", interval: 0.5)
exit worker.run { Confirmations.deliver_pending > 0 }
```

## Scheduled jobs with `Server#every`

Call `server.every(seconds) { ... }` before `server.run` to run a periodic job in a single forked process
beside the HTTP workers:

```ruby
server = Road::Server.from_env(App.handler)
server.every(300) { Payments.refresh_open }
server.run
```

- It runs first after `seconds`, then every `seconds`, in one jobs process regardless of `WORKERS`.
- Because the jobs process is separate from HTTP workers, a job may block on slow queries or external HTTP
  calls without stalling requests.
- Errors are logged to stderr and the job runs again at the next interval.
- The jobs process is forked and shares no memory with workers: pass results through the database and open
  SQLite connections lazily after fork.

Jobs run at least once in practice (a crash or restart runs them again), so write them to be idempotent.
See [Running the server](operations.md#jobs-once-per-scheduler-at-least-once-in-practice) for shutdown and
restart behaviour, and [the outbox example](../examples/outbox/README.md) for transactional background
delivery.

## Standalone workers with `Road::Worker`

For a background process under its own systemd unit or container, require `road/worker`:

```ruby
require "road/worker"

exit Road::Worker.new("mail", interval: 0.5).run { Confirmations.deliver_pending > 0 }
```

- The block runs again at once while it returns `true` (signaling more work), and otherwise rests for
  `interval:` seconds (default `1.0`).
- A `StandardError` raised in the block is printed to stderr and counts as idle, so the loop keeps running.
- `SIGTERM` and `SIGINT` let the pass in progress finish, start no further passes, and return `0` within
  50 ms of the pass ending. Repeated signals change nothing.
- Call `worker.stop` to stop from code; `worker.stopping?`, `worker.passes`, and `worker.name` expose the
  worker's state.

## A command line for the binary

Require `road/cli` in the entry file (`server.rb`) to give a compiled service its own command line. A server
that does not require `road/cli` loads none of it. Commands and tasks are registered explicitly by name and
dispatched by name: Road never scans files or invokes methods from user input.

```ruby
require_relative "app"
require "road/server"
require "road/cli"
require "road/schema_status" # optional; needs road/sqlite

cli = Road::CLI.new("board", revision: ENV.fetch("BOARD_REVISION", "dev"))
cli.command("serve", "Serve HTTP until SIGTERM") do |_args|
  Road::Server.from_env(Board.handler).run
  0
end
cli.default("serve")
cli.command("db status", "Compare the schema with this build") do |_args|
  Road::SchemaStatus.report(ENV.fetch("BOARD_DB"), Posts::SCHEMA_VERSION)
end
cli.task("count", "Print the number of posts") do |_args|
  puts Board::POSTS.count
  0
end
cli.routes(Board.router)
cli.require_env("BOARD_DB")
cli.check("database") { File.exist?(ENV.fetch("BOARD_DB", "")) ? "" : "database file does not exist" }
exit cli.run(ARGV)
```

| Command | What it does |
| --- | --- |
| *(no arguments)* | Runs the `default` command, or exits `2` with a usage error if none is set |
| `help`, `--help`, `-h` | Prints every command, sorted, with its summary |
| `version`, `--version` | Prints `NAME REVISION`, `road VERSION`, `runtime spinel` (or `ruby X.Y.Z` on CRuby), and `spinel-pin` |
| `doctor` | Runs each registered check (`ok NAME` or `fail NAME: problem`) and a summary |
| `task list`, `task NAME [ARGS]` | Lists or runs application tasks |
| `routes` | Registered via `cli.routes(App.router)`: sorted routes with mounted prefixes and typed segments; `HEAD /x (via GET)` marks `HEAD` answered by a `GET` route |
| `<command> [ARGS]` | Runs a registered command block with remaining args; multi-word names like `db status` are matched longest-first |

- **Exit statuses:** `0` for success, `1` for a failed check or task, `2` for a usage error (unknown command
  or task, wrong arguments).
- **Arguments and return values:** a command or task block receives the remaining arguments as an `Array` of
  `String`s and returns its exit status as an `Integer`.
- **Doctor checks:** a check block returns `""` when fine, or a short problem message naming what is missing.
  `cli.require_env("NAME")` checks that `ENV["NAME"]` is set and non-blank. `doctor` prints only the check's
  name and problem — never environment values, secrets, or database URLs.
- **Safe inspection:** `help`, `version`, and `doctor` start no workers and run no migrations. An unknown
  command fails before any app command runs. Only the `runtime` line of `version` differs between CRuby and
  a native binary.

## Limits and exceptions

- `Road::CLI` raises `ArgumentError` at boot if you register a command, task, or check twice; register a
  command whose first word shadows `doctor`, `help`, `task`, or `version`; set `default` to an unregistered
  command; or define a task named `"list"` or containing spaces.

## Probes

`probes/server/check.rb`, `probes/lifecycle/check.rb`, `probes/worker.rb`, `examples/outbox/check.rb`,
`probes/cli/check.rb`.

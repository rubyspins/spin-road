# Developing Spin Road

How the repository is laid out, what it needs, how every change is verified on both
runtimes, and how releases are cut. [AGENTS.md](AGENTS.md) has the short version for agents.

## What runs today

| Path | What it is |
| --- | --- |
| `lib/road.rb` | Road core: segment-tree router, typed `Request`/`Response`, form/HTML/JSON helpers, `Road.serve` for the native path and `Road.call(env)` for Rack on CRuby |
| `lib/road/server.rb` | `Road::Server`: plain-Ruby HTTP/1.1 event loop that Spinel compiles with no refusals into its single-threaded runtime, scaled by forked workers. Enforces header and body limits and an idle timeout, and exits cleanly on SIGTERM |
| `lib/road/transport.rb` | Socket transport for the server: epoll/kqueue and raw descriptors through FFI on native builds; on CRuby `TCPSocket` with nio4r (`lib/road/nio_transport.rb`) or, without that gem, `IO.select` |
| `lib/road/cors.rb`, `lib/road/session.rb`, `lib/road/template.rb` | Opt-in parts: CORS, signed cookie sessions with CSRF, precompiled ERB views |
| `lib/road/version.rb`, `CHANGELOG.md` | `Road::VERSION` (semver), `Road::SPINEL` (the verified compiler) and the release notes |
| `bin/road-build`, `bin/release`, `bin/membench` | One app to one native executable; cutting and tagging releases; peak RSS of big transfers |
| `lib/road/sqlite.rb` | `Road::SQLite`: the [spin-off](https://github.com/rubyspins/spinoff) gem's SQLite connection, FFI to libsqlite3 natively and the sqlite3 gem on CRuby |
| `examples/` | The starter `road new` copies, the guide's app, a transactional outbox, and the app the installed-package checks run |
| `probes/` | Requests whose CRuby and native outputs must match byte for byte |

## Versioning and releases

Road follows [Semantic Versioning](https://semver.org). `Road::VERSION` in
[lib/road/version.rb](lib/road/version.rb) is the current version, [CHANGELOG.md](CHANGELOG.md)
records each release, and each release is a `vX.Y.Z` tag. Fixes bump PATCH and
compatible features bump MINOR. Breaking changes may bump MINOR before 1.0.0
and must bump MAJOR from 1.0.0.

- Every PR adds its lines under `## [Unreleased]`.
- To release, on a branch: `bin/release 0.3.0`. It moves Unreleased under `## [0.3.0] - date`,
  bumps `Road::VERSION` and the local gem in `Gemfile.lock`, updates the numeric release in `spin.toml`, updates the compare links and commits `chore: Release 0.3.0`.
- A prerelease is `bin/release 0.3.0.pre1`, with the same steps. It sorts below 0.3.0.
- After that PR merges, on main: `bin/release --tag` tags `v0.3.0` and pushes the tag. The
  Release workflow (`.github/workflows/release.yml`) then pushes the gem to RubyGems and
  publishes the GitHub release, so the two always match. Never `gem push` by hand.
- `bin/package` builds the committed HEAD of main as `VERSION.N.gSHA`, with the same bytes every time, and prints its
  sha256. It builds a release version only from its tag; pass `--dev` to stamp an untagged commit on a release version as
  `VERSION.dev.N.gSHA` for local smoke tests (the `bin/*-check` scripts use it).
- `bin/probe` fails its `meta/version` check when `Road::VERSION` is not the newest release
  in CHANGELOG.md.
- Apps depend on a released gem (`gem "spin-road", "~> 0.7"`), never on main.
- Road supports one spin-off minor. For a new one, move `Road::SPINOFF` and the `tag:` in the
  Gemfile, run `bundle update spin-off`, then fix what `bin/spinoff-check` lists and run the
  gates. The weekly canary fails while RubyGems has a spin-off outside the range.
- Before tagging, `SPINEL_ROOT=... bin/installed-pair` builds the spin-road and spin-off gems from
  clean exports, installs only those packages into a scratch gem home, and runs
  examples/installed on Rack and natively from that bundle (no downloads, no pushes).
  Pass a spinoff checkout and tag to try another spin-off release.
- `SPINEL_ROOT=... bin/starter-check` does the same for examples/starter: the starter's own
  `bin/check`, then a replay on Rack and natively compared with
  probes/starter/replay.txt.
- `bin/probe --ruby-only > build/ruby-only.json` is the fast CRuby gate: no compiler, every
  probe against probes/expected/. Run it on each supported Ruby (3.4, 4.0, 4.1). When a
  probe's output changes on purpose, `bin/probe --ruby-only --record` rewrites the
  expected files; review that diff like code. docs/contract.md lists what each probe
  guards and which gates run where.
- `SPINEL_ROOT=... bin/cli-check` runs the `road` developer command from the installed
  packages: `road new` (compared with the starter), `road doctor`, `road test` and a
  Rack/native replay, `road generate migration` applied once on restart and its refusals,
  a failing test, and `road build` next to `road-build`. docs/road-cli.md holds a
  transcript.
- `SPINEL_ROOT=... bin/getting-started-check` extracts the commands, routes and expected
  answers from docs/getting-started.md and runs them from the installed packages on Ruby
  and natively.
- `SPINEL_ROOT=... bin/guide-check` runs docs/guide.md from the installed packages
  (the spin-off that Road supports): road new, a migration, views and `--check`,
  `road test`, and one replay on Rack and native with a restart, against
  examples/guide/expected.txt.
- `Road::SPINEL` in lib/road/version.rb is the Spinel revision a release is verified on;
  moving it is a Changed line in the CHANGELOG.

## Requirements

- Ruby 4.0.10 and Bundler 4.1.0, which run the whole toolchain (no Python needed)
- a C toolchain and SQLite development headers
- Spinel, built from [rubyspins/spinel](https://github.com/rubyspins/spinel) commit [`05ddecd7601d3a8b3b90a15c12aaad872901b725`](https://github.com/rubyspins/spinel/tree/05ddecd760) (`Road::SPINEL` in lib/road/version.rb) following its build instructions. Build the compiler and its runtime packages from that checkout, then set `SPINEL_ROOT` to its absolute directory. The default is a sibling checkout named `spinel`.

## Verify

    bundle install                # includes the spin-off gem, which Road::SQLite comes from
    SPINEL_ROOT=/path/to/spinel bin/probe > build/matrix.json

`bin/probe` checks the pinned compiler and the version, then runs each parity probe (`probes/road`, `probes/api/*`, `probes/server`, `probes/views`, `probes/road_sqlite.rb`) on CRuby, compiles it natively within a 30-second budget (150 seconds on hosted GitHub Linux runners; `PROBE_COMPILE_SECONDS` overrides it), and requires the native output to equal the CRuby output byte for byte. It exits nonzero when any check fails. Compiles run `PROBE_JOBS` at a time (default: cores minus two, capped at three on macOS) while the probes themselves run one at a time. Raw logs and binaries live in `build/`.

`bin/probe --rbs` runs the same parity probes compiled with the signatures in `sig/` (`--no-inline-rbs --rbs sig --strict-rbs`, C compiled with `-DSP_RBS_CHECK`) into `build/rbs/`, so a signature the code contradicts or drops fails the build and a value that reaches a signed slot with another type aborts the probe. CI runs it after `bin/probe`, and `rbs -I sig validate` in the ruby job. A parity probe can still catch what both checks pass: `Integer?` on `set_cookie`'s `max_age:` built cleanly and then raised `no implicit conversion from nil to integer` in `probes/isolation.rb`, so `max_age:` is untyped.

`bin/probe --edge` is the canary: it moves a separate Spinel checkout (`SPINEL_EDGE_ROOT`, default `../spinel-edge`) to upstream `master`, rebuilds it, and runs the same probes into `build/edge/`. It is advisory. A failure there means master broke something Road relies on (reduce it and report upstream before the next Spinel release), and a new pass can mean a workaround is no longer needed. Road releases pin a Spinel release tag; pin a master commit only when Road needs an unreleased fix, and say why here. The current pin is the `Road::SPINEL` revision listed above. The fork carries fixes that larger native apps need, including late Enumerable lowering, destructured array rows, Time formatting beside Net::HTTP, Method defaults, record `super`, and PBKDF2 through libcrypto. A fix Road or an app needs goes on the fork first, with upstream `master` merged in; the upstream patches follow.

    git -C /path/to/spinel worktree add --detach ../spinel-edge   # once
    bin/probe --edge > build/edge/matrix.json

To check one probe directly, for example Road's:

    ruby probes/road/probe.rb > build/road-ruby.txt
    $SPINEL_ROOT/bin/spinel --strict-require probes/road/probe.rb -o build/road-probe
    build/road-probe | diff build/road-ruby.txt -

Run `SPINEL_ROOT=/path/to/spinel bundle exec ruby probes/acceptance/native_check.rb` for the development
watcher. It serves through a local frontend proxy, uses a local bundle gem and custom include paths,
compares HTTP responses on CRuby and native, checks interrupted build cleanup and prints edit-to-response
and edit-to-check times.

`bin/lint` checks the style with the shared rules of [spin-lint](https://github.com/rubyspins/spin-lint); `bin/lint -a` fixes what it safely can. The todo files only shrink.

`bin/docs-check` verifies every relative Markdown link and heading anchor across `README.md`, `docs/**/*.md` and `examples/*/README.md`, and parses every `ruby` code fence with Prism. CI runs it in the `ruby` job.

## Working in this repository

Add a probe beside each feature, compare its CRuby output with the actual native executable, and record the compiler revision and any refusals.

`rdoc --server` previews the API reference at http://localhost:4000 (RDoc 8.1 or later). The released one is at https://rubyspins.org/api/spin-road/.

### Refusals that shaped the API

Spinel refuses dynamic Ruby shapes that cannot be resolved ahead of time:

| Shape | Who uses it | Spinel says |
| --- | --- | --- |
| `instance_eval(&stored_block)` | Sinatra routes, Cuba, Syro | `unsupported call: ... CallNode` for the helper called inside the block |
| `define_method(name, &block)` with a non-literal block | Sinatra route compilation, Roda plugins | `Module#define_method with & of a block or Proc that is not a literal` |
| `Class.new(parent)` + `const_set` | Roda's per-app request/response classes | `const_set can only re-assign a constant the program already defines` |
| `DelegateClass(...)` superclass | Rack, Sinatra | `unsupported superclass expression` |
| `binding` | Tilt, ERB#result, Rack::Builder | `undefined local variable or method 'binding'` |

The shapes Road uses instead:

- class-body blocks that call inherited class methods (the Sinatra look without `instance_eval`);
- block-yielding class methods resolved at boot (`on`, nested `on`);
- stored blocks called with `call(*captures)`;
- keyword arguments with defaults (`set_cookie`);
- a custom exception class carrying state (`Road::Halt < Exception`);
- `JSON.parse` / `JSON.generate` of Hashes and Arrays.

## Spin index preparation

Start a consumer with `require "road"` or `require "spin-road"`.
`road/server`, `road/cli` and `road/session` load the native HTTP server, the
compiled app CLI and sessions. `road/sqlite` and `road/sqlite_sessions` need an explicit `spin-off`
dependency in the application manifest. Developer commands such as `road new`
and `road spin-up` run through the RubyGems installation on the host.
See [Road's API guide](docs/road-api.md) for its other opt-in runtime features.
These are loaded from `lib/` by existing RubyGems and Road CLI builds.

Use `probes/spin_index/consumer.rb` and its expected output to verify a fresh
consumer with only `spin-road` in a disposable index. In a second consumer, add
`spin-off` and run `probes/spin_index/sqlite.rb`. Build using the compiler at
`Road::SPINEL`, and check upstream separately before documenting compatibility.
Use a manifest with the chosen numeric release version at the commit being
indexed.

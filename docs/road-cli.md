# The road command

`road` is the developer's command and runs on CRuby only. It ships in the spin-road gem with
`road-build` and `road-views`, and it never goes into a native app: an app's own commands (`serve`,
`migrate`, `doctor`) are `Road::CLI`, compiled into the app.

```sh
gem install spin-road
road new bookstore
cd bookstore
road spin-up
```

For explicit steps (debugging, CI or a custom gem source):

```sh
gem "spin-road", "0.6.0.dev.188.g0123456789ab"   # in a tools Gemfile: the package's exact version
bundle exec road new bookstore --source https://gems.example.test   # or file:///path/to/index
cd bookstore && bundle install && bundle exec road test
```

| Command | What it does |
|---|---|
| `road new NAME [--frontend NAME] [--path DIR] [--dry-run]` | Creates DIR/NAME from [the starter](../examples/starter), the files its `FILES` lists. Pass `--frontend NAME` (for example `--frontend solid` with the optional `spin-solid` gem installed) to overlay a frontend starter gem, write `road.frontend.json` and wire `road/assets` in `app.rb`; without it, Road writes the lightweight JSON starter with no Node requirement. It names the module, the Road class, the binary and the database variable after NAME (`bookstore` gives `Bookstore`, `BookstoreApp`, `build/bookstore`, `BOOKSTORE_DB`), and the Gemfile takes this road's release tag. NAME is lowercase letters, digits and `_`, starting with a letter, up to 40 characters; names that clash with a gem or an app directory are refused. It refuses a destination that exists. The files are written into a hidden staging directory and renamed into place in one step, so a failure leaves nothing. `--dry-run` lists the files. Nothing is installed. |
| `road generate migration NAME [--dry-run]` | Run in the app's directory. Writes `db/migrations/NNN_NAME.rb` (next version, at least three digits) with a `Spinoff.migration(N)` block and appends its `require_relative` line to `db/migrations.rb`. The block holds a commented-out start taken from the name: `create_events` suggests `schema.create_table(:events)`, `add_venue_to_events` suggests `schema.add_column(:events, :venue, :string)`, any other name a generic `add_column`. The first migration of an app whose `db/migrations.rb` is empty (or only comments) also creates `db/migrations/`. It refuses, naming the fix: no `db/migrations.rb` (start one with `mkdir -p db/migrations && touch db/migrations.rb`); an index requiring files that are missing, or anything that is not `migrations/NNN_name`; `db/migrations` being a file; a NAME that is already a migration; a version used by two files; a file that is not `NNN_name.rb`; and an index that disagrees with the files. On a refusal or a write error no file changes, and nothing is reported as created. The index is replaced last, in one rename. `--dry-run` prints the same lines with "would" and writes nothing. |
| `road generate resource NAME FIELD:TYPE... [--plural PLURAL] [--html] [--dry-run]` | Run in the app's directory. Generates a numbered Spinoff migration (`db/migrations/NNN_create_<plural>.rb`), a `Spinoff::Model` (`models/<name>.rb`) with literal columns and explicit `PERMITTED` fields, mounted routes (`routes/<plural>.rb`) using typed `/:id(int)` IDs and bound queries, and CRuby + native tests (`test/<plural>_test.rb`, run by `road test`), updating `db/migrations.rb` and `app.rb` atomically (every file or none, preserving existing edits). `NAME` is singular lowercase `a-z0-9_` starting with a letter (up to 40 chars; pluralized with `+es` after `s/x/z/ch/sh`, `-ies` after consonant+`y`, else `+s`, or pass `--plural` for irregular nouns like `person --plural people`). Field names follow the same rule (excluding `id`, `created_at`, `updated_at` and `Spinoff::Model` methods). Supported types: `string`, `text`, `integer`, `float`, `boolean`, `date`, `datetime`, `json`; add `:optional` (or `?`) for nullable columns. Unknown JSON/form fields answer `422`. `--html` generates Road views (`views/layout.erb` if missing, `views/<plural>/{index,show,form}.erb`, compiled `views.rb`) and HTML form routes with `Road::Form` escaping and `csrf_protection` (adding `sessions` to `app.rb` if absent). Generated write routes have no authorization: add an app `before` filter before exposing them publicly. |
| `road generate model NAME --table TABLE [--db PATH] [--type COL:TYPE]... [--dry-run]` | Run in the app's directory. Loads `spinoff/model_emitter` on demand, introspects `TABLE` in the app's migrated SQLite database read-only, and emits or updates literal `Spinoff::Model` declarations in `models/<name>.rb` while preserving custom validations, associations and hooks. `--dry-run` prints the result and writes nothing. |
| `road views [--check] [--module NAME] [VIEWS_DIR] [OUT.rb]` | Compiles `VIEWS_DIR/**/*.erb` into `OUT.rb`, one method of module `NAME` per template ([syntax](../lib/road/template.rb)). Defaults: `VIEWS_DIR` is `views` in the current directory, `OUT.rb` is `VIEWS_DIR.rb` (so `views.rb`), `NAME` is `Views`. `road-views` is the same command under its own name: same arguments, same bytes. The file is written whole or not at all (a new file, then a rename). A template whose Ruby does not parse is refused with its name, and nothing is written. `--check` writes nothing and exits 1 when `OUT.rb` is missing or stale, naming the templates that changed, were added or were removed, and the exact command to run again: `views.rb is stale (changed: layout.erb): run road views`. Run `road views --check` in the app's directory before a build, as `bin/probe` does for Road's own views. |
| `road build ARGS...` | `road-build ARGS...`, with its exit status. When `road.frontend.json` sits beside `ENTRY`, also stages sanitized frontend assets into `OUTPUT.assets/` (excluding dotfiles, sourcemaps and symlinks) and swaps both `OUTPUT` and `OUTPUT.assets/` together so any frontend or compiler failure leaves the previous release untouched; `--no-assets` skips the frontend build and backend-only builds stay free of Node/pnpm. The compiler gets 180 seconds unless `--timeout SECONDS` (a whole number, at least 1) says otherwise; a missing, zero, negative or fractional value is a usage error (exit 2). Past the budget, on a compiler error, or when road-build is interrupted (Ctrl-C, SIGTERM), the compiler and every process it started are killed, the partial `OUTPUT.new` is removed and an existing `OUTPUT` is left as it was; a timeout exits 1 and prints the retry, for example `--timeout 360`. `bin/probe` keeps its own 30-second budget per probe. Both refuse (exit 1, before any compiler check) when the `config.ru` beside the entry file or at the project root adds Rack middleware, or cannot be checked; `--allow-rack-middleware` builds anyway, for that build, and still prints what was found. The first build installs the pinned compiler as `road setup` does, unless `SPINEL_ROOT` is set; `--offline` (or `ROAD_OFFLINE=1`) refuses instead. |
| `road spin-up [--dry-run] [--check-native] [--port PORT] [--bind HOST] [--no-reload] [--poll SECONDS]` | Run in an existing Road app's directory, even before its bundle exists. Refuses production (`APP_ENV`/`RACK_ENV`/`ROAD_ENV`/`RAILS_ENV=production`), unsupported layouts, untrusted `road.frontend.json` paths and ambiguous database targets before side effects. Checks the bundle and runs `bundle install` only when needed (respecting `Gemfile.lock`), hands off to the project's bundled Road version without recursive startup, checks CRuby prerequisites (plus opted-in frontend tools/lockfile, and with `--check-native` prepares the pinned Spinel compiler via `road setup`, honoring `SPINEL_ROOT`), installs locked frontend packages only for opted-in projects (skipping when `node_modules` matches the lockfile for warm offline restarts), applies pending development migrations once via `Road::DbCommand.migrate` (skipping database-free apps, never resetting or seeding data), and runs `Road::DevServer` in the foreground on one local URL, reporting the URL only after readiness and cleaning up children on Ctrl-C/SIGTERM. `--dry-run` shows the plan offline without evaluating app code, writing files, opening the DB or starting processes. |
| `road server [ENTRY] [--port PORT] [--bind HOST] [--no-reload] [--poll SECONDS]` | Starts an already prepared Road app in the foreground on CRuby (default `server.rb`, else `config.ru`). For projects with `road.frontend.json`, supervises the local frontend dev server on `--bind`:`--port` (loopback only) proxying API requests to Road on an internal loopback port, reloads only Road on `.rb`/`.erb`/`.json` edits, and cleans up both child process groups on failure or SIGINT/SIGTERM. Reports the listening URL only after TCP readiness, keeps the last working server running on syntax/template errors, and never installs gems, frontend packages, or migrations. |
| `road db migrate` | Run in the app's directory. Runs the app's own `ruby server.rb migrate` in the app's bundle (its `Gemfile`, not the bundle road runs from), with an argument array and no shell, and exits with its status; its output passes through. The app's database variable (`BOOKSTORE_DB`) chooses the database, as for the binary's `migrate`. A second run applies nothing. Refuses (exit 1), naming the fix, without `server.rb`, without a `migrate` command in it, or without a `Gemfile`. Migrations stay explicit files; `road spin-up` shares this runner (`Road::DbCommand.migrate`). |
| `road db check [--db PATH]` | Run in the app's directory. Loads `spinoff/model_emitter` on demand, opens the existing SQLite database strictly read-only (never creating or migrating it), and checks every model in `models/*.rb` for schema drift without modifying any file. Exits 1 on missing database, missing table or drift. |
| `road test [--offline]` | For projects with `road.frontend.json`, runs frontend checks (`typecheck`, `test`, or adapter hooks) first, then runs the app's `bin/check` with its exit status: CRuby, then road-build and the test natively, passing the resolved compiler only to the child process. On a cache miss it first installs the pinned compiler as `road setup` does; `--offline` (or `ROAD_OFFLINE=1`) skips that and runs CRuby only. An explicit `SPINEL_ROOT` is never replaced by a download and fails visibly when mismatched. |
| `road setup [--dry-run]` | Fetches the pinned Spinel revision (`Road::SPINEL`) from `Road::SPINEL_REPO` into a staging directory under `${XDG_CACHE_HOME:-~/.cache}/spin-road/spinel/<platform>-<arch>-<rev>`, verifies `HEAD == Road::SPINEL` before building (`make deps`, `make -jN`), smoke-compiles a tiny program, and publishes atomically under a cache lock. A download under 1000 bytes a second for 60 seconds fails instead of hanging (`GIT_HTTP_LOW_SPEED_LIMIT` and `GIT_HTTP_LOW_SPEED_TIME` override that). Never accepts a URL from the app and never edits `PATH` or shell files. Explicit `SPINEL_ROOT` takes precedence and fails visibly on mismatch without modifying that checkout. `--dry-run` works offline, checks build tools and writes nothing. `Road::Toolchain.resolve` and `Road::SetupCommand.ensure` are shared with `doctor`, `build`, `test` and `road spin-up`; `road build` and `road test` call it on a cache miss. |
| `road doctor` | One line for each of: Ruby (3.3 or later), road, spin-off, rack, puma, a Spinel checkout at `Road::SPINEL` with `bin/spinel` built from it (via explicit `SPINEL_ROOT` or `road setup`'s cache), a C compiler, git and libsqlite3. Each line says ok or what is missing. A last line warns when the app's `config.ru` adds Rack middleware, which the native binary does not run, or says "no Rack middleware detected" (a warning, not a failure; `road build` refuses instead). It never prints environment values, only whether `SPINEL_ROOT` or the cache is at the right revision. Exits 1 if anything is missing. |
| `road help [COMMAND]`, `road --version` | |

Exit status: 0 on success, 1 on a refusal or failure, 2 on a usage error.

## A complete run

`bin/cli-check` builds the road and spin-off packages, installs only those two into a
scratch gem home, and runs `road` from a bundle in `my tools`, making the app in
`my apps` (both paths contain a space). Its transcript, with the scratch path shortened
to `$WORK`:

```text
work: $WORK
road:     <HEAD of the checkout>
spin-off: v0.8.3 3fb476b33021
road 0.5.2: 36 files, sha256 …
spin-off 0.8.3: 10 files, sha256 …
== 1. road new
road 0.5.2 (Spinel 2cee0d012074)
road new NAME [--path DIR] [--dry-run]
    would create $WORK/my apps/bookstore
      Gemfile
      .gitignore
      AGENTS.md
      README.md
      app.rb
      config.ru
      server.rb
      db/migrations.rb
      db/migrations/001_create_items.rb
      test/app_test.rb
      bin/check
  dry run: exit 0
    road: an app name is lowercase letters, digits and _, starting with a letter, up to 40 (got "Book-Store")
  bad name: exit 2
    road: "spinoff" is taken by a gem, a constant or an app directory: choose another
  reserved name: exit 2
    road: no such directory: $WORK/my apps/nowhere
  missing parent: exit 1
    create $WORK/my apps/bookstore
      Gemfile
      .gitignore
      AGENTS.md
      README.md
      app.rb
      config.ru
      server.rb
      db/migrations.rb
      db/migrations/001_create_items.rb
      test/app_test.rb
      bin/check
    next: cd "$WORK/my apps/bookstore" && bundle install && road test
  create: exit 0
    road: $WORK/my apps/bookstore exists already: choose another name or --path
  existing destination: exit 1
  bookstore equals the starter renamed: 11 files, Gemfile on road v0.5.2
== 2. road doctor
    ok       Ruby            4.0.10
    ok       road            0.5.2
    ok       spin-off        0.8.3
    ok       rack            3.2.9
    ok       puma            8.2.0
    ok       Spinel          SPINEL_ROOT at 2cee0d012074, bin/spinel built
    ok       C compiler      cc on PATH
    ok       git             on PATH
    ok       SQLite          /opt/homebrew/opt/sqlite/lib/libsqlite3.dylib
    doctor: all checks pass
  in a bundle without spin-off or SPINEL_ROOT: doctor: 4 missing
== 3. the app boots
    ruby:   all checks pass
    build:  build/bookstore (2662 KiB, 5.6s, spinel 2cee0d012)
    native: all checks pass
    201 POST /items {"id":1,"name":"Dune","quantity":2}
    200 GET /items/1 {"id":1,"name":"Dune","quantity":2}
    404 GET /items/9 {"error":"not_found"}
  Rack and native identical
== 4. road generate migration
    would create db/migrations/002_add_stock_to_items.rb
    would add to db/migrations.rb: require_relative "migrations/002_add_stock_to_items"
  dry run: exit 0
    create db/migrations/002_add_stock_to_items.rb
    add to db/migrations.rb: require_relative "migrations/002_add_stock_to_items"
  generate: exit 0
    # add_stock_to_items: write the change below. The app applies it once, the next time its migrate
    # command runs (bundle exec ruby server.rb migrate, or the binary's migrate). Never edit a
    # migration that has run: add another. The operations: spin-off's docs/migrations.md.
    Spinoff.migration(2) do |schema|
      # schema.add_column(:items, :stock, :string)
    end
    road: a migration named add_stock_to_items exists already: db/migrations/002_add_stock_to_items.rb
  duplicate name: exit 1
    road: version used by more than one migration: 002_add_price, 002_add_stock_to_items
  two files for version 2: exit 1
    road: db/migrations.rb disagrees with db/migrations (not required: 002_add_stock_to_items): make each file in db/migrations one require_relative line, in version order, then run this again
  a file the index does not require: exit 1
  refused generates left every file as it was
    ruby:   all checks pass
    build:  build/bookstore (2678 KiB, 5.2s, spinel 2cee0d012)
    native: all checks pass
  rack restart: schema version 2, then schema version 2; items columns id,name,quantity,stock; row 1 Dune|2|0
  native restart: schema version 2, then schema version 2; items columns id,name,quantity,stock; row 1 Dune|2|0
== 5. a failing test
    ruby:   1 checks failed
    build:  build/bookstore (2678 KiB, 5.1s, spinel 2cee0d012)
    native: 1 checks failed
  road test with a failing test: exit 1
== 6. road build and road-build
    usage: road-build ENTRY.rb -o OUTPUT [--gem NAME]... [-I DIR]... [--timeout SECONDS] [--allow-rack-middleware]
  road build without -o: exit 1
    $WORK/my apps/bookstore/server.rb -> $WORK/my apps/bookstore/build/via road.new
    $WORK/my apps/bookstore/build/via road (2678 KiB, 5.4s, spinel 2cee0d012)
  road build: exit 0
    $WORK/my apps/bookstore/server.rb -> $WORK/my apps/bookstore/build/direct.new
    $WORK/my apps/bookstore/build/direct (2678 KiB, 5.3s, spinel 2cee0d012)
  road-build: exit 0
  road test outside an app: road: no bin/check here: run road test in the directory of an app made by road new
cli-check: all checks pass
exit 0
```

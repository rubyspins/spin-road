# The Road Command

`road` is your tool while you develop: it creates apps, writes code you'd rather not type, runs the tests and builds the
finished program. It runs on Ruby and never ends up inside your app. An app has its own commands, such as `serve` and
`migrate`, in its `server.rb`.

Use plain `road` for `road new` and `road spin-up`. Inside an app, start the others with `bundle exec`, so you get the
Road version the app asks for.

| Command | What it does |
| --- | --- |
| [`road new NAME`](#road-new) | Creates an app |
| [`road spin-up`](#road-spin-up) | Installs what's missing, prepares the database and starts the app |
| [`road server`](#road-server) | Starts an app that is already set up |
| [`road profile`](#road-profile) | Starts the app, and reports slow routes and repeated queries when it stops |
| [`road generate resource`](#road-generate-resource) | Writes a table, a model, routes, pages and tests |
| [`road generate authentication`](#road-generate-authentication) | Writes accounts and sign-in |
| [`road generate password-reset`](#road-generate-password-reset) | Lets people choose a new password by email |
| [`road generate email-confirmation`](#road-generate-email-confirmation) | Confirms the address of an account by email |
| [`road generate two-factor`](#road-generate-two-factor) | Asks for a code from an authenticator app after the password |
| [`road generate migration`](#road-generate-migration) | Starts a database change |
| [`road generate model`](#road-generate-model) | Writes a model for a table you already have |
| [`road views`](#road-views) | Compiles the views |
| [`road routes`](#road-routes) | Lists the app's routes |
| [`road emails`](#road-emails) | Shows the emails the app sends |
| [`road db migrate`, `road db seed`, `road db check`](#road-db) | Updates the database, adds sample data, or checks the models against the tables |
| [`road test`](#road-test) | Runs the tests on Ruby and natively |
| [`road verify`](#road-verify) | Runs every check and says which ones ran |
| [`road build`](#road-build) | Builds the native program |
| [`road setup`](#road-setup) | Installs the compiler |
| [`road agents`](#road-agents) | Updates what `AGENTS.md` tells coding agents about Road |
| [`road doctor`](#road-doctor) | Says what is missing on this machine |
| `road help [COMMAND]`, `road --version` | |

Commands that write files take `--dry-run` or `--check`, which change nothing. They write every file or
none, so a mistake never leaves you with half a feature.

Every command exits with 0 when it worked, 1 when it refused or failed, and 2 when it didn't understand its arguments.

## road new

```sh
road new bookstore
```

Creates `bookstore/` from [the starter app](../examples/starter), under your name: `BookstoreApp`, `build/bookstore`, and
`BOOKSTORE_DB` for the database's path. It installs nothing. The Gemfile asks for the version of Road that made the app.

`AGENTS.md` tells coding agents which command to run or which guide to read for each task. The guides come with the gem, in
`$(bundle show spin-road)/docs/`. Write your own rules outside Road's two markers, and run [`road agents`](#road-agents)
after you update Road.

A name has up to 40 lowercase letters, digits and `_`, and starts with a letter. Road refuses names that clash with a gem,
and never writes into a folder that exists.

- `--ci` adds `.github/workflows/ci.yml`, which runs [`road verify`](#road-verify) on GitHub for every push to `main` and
  every pull request, with the compiler your version of Road was tested with.
- `--docker` adds a `Dockerfile` and `.dockerignore`, for [an image with only the native program](containers.md). Podman
  takes them too.
- `--path DIR` creates the app in another folder.
- `--frontend solid` adds a Solid frontend, from the optional `spin-solid` gem. Without it, your app needs no Node.
- `--source URL` takes the gems from your own gem server, over HTTP or as `file:///path/to/index`.

## road spin-up

```sh
road spin-up
```

The one command to remember: run it in an app's folder, even one you just cloned, and the app starts. It installs missing
gems, applies new migrations, and runs the server on one local address until you press Ctrl-C. It never resets your data.

It runs code from the project, so use it only in projects you trust. It refuses to run in production, that is, when
`APP_ENV`, `RACK_ENV`, `ROAD_ENV` or `RAILS_ENV` says so.

- `--port PORT` and `--bind HOST` change the address.
- `--check-native` also prepares the pinned compiler and enables background native builds.
- `--no-reload` and `--poll SECONDS` control reloading.
- `--dry-run` shows the plan without running any of the app's code.

In an app with a frontend, it also installs the locked frontend packages.

## road server

```sh
bundle exec road server --port 4593
```

Starts the app and nothing more: no gems, no migrations. It reloads when you save a `.rb` or `.json` file or a view. If you
save a syntax error, it tells you, and the last working version keeps answering.

It runs `server.rb`, or `config.ru` when there is none, or the file you name. It takes `--bind`, `--no-reload` and `--poll`
too. With a frontend, it runs the frontend's own development server and passes API requests to Road.

To check native builds as you edit, run `bundle exec road setup` once, then
`bundle exec road server --check-native`. This also accepts a pinned compiler set through `SPINEL_ROOT`.
Use a Ruby entry file such as `server.rb`. With a Rack entry, Road checks the sibling `server.rb`.

Both `road server` and `road spin-up` accept repeatable `--gem NAME` and `-I DIR` flags with `--check-native`:

```sh
bundle exec road server --check-native --gem my_gem -I "shared lib"
```

These flags go to `road-build`. Gems come from the app's bundle, and relative include paths resolve from the app
directory. The CRuby app keeps its ordinary load paths. The watcher tracks project files and skips installed gems
and directories outside the project.

Rack keeps serving on CRuby. Road checks once at startup and again after changes settle, including Ruby migrations
and views. It ignores build outputs and discards results for older edits. The status shows the last successful
check and compiler errors. A pass means the app compiled. Run `road test` separately for tests. Add `--no-reload` for a
startup-only check. The executable stays in a temporary directory and is never started by the watcher.

## road profile

```sh
bundle exec road profile
```

Runs your app like `road server`. Use it in a browser, then press Ctrl-C to see its routes, their times, and how many queries
each made:

```
METHOD  ROUTE            REQUESTS  MEDIAN     P95  MAX QUERIES
GET     /books                  3   501us  1702us            4
[spin-profiler] FAIL possible_n_plus_one GET /books stmt=#6 op=select source=app.rb:40 count=3 ...
```

The second part names the line of a query that repeats in a loop. Times come from Ruby on your machine, so compare them with
each other, not with the native build. The first request also opens the database, which counts as a few queries.

It needs a gem, in development only: `gem "spin-profiler", "~> 0.5", group: :development`. Your app's code stays as it is, and
the native program contains none of this. Each start writes a file in `build/profile/`, without SQL text, parameters or other
values. Compare two with `bundle exec spin-profiler diff BEFORE AFTER`.

It takes `--port`, `--bind`, `--no-reload` and `--poll`, and needs a Ruby entry such as `server.rb`, not `config.ru`.

## road generate resource

```sh
bundle exec road generate resource book title:string year:integer:optional --html
```

Writes a first version of everything a kind of record needs: a migration, a model in `models/`, routes in `routes/` and
tests. With `--html` you also get pages and forms; without it, a JSON API. The list shows
[25 records a page](pagination.md).

- **Types:** `string`, `text`, `integer`, `float`, `boolean`, `date`, `datetime` and `json`. Add `:optional`, or `?`, for a
  column that may be empty.
- **Names** are singular: `book` gives `books`. For irregular ones, say `person --plural people`. You can't use `id`,
  `created_at`, `updated_at` or the name of a model method as a field.
- **`--filter title,year`** and **`--sort title,year`** let people narrow and order the list by those fields:
  [Filters and order](pagination.md#filters-and-order).
- **`--controller`** writes a [controller](controllers.md), in the style of Rails, in place of routes with blocks. It goes with
  all the other options. With `--html`, its views read `@book`, and the layout is `views/layouts/application.erb`.
- **Unknown fields** in a request get a 422, so nobody can set a column you didn't mean to offer. A JSON
  API with `--controller` leaves them out instead, as Rails does.

**The new routes are open to everyone** unless you say otherwise. In an app with [accounts](authentication.md), choose with
`--access`:

```sh
bundle exec road generate resource note title:string --access owner
```

| `--access` | Who can read and change the records |
| --- | --- |
| `public` | Everyone. This is the default |
| `signed-in` | Everyone who is signed in. They all share the records |
| `owner` | Only the person who made a record. For others it doesn't exist (404) |

With `owner`, the table gets an `account_id`, filled in from the session; a request can't set it. Pages send
visitors to sign in, and JSON answers 401. The generated tests check all of this. To close routes you already have, see
[Close your pages](authentication.md#close-your-pages).

## road generate authentication

```sh
bundle exec road generate authentication
```

Writes accounts with pages to sign up, sign in, sign out and change the password. `--no-sign-up` leaves out the public
sign-up page. It refuses an app that already has sessions, those routes or those files.
[Accounts and sign-in](authentication.md) explains the rest.

## road generate password-reset

```sh
bundle exec road generate password-reset
```

For an app with accounts: adds a "Forgot your password?" page, the emails it sends, and tests. It adds the `spin-jobs` and
`spin-mail` gems to the `Gemfile`. [Forgotten passwords](authentication.md#forgotten-passwords) shows how to set up email.

## road generate email-confirmation

```sh
bundle exec road generate email-confirmation
```

For an app with password resets, which set up its email: sends a link after sign-up, and adds a page that confirms the
address, with tests. See [Confirmed addresses](authentication.md#confirmed-addresses).

## road generate two-factor

```sh
bundle exec road generate two-factor
```

For an app with accounts: people can turn on codes from an authenticator app, with recovery codes for a lost phone, and tests.
It adds the `spin-totp` gem to the `Gemfile`. See [Two-factor sign-in](authentication.md#two-factor-sign-in).

## road generate migration

```sh
bundle exec road generate migration add_year_to_books
```

Writes the next numbered file in `db/migrations/` and lists it in `db/migrations.rb`. It reads the name for a hint:
`create_events` suggests a `create_table`, `add_venue_to_events` an `add_column`. The suggestion is a comment for you to
edit.

If your app has no migrations yet, start with `mkdir -p db/migrations && touch db/migrations.rb`. The command refuses to
guess when the list and the files disagree, and says what to fix.

## road generate model

```sh
bundle exec road generate model book --table books
```

Reads a table from the app's database and writes its columns into `models/book.rb`. Run it again after the table changes:
your validations, associations and hooks stay.

`--db PATH` reads another database, and `--type COL:TYPE` corrects a column's type.

## road views

```sh
bundle exec road views
bundle exec road views --check
```

Compiles the templates under `views/` into `views.rb`, with one method per view. The development servers do this when you save. If a
view has a syntax error, the command names it and leaves the old file alone.

`--check` writes nothing. It exits with 1 when `views.rb` is out of date and names the changed views, which makes it a good
step in CI.

Templates are ERB. With `gem "spin-weave"` in the Gemfile they can also be `.haml` and `.slim` files, in the same app.

For another folder or module name: `road views --module NAME VIEWS_DIR OUT.rb`. The
[template syntax](../lib/road/template.rb) is documented in the code. `road-views` is the same command.

## road routes

```sh
bundle exec road routes
```

```text
GET     /books           books  app.rb:12
POST    /books                  app.rb:16
GET     /books/:id(int)  book   app.rb:24
```

Lists every route in `app.rb`: its method, its path, the name it got from [`as:`](routing.md#optional-segments-and-named-routes), and
the file and line of its block. For a [controller's](controllers.md) action it shows `books#index` and the line of the method. A route that a gem adds has no place to show.
Routes of mounted apps are included. It loads the file but starts no server.

- `road routes other_app.rb` reads another file.
- `--app CLASS` chooses one when the file defines several apps.
- `--json` prints the list as JSON.

## road emails

```sh
bundle exec road emails
```

Writes every email the app sends to `build/emails.html`, without sending any. `--print` shows them in the terminal.
[Look at the emails](authentication.md#look-at-the-emails) says how to add your own. It refuses to run in production.

## road db

```sh
bundle exec road db migrate
bundle exec road db seed
bundle exec road db check
```

`migrate` runs the app's own `migrate` command, which applies the migrations the database hasn't seen. Running it twice
does no harm. The app's variable, such as `BOOKSTORE_DB`, chooses the database.

`seed` runs the app's `db/seeds.rb`, which you write, to give a development database something to show. Migrate first, and
look before you add, so running it twice makes no duplicates:

```ruby
require_relative "../app"

Bookstore.db.transaction do
  Book.find_or_create(title: "Kobzar") { |book| book.author = "Taras Shevchenko" }
end
```

The transaction undoes everything when a line fails. `seed` refuses to run in production, as [`road spin-up`](#road-spin-up)
does, and `spin-up` never runs it.

`check` compares every model with its table and exits with 1 when they differ. It only reads. `--db PATH` checks another
database.

## road test

```sh
bundle exec road test
```

Runs the app's `bin/check`: every test on Ruby, then the build and the same tests natively. The first run installs the
compiler. `--offline` skips that and tests on Ruby only while there is no compiler. With a frontend, its checks run first.

Tests use databases of their own in `build/`, never the one in `BOOKSTORE_DB`. Ruby runs with
`--enable-frozen-string-literal`, as it does for `road server`, `road db` and `road verify`, because Spinel freezes literals
too. An option in your own `RUBYOPT` wins.

## road verify

```sh
bundle exec road verify
```

Is the app ready to hand over? This checks its gems, migrations, models, generated files, SQL text and frontend, then runs
the tests on Ruby and natively:

```
gems       ok        the bundle is complete
migrations ok        every migration ran on an empty database
models     ok        they match the migrated database
generated  FAILED    views.rb: road views: views.rb is stale (changed: hello.erb): run road views
           next: bundle exec road views
sql        ok        no computed value is part of SQL text
frontend   skipped   the app has no frontend
ruby       ok        2 of 2 test files ran
native     NOT RUN   waits for generated
           next: fix generated, then run road verify again
verify: generated, native did not pass
```

`skipped` means the app has nothing to check there. `NOT RUN` means a check is needed and didn't happen, for example because the
compiler isn't installed, so it never counts as a pass.

`sql` finds values put into the SQL text you give Spinoff, where a visitor could write SQL of their own:

```ruby
DB.fetch_all("SELECT * FROM books WHERE title = '#{title}'")        # found
DB.fetch_all("SELECT * FROM books WHERE title = ?", [title])        # bound
DB.fetch_all("SELECT * FROM books ORDER BY #{ORDERS.fetch(order)}") # picked from a constant
```

It helps, but proves nothing: it looks inside one method at a time, so a text that another method makes is not found.
Migrations and tests are left out. If a value is safe for a reason it can't see, say so on that line or the one above:
`# sql: allow REASON`.

It installs nothing, changes nothing outside `build/`, and runs the migrations on a temporary database. The tests are the ones
your `bin/check` runs: it must write each one's output to `build/NAME-ruby.txt` and `build/NAME-native.txt`, as a new app's does.

- `--ruby-only` leaves out the native tests, for a quick look while you work.
- `--timeout SECONDS` stops a stage that takes longer (default 1800). The native stage builds the app and each test within it,
  unless `ROAD_BUILD_TIMEOUT` sets a limit for each build.
- `--json` prints one JSON document: a `schema` number, `ok`, the `target` (`native` or `ruby`) and `stages`, each with a `stage`,
  an `outcome` (`passed`, `failed`, `timed_out`, `not_run` or `skipped`), and the `location`, `evidence`, `next` step and `seconds`.

It exits with 0 when everything needed passed, 1 when something failed, and 3 when nothing failed but a needed check did not run.

## road build

```sh
bundle exec road build server.rb -o build/bookstore
```

Compiles the app into one program. The new file replaces the old one only when everything worked, so a failed or
interrupted build leaves you the last good program.

- `--timeout SECONDS`, or `ROAD_BUILD_TIMEOUT`, gives the compiler more than its 180 seconds (`--timeout` wins when both
  are set). A small server may need it.
- `--offline`, or `ROAD_OFFLINE=1`, refuses to download the compiler or any dependency.
- `--no-assets` skips the frontend. Otherwise an app with a frontend also gets a `build/bookstore.assets/` folder, which
  belongs with the program.
- `--no-rbs` skips automatic signatures, including those from `spin flags`. Explicit `-- --rbs DIR` still works.
  By default `road build` passes the `.rbs`
  signatures shipped by `spin-road`, `spin-off`, `spin-move` and any `--gem` that includes a `sig/` folder.
- `--allow-rack-middleware` builds even though `config.ru` uses Rack middleware, which the native program doesn't run.
  Without it, the build stops and tells you ([what to do instead](coming-from-sinatra-or-roda.md#rack-middleware)).

`road-build` is the same command.

## road setup

```sh
bundle exec road setup
```

Downloads and builds the compiler this version of Road was tested with, and tries it on a tiny program. You rarely need it,
because `road build` and `road test` do it for you. It is useful in CI, or before a train ride.

The compiler goes into `~/.cache/spin-road/spinel`, or under `XDG_CACHE_HOME`. To use your own copy, set `SPINEL_ROOT`:
Road then checks that it is the right version and never changes it. A stalled download gives up after a minute;
`GIT_HTTP_LOW_SPEED_LIMIT` and `GIT_HTTP_LOW_SPEED_TIME` change that.

Apps with accounts need OpenSSL's headers when the compiler is built: `libssl-dev` on Debian and Ubuntu, `openssl-devel` on
Fedora, `openssl@3` from Homebrew. If they were missing, `road setup` says so. Install them and run it again.

## road agents

```sh
bundle exec road agents
```

Brings Road's part of `AGENTS.md` up to date with the Road version in your bundle. Run it after you update Road,
or in an app that has no `AGENTS.md` yet. It needs no connection.

Road's part stands between `<!-- road:start -->` and `<!-- road:end -->`. Everything outside them is yours and stays as it is.
Changes you make between them are lost at the next update.

Apps made before Road 0.21 have no markers. If you never changed the file, Road replaces it. Otherwise it adds its part at the
end and leaves your text alone: remove what is now there twice.

`--check` changes nothing, and exits with 1 when Road's part is missing or old, for example in CI.

Most coding agents read `AGENTS.md`. Claude Code does too, from version 2.1.277, unless the project has a `CLAUDE.md`. In that
case add a line with `@AGENTS.md` to it.

## road doctor

```sh
bundle exec road doctor
```

Checks Ruby, the gems, the compiler, a C compiler, git and SQLite, and prints a line for each: ok, or what is missing. It
exits with 1 if anything is, and with 2 if a check itself broke. It also warns about Rack middleware that a native program won't run.
It warns too when `AGENTS.md` has text from another version of Road, which [`road agents`](#road-agents) updates.

`--json` prints one JSON document instead: a `schema` number, `ok`, and `results` with an `id`, a `status` (`pass`, `warning`,
`failure` or `skipped`), a `title`, the `evidence` and a `remedy`.

With the optional `spin-doctor` gem in the app's `Gemfile`, its checks of the project are added.
`road spin-up` makes them too, and stops when one fails.

## Gems that bring C code

Some gems, such as bcrypt, are partly written in C. Spinel needs its own version of such a gem. Name it in a `spin.toml` beside the entry file or the
`Gemfile`, and keep the usual gem in the `Gemfile` for CRuby:

```toml
[package]
name = "bookstore"
version = "0.0.1"

[dependencies]
bcrypt = { git = "https://github.com/rubyspins/spinel-bcrypt.git" }
```

`road build` then has the pinned compiler's `spin` fetch the dependencies and compile their C into
a shared cache, and links them. Fetching and compiling share the `--timeout` budget.

- **Versions:** Road and Spinoff always come from the bundle. For any other gem, `spin.toml` comes
  before `--gem`. Commit a `spin.lock` (`spin lock`) to pin exact commits.
- **Offline:** `--offline` needs a `spin.lock` and a filled cache. Run `spin lock` once online.
- **Build steps:** a package that runs its own, such as `make`, is refused without
  `--allow-native-build`. bcrypt needs none.
- **Compiler flags** go after `--`: `road build server.rb -o build/bookstore -- --no-inline-hot`.

`spin` is the pinned compiler's own: `bin/spin` in `SPINEL_ROOT`, else in
`~/.cache/spin-road/spinel/<platform>-<arch>-<revision>`.

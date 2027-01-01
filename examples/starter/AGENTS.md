<!-- road:start -->
<!-- Road's part. Write your own rules outside the two markers. -->
# Working on this app

A Road service on one SQLite database, through Spinoff. The same files run on CRuby and compile into one
native executable with Spinel.

The guides for the installed versions are on this machine: Road's in `$(bundle show spin-road)/docs/`, Spinoff's, for the
database, in `$(bundle show spin-off)/docs/`. Read the one you need instead of guessing an API or searching the source.

| To | Run or read |
| --- | --- |
| Add a table with routes and tests | `bundle exec road generate resource book title:string pages:integer` (`--html` for pages) |
| Let people sign in | `bundle exec road generate authentication` |
| Keep records private to their owner | `bundle exec road generate resource note title:string --access owner` |
| Change a table | `bundle exec road generate migration add_isbn_to_books`, then fill in the new file |
| Update the database | `bundle exec road db migrate` |
| Start the app | `bundle exec road server` |
| Write routes, forms and JSON | `docs/routing.md`, `docs/requests-and-responses.md`, and `docs/road-api.md` to look up a name |
| Write a query, an insert or a transaction | Spinoff's `getting-started.md`, and `queries.md` for lists in pages |
| Change a table that has rows | Spinoff's `migrations.md` |
| Write a test | `docs/testing.md` |
| Put the app online | `docs/deploy-many-apps.md`, then every step of `docs/launch.md` |
| Check your work | `bundle exec road verify --ruby-only` while you work, `bundle exec road verify` before you finish |

**Generated routes are open to everyone** unless you pass `--access`. Accounts don't close the routes you already have:
`docs/authentication.md` shows how.

`road verify` names the file and the next step for whatever did not pass. The full output of a test is in
`build/NAME_test-ruby.txt` and `build/NAME_test-native.txt`. `NOT RUN` is not a pass: without the compiler, run
`bundle exec road setup` first.

## Different from Rails and Sinatra

| You might write | In Road |
| --- | --- |
| `"hello"` as the last line of a route | `text "hello"` or `html "<p>hello</p>"`. A returned String sends an **empty page** |
| `render json: book, status: :created` | `status 201`, then a Hash or an Array as the last line |
| `head :no_content` | `status 204` as the last line |
| `params[:id]` | `params["id"]`: keys and values are Strings. `"/books/:id(int)"` gives the block an Integer |
| `params` for a JSON body | `json_body`, with String keys. Malformed JSON gets a 400 |
| `return` with an error | `halt 422, { error: "invalid" }` stops the route, also inside a helper |

## Rules

- Don't add gems to app code unless they compile natively. Keep every `require` literal.
- Never edit a migration that has run: add the next one. Each is a numbered file in `db/migrations/` and a
  `require_relative` line in `db/migrations.rb`. The generators write both.
- Errors are JSON with an `error` key and an explicit status: 404 `not_found`, 409 for a conflict, 422 `invalid` with
  `fields`.
- For "must be unique", add a unique index (`schema.add_index :books, :isbn, unique: true`) and turn
  `rescue Spinoff::UniqueConstraintViolation` around the insert into a 409. Don't check first and insert after: two
  requests can race. The index allows any number of NULLs, so old rows can keep NULL.
- To test an upgrade, migrate a throwaway database part way with
  `Spinoff::Migrator.run(db, Spinoff.migrations, target: 1)`, add old rows, then run the rest.
<!-- road:end -->

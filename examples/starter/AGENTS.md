<!-- road:start -->
<!-- Road's part. Write your own rules outside the two markers. -->
# Working on this app

A Road service on one SQLite database, through Spinoff. The same files run on CRuby and compile into one
native executable with Spinel.

**Start from `$(bundle show spin-road)/docs/recipes.md`:** working code, enough for most changes
(`recipes-controllers.md` if the app has `controllers/`). For a small change read only
its section, as in `sed -n '/^## Indexes/,/^## /p' FILE`. For a feature read the page. The other guides are long: open one only
for what that page lacks, and only the section you need (`grep -n '^#' FILE`). Road's are in the same folder and Spinoff's, for the
database, in `$(bundle show spin-off)/docs/`. Don't search the source or guess an API.

| To | Run or read |
| --- | --- |
| Add a table with routes and tests | `bundle exec road generate resource book title:string pages:integer` (`--html` for pages) |
| Let people sign in | `bundle exec road generate authentication` |
| Keep records private to their owner | `bundle exec road generate resource note title:string --access owner` |
| Change a table | `bundle exec road generate migration add_isbn_to_books`, then fill in the new file |
| Update the database | `bundle exec road db migrate` |
| Start the app | `bundle exec road server` |
| Change tables that have rows | `docs/recipes.md`: Tables and migrations, Indexes |
| Write a route, a query or a transaction | the same page: Routes and JSON; Check, then write |
| Let people share something, and hide it from others | the same page: Many to many, and who may see what |
| Import or export CSV, test a route or an upgrade | the same page: CSV, Tests |
| Use filters, forms, uploads, cookies or streaming | `docs/routing.md`, `docs/requests-and-responses.md` |
| Look up one name | `grep` it in `docs/road-api.md` |
| Show a list in pages | Spinoff's `queries.md` |
| Roll back | Spinoff's `migrations.md` |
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
<!-- road:end -->

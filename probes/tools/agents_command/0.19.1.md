# Working on this app

A Road service on one SQLite database, through Spinoff. The same files run on CRuby
(Rack, puma) and compile into one native executable with `road-build` (Spinel).

- Use only what the spin-road and spin-off gems document: Road's docs/road-api.md and
  docs/getting-started.md, Spinoff's README and docs/migrations.md. Don't add other gems
  to app code: they won't compile natively.
- Keep every `require` literal. A new migration is a new numbered file in
  db/migrations/ plus a `require_relative` line in db/migrations.rb. Never edit a
  migration that has run; add the next number instead.
- Errors are JSON with an `error` key and an explicit status: 404 not_found, 409 for
  a conflict, 422 invalid with `fields`. For "must be unique", add a unique index
  (`schema.add_index(:items, :sku, unique: true)`, or `t.index ..., unique: true` in
  `create_table`) and turn `rescue Spinoff::UniqueConstraintViolation` around the insert
  into a 409. The index settles races; don't check first and insert after.
- A unique index allows any number of NULLs, so rows made before a new unique column
  existed can keep NULL there.
- To test an upgrade, migrate a throwaway database part way with
  `Spinoff::Migrator.run(db, Spinoff.migrations, target: 1)`, add old rows, then run
  the rest. `Spinoff::Migrator.missing("db/migrations")` lists files the index forgot.
- Before you finish, run `bin/check`. With `SPINEL_ROOT` set, it builds and runs the test
  natively too; both runtimes must print `all checks pass`.

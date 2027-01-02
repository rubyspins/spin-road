# Inventory starter

A small Road app: items in SQLite, two routes, one migration and one test.

```sh
road spin-up                                          # install gems if needed, migrate and start, with reload
bundle exec road test                                 # the tests, on Ruby and natively
bundle exec road build server.rb -o build/inventory   # the program for your server
```

Try it while it runs:

```sh
curl -X POST -H 'content-type: application/json' -d '{"name":"Pen","quantity":3}' http://127.0.0.1:4592/items
curl http://127.0.0.1:4592/items/1
```

Both answer `{"id":1,"name":"Pen","quantity":3}`. A blank name or a negative quantity gets 422, with the fields that are wrong.

## On the server

```sh
build/inventory migrate
PORT=8080 build/inventory
```

| Variable | Default | Meaning |
| --- | --- | --- |
| `INVENTORY_DB` | `inventory.sqlite3` | The database file |
| `BIND`, `PORT` | `127.0.0.1`, `4592` | Where it listens |
| `WORKERS` | 1 | Processes that serve requests |

`build/inventory help` lists its commands, and `build/inventory doctor` checks the setup.

Commit `Gemfile.lock`, so that every build uses the same gems.

[Road's guides](https://rubyspins.org/spin-road/docs/) explain the rest.

# Run it in a container

`road new bookstore --docker` adds a `Dockerfile`. Docker and Podman both take it:

```sh
docker build -t bookstore .
docker run --rm -p 4593:4593 -v bookstore-data:/data bookstore
```

The first stage compiles the app with the compiler your version of Road was tested with. It builds that compiler the first
time and after a change to the `Gemfile`, which took 19 minutes on an old laptop. The image has only the program and the libraries it needs: no Ruby, no gems, no
compiler. It runs as the user `app`, not as root.

## Your data

SQLite keeps the database in `/data/bookstore.sqlite3`. **Without a volume on `/data`, it is lost with the container.** Let one
container at a time use the volume, and keep it on a local disk, not a network drive.

## Start and stop

The container runs `bookstore migrate`, then becomes the server. If a migration fails, the server doesn't start. To migrate by
itself, run `docker run --rm -v bookstore-data:/data bookstore bookstore migrate`.

`docker stop` sends SIGTERM, and the server finishes what it is doing ([Stopping](operations.md#stopping-sigterm)). Docker kills it
after 10 seconds, so raise `docker stop --time` if you raise `SHUTDOWN_TIMEOUT`.

For a health check, give the app a cheap route (`get("/up") { { ok: true } }`) and let your platform or proxy ask for it. The image
has no `curl`.

## Go back to an earlier version

Tag each image with its version (`docker build -t bookstore:42 .`) and run the earlier tag again. The database stays as the
newer version left it, so either keep migrations that the earlier version can live with, or restore a backup taken before the
update ([Before you launch](launch.md)).

## What it leaves out

- **Secrets.** Pass them when it runs, with `--env-file`. Anything in the `Dockerfile` or copied into the image can be read by whoever has it.
- **Files the app reads while it runs**, other than its views: copy them in the second stage with a `COPY` line of your own.
- **A frontend.** `--docker` and `--ci` don't work together with `--frontend` yet.
- **HTTPS.** Put a proxy in front.

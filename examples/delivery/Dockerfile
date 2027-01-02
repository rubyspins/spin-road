# Compiles the app in one stage; the image has only the program and the libraries it needs.
#
#   docker build -t inventory .
#   docker run --rm -p 4593:4593 -v inventory-data:/data inventory
#
# The database is in /data: without a volume there, it is lost with the container.
# Podman takes the same commands.
FROM docker.io/library/ruby:4.1-trixie AS build
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev libssl-dev
WORKDIR /app
COPY Gemfile Gemfile.lock* ./
# The compiler is built once, and again when the Gemfile changes.
RUN bundle install && bundle exec road setup
COPY . .
RUN bundle exec road build server.rb -o build/inventory

FROM docker.io/library/debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 libssl3t64 \
  && rm -rf /var/lib/apt/lists/* \
  && useradd --uid 10001 --no-create-home app \
  && install -d -o app -g app /data
COPY --from=build /app/build/inventory /usr/local/bin/inventory
USER app
WORKDIR /data
ENV BIND=0.0.0.0 PORT=4593 INVENTORY_DB=/data/inventory.sqlite3
VOLUME /data
EXPOSE 4593
# Migrates, then becomes the server, so that docker stop reaches it and it stops gracefully.
CMD ["sh", "-c", "inventory migrate && exec inventory"]

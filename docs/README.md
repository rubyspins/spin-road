# Spin Road Documentation

New to Road? Read the first two in order. The others stand on their own, so take them when you need them.

## Start here

- [Getting Started](getting-started.md): from an empty folder to a program you can copy to a server
- [Build a booking app](guide.md): tables, pages, access rules, and two people wanting the last seat

## Build

- [Recipes](recipes.md): one page of working code for routes, JSON, queries, transactions, migrations, CSV and tests. An app
  with controllers has [its own](recipes-controllers.md)
- [Routing](routing.md): routes, `on`, `mount`, filters, errors, CORS, rate limits, and `on: :loop`
- [Controllers](controllers.md): `resources`, `before_action`, `params.expect` and `render`, as in Rails
- [Requests and responses](requests-and-responses.md): params, JSON, uploads, cookies, files, streaming, forms, and i18n
- [Lists in pages](pagination.md): numbered pages, long feeds, and links that keep the search
- [Time zones and text](time-and-text.md): local times, "3 hours ago", shortened and wrapped text
- [Caching](caching.md): conditional `304`, static cache, HTML page cache, gzip, and event-loop lookups
- [Live pages](live-pages.md): Server-Sent Events, WebSockets, broadcasts, and Action Cable
- [Workers and commands](workers-and-commands.md): `Server#every`, `Road::Worker`, and a CLI for your binary
- [Testing](testing.md): test routes in process on CRuby and Spinel
- [Accounts and sign-in](authentication.md): let people sign up and sign in, or bring them over from a Rails app
- [Sessions](sessions.md): remember who someone is, refuse forged forms, and sign them out for good
- [Coming from Sinatra or Roda](coming-from-sinatra-or-roda.md): what matches, what differs, and what replaces Rack middleware
- [App API](road-api.md): quick one-line reference for every helper
- [The road command](road-cli.md): everything `road` can do
- [An outbox](../examples/outbox/README.md): send the email or call the webhook without ever losing one

## Put it online

- [Deploying](deploy-many-apps.md): one program, one service and one database file for each app
- [Before you launch](launch.md): who may open what, settings, HTTPS, backups, and what to try from outside
- [Run it in a container](containers.md): an image with only the native program, your data, and going back
- [Running the server](operations.md): how it starts, stops, restarts and copes with slow requests

## Look up

- [The 1.x contract](contract.md): what will stay the same from 1.0 on, and how each promise is checked
- [Benchmarks](benchmarks.md): Road next to Rails, Sinatra, Hanami and Roda
- [Developing Road](../DEVELOPING.md): for working on Road itself

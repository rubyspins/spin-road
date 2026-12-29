# Spin Road Documentation

New to Road? Read the first two in order. The others stand on their own, so take them when you need them.

## Start here

- [Getting Started](getting-started.md): from an empty folder to a program you can copy to a server
- [Build a booking app](guide.md): tables, pages, access rules, and two people wanting the last seat

## Build

- [Accounts and sign-in](authentication.md): let people sign up and sign in, or bring them over from a Rails app
- [Sessions](sessions.md): remember who someone is, refuse forged forms, and sign them out for good
- [App API](road-api.md): every route option and helper, and how they compare with Sinatra and Roda
- [The road command](road-cli.md): everything `road` can do
- [An outbox](../examples/outbox/README.md): send the email or call the webhook without ever losing one

## Put it online

- [Deploying](deploy-many-apps.md): one program, one service and one database file for each app
- [Running the server](operations.md): how it starts, stops, restarts and copes with slow requests

## Look up

- [The 1.x contract](contract.md): what will stay the same from 1.0 on, and how each promise is checked
- [Benchmarks](benchmarks.md): Road next to Rails, Sinatra, Hanami and Roda
- [Developing Road](../DEVELOPING.md): for working on Road itself

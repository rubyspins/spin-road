# Spin Road Documentation

Plain-Markdown documentation for the `spin-road` gem.

- [Getting Started](getting-started.md) — install, a first app, running it on CRuby, building the native binary, and the migrate/serve entry
- [Guide](guide.md) — one app from `road new` through routes, a migration, views, a booking operation, 401/403/404/409 and a restart
- [The 1.x contract](contract.md) — what is stable, on which runtime, checked by which probe; supported versions; gates; upgrading
- [The road command](road-cli.md) — `road new`, `road generate migration`, `road build`, `road test` and `road doctor`
- [App API](road-api.md) — routes, request and response helpers, filters, handlers, CORS, uploads, and the Sinatra and Roda comparison
- [Accounts and sign-in](authentication.md) — `road generate authentication`: sign-up, sign-in, passwords, and what to check before deploying
- [Sessions](sessions.md) — signed cookies or server-side sessions in SQLite: renewal, expiry, login rotation, logout, and revocation
- [Deploying many apps](deploy-many-apps.md) — `road-build`, one systemd unit, port and SQLite file per app, uploads, and measured memory
- [Running the server](operations.md) — readiness, graceful stop and its deadline, restarts, crashed workers, and jobs
- [A transactional outbox](../examples/outbox/README.md) — work recorded with the change that needs it and delivered after commit by a worker, at least once, with leases and retries
- [Benchmarks](benchmarks.md) — Road against Rails, Sinatra, Hanami and Roda
- [Developing Spin Road](../DEVELOPING.md) — layout, toolchain, parity probes, and releases

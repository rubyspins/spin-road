# Accounts and sign-in

```sh
road generate authentication   # in an app made by road new
road db migrate && road test
```

This adds pages to sign up, sign in, sign out and change the password, as code your app owns. `--no-sign-up`
leaves out the public sign-up page. Create accounts from the command line in either case; the password is
typed, or read from standard input:

```sh
bundle exec ruby server.rb create-account ada@example.com
build/shop create-account ada@example.com                   # the same, natively
```

## Close your pages

**Your existing routes stay open.** Only `/account` needs a sign-in. Close others in `app.rb`, by prefix:

```ruby
before("/orders") { Authentication.require_sign_in }
```

`Authentication.account` is the signed-in `Account`, or `nil`. Being signed in says who someone is, not what
they may do: check that a record belongs to the account before showing it.

## Coming from Rails

People can keep their passwords: `road/bcrypt` checks the digests of `has_secure_password`. At someone's next
sign-in, the app replaces theirs with one of Road's own.

1. Add `gem "bcrypt", "~> 3.1"` to the `Gemfile`, and `bcrypt` to [`spin.toml`](road-cli.md#gems-that-bring-c-code)
   for native builds.
2. Add `require "road/bcrypt"` below `require "road/password"` in `app.rb`.
3. Copy each user's address and `password_digest` to `accounts`. Addresses there are unique whatever their letter case.

A refused sign-in then takes about twice as long: it does the work of both kinds of digest, so that the time does not
tell whether an account exists or which kind it has. Once no digest in `accounts` starts with `$2`, undo steps 1 and 2.

## Before you deploy

- **HTTPS.** Browsers send the cookie over HTTPS and to `localhost` only. For plain HTTP on another address in
  development, set `SECURE_COOKIES=0`.
- **Behind a CDN** or another proxy with a public address, all visitors share one sign-in limit: `client_ip` sees
  through proxies on this machine or a private network only. Pass `by:` to `rate_limit` there.
- **Limits are per process** and start again when it restarts: 10 tries in 3 minutes per visitor and 50 per
  address. Many failed tries can keep an address from signing in for up to 3 minutes.
- **Sign-up is open to anyone** and shows whether an address has an account. It does not confirm the address.

## What it does

| Threat | Answer |
| --- | --- |
| Stolen database | Passwords are PBKDF2 digests, and session cookies are stored as digests |
| Stolen cookie | `HttpOnly`, `Secure`, `SameSite=Lax`. Signing out ends the session on the server, and changing the password ends all of them |
| A session planted before sign-in | Signing in gives the session a new identifier |
| Forged forms | `same_origin_writes` and `csrf_protection` |
| Guessed passwords | The limits above, and at least 12 characters |
| Finding out who has an account | Sign-in gives the same answer, after the same work, for an unknown address and a wrong password |
| Redirects to another site | Only local paths are followed after sign-in |

Not included: resetting a forgotten password, confirming addresses, two-factor sign-in and social sign-in.
An app on PostgreSQL needs [another session store](sessions.md).

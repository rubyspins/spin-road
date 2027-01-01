# Accounts and Sign-in

Sooner or later an app needs to know who is using it. Road can write that part for you: pages to sign up, sign in, sign
out and change the password. They become ordinary files in your app, so you can read them, restyle them and change how they
work.

## Add accounts

In an app made by `road new`:

```sh
bundle exec road generate authentication
bundle exec road db migrate
bundle exec road test
```

Start the app with `road spin-up` and open `/sign-up` to make the first account.

If you don't want strangers to sign up, add `--no-sign-up` to the first command, and create accounts yourself. It asks for
the password:

```sh
bundle exec ruby server.rb create-account ada@example.com
build/shop create-account ada@example.com                   # the same, natively
```

## Forgotten passwords

```sh
bundle exec road generate password-reset
bundle install
bundle exec road db migrate
```

This adds a "Forgot your password?" link to the sign-in page. It emails people a link to choose a new password, which works
once, for 15 minutes. While you develop, no email is sent: open the files in `tmp/mail` instead, or
[look at every email](#look-at-the-emails) at once.

To send real email, set these where the app runs:

| Variable | Example |
| --- | --- |
| `SMTP_HOST` | `smtp.example.com` |
| `SMTP_USER`, `SMTP_PASSWORD` | what your mail service gave you |
| `MAIL_FROM` | `Bookstore <hello@example.com>` |
| `BASE_URL` | `https://example.com`, which the links start with |
| `SMTP_PORT`, `SMTP_SECURITY` | `587` and `starttls` unless you say otherwise. For port 465, use `tls` |

The server sends email in the background, and tries a failed one again, five times in all. Only `server.rb` does this: with
`config.ru` under Puma, call `Jobs.work` every second from a process of your own.

To run other jobs in the background, add their handlers to `jobs.rb`. Keep them all there: a worker fails a job it has no
handler for. For the same reason, the command refuses an app that already uses `spin-jobs`.

The email comes from [spin-mail](https://github.com/rubyspins/spin-mail) and waits in
[spin-jobs](https://github.com/rubyspins/spin-jobs). `bin/check` names both for native tests. Do the same when you build:

```sh
bundle exec road build server.rb -o build/shop --gem spin-jobs --gem spin-mail
```

To send other email from your app, call `Mailer.deliver` in `mailer.rb`.

### Look at the emails

```sh
bundle exec road emails
```

This writes every email your app sends to `build/emails.html`. Open it in a browser. Your own code makes the emails, for a made-up
account on a temporary database: the links look real and lead nowhere, and nothing is sent. `--print` shows them in the terminal.

To see an email you added, name it in `test/email_previews.rb`:

```ruby
EmailPreviews.add("order shipped") { |account| OrderEmail.deliver(account) }
```

It is a command and not a page of the app, so there is nothing to close in production.

## Confirmed addresses

```sh
bundle exec road generate email-confirmation
bundle exec road db migrate
```

Run this after `road generate password-reset`, which sets up email. New accounts then get a link that confirms their address.
It works for 24 hours, for people who are signed in to that account. An account whose address changes has to confirm the new
one: call `EmailConfirmation.ask(account)` there.

Nothing is closed to people who have not confirmed, and accounts you already have count as not confirmed. To close pages to
them, use this in `app.rb`:

```ruby
before("/orders") { EmailConfirmation.require_confirmed }
```

## Two-factor sign-in

```sh
bundle exec road generate two-factor
bundle install
bundle exec road db migrate
```

This lets people protect their account with an authenticator app on their phone. They turn it on from their account page, and
type a code from the app after their password from then on. It is off for everyone else.

- Turning it on, or off, needs the password. Turning it on signs out their other devices.
- Each code works once, and five wrong ones in five minutes are the limit. That counts in each server process.
- They get ten recovery codes, which work once each when the phone is lost.
- A [new password by email](#forgotten-passwords) doesn't get around it: signing in still needs a code.

When someone has lost the recovery codes too, make sure it is them, then turn it off:

```sh
bundle exec ruby server.rb turn-off-two-factor ada@example.com
```

The database holds the secrets behind the codes in readable form, since checking a code needs them, so look after your backups.
The key is shown as text to type in. To draw a QR code instead, give the `uri` in `views/two_factor/setup.erb` to a QR code gem.

If you sign people in from code of your own, ask for a code there too, as `routes/session.rb` does.

The codes come from [spin-totp](https://github.com/rubyspins/spin-totp). `bin/check` names it for native tests. Do the same
when you build, with `--gem spin-totp`.

## Close your pages

**The pages you already have stay open to everyone.** Only `/account` asks for a sign-in, because Road can't know which of
your pages are private. Tell it in `app.rb`. This closes everything under `/orders`:

```ruby
before("/orders") { Authentication.require_sign_in }
```

In a route, `Authentication.account` is the person's `Account`, or `nil` when nobody is signed in.

Signing in tells you who someone is, not what they may see. If Ada opens `/orders/7`, check that order 7 is hers before you
show it.

For new records, `road generate resource note title:string --access owner` writes all of this for you, tests included.
[Who may use it](road-cli.md#road-generate-resource) lists the choices.

## Coming from Rails

Nobody has to choose a new password when you move an app from Rails. `road/bcrypt` can check the passwords that
`has_secure_password` stored. The first time someone signs in, the app replaces the old digest with one of Road's own, and
they never notice.

1. Add `gem "bcrypt", "~> 3.1"` to the `Gemfile`, and `bcrypt` to [`spin.toml`](road-cli.md#gems-that-bring-c-code)
   for native builds.
2. Add `require "road/bcrypt"` below `require "road/password"` in `app.rb`.
3. Copy each user's address and `password_digest` to `accounts`. Addresses there are unique whatever their letter case.

A refused sign-in then takes about twice as long. That is on purpose: Road does the work for both kinds of password every
time, so nobody can learn from the delay whether an account exists.

When no digest in `accounts` starts with `$2` any more, everyone has moved over, and you can undo steps 1 and 2.

## Before you deploy

- **Use HTTPS.** Browsers send the sign-in cookie over HTTPS and to `localhost` only. For plain HTTP on another address in
  development, set `SECURE_COOKIES=0`.
- **Know the limits on guessing.** In 3 minutes, a visitor gets 10 tries and an account gets 50. Each process counts for
  itself and forgets when it restarts. Someone who keeps guessing at an account can lock its owner out for up to 3 minutes.
- **Behind a CDN**, all visitors look like one, and share one limit. Road sees through proxies on the same machine or a
  private network, but not through one with a public address. Pass `by:` to `rate_limit` to tell visitors apart.
- **Sign-up is open to anyone.** It tells them when an address already has an account. It checks that the address is
  really theirs only if you add [confirmed addresses](#confirmed-addresses).

[Before you launch](launch.md) lists the rest: settings, HTTPS and backups.

## What protects your users

| If someone… | Road… |
| --- | --- |
| steals the database | keeps only digests in it, of passwords (PBKDF2) and of session cookies |
| goes after the cookie | sets `HttpOnly`, `Secure` and `SameSite=Lax`. Signing out ends the session on the server, and changing the password ends all of them |
| plants a session before sign-in | gives the session a new identifier at sign-in |
| sends a form from another site | refuses it ([how](sessions.md#forms-from-other-sites)) |
| guesses passwords | applies the limits above, and asks for at least 12 characters |
| tries to find out who has an account | answers a sign-in with an unknown address just as it answers a wrong password, and as slowly. Asking for a new password looks the same for every address |
| gets hold of an old password link | refuses it once it was used, after 15 minutes, or when the password has changed since. The database keeps only a digest of it |
| floods someone with password emails | sends an address 3 in 15 minutes at most |
| sends a link that leads elsewhere after sign-in | follows only addresses inside your app |

[Confirmed addresses](#confirmed-addresses) and [two-factor sign-in](#two-factor-sign-in) are commands of their own. Signing in with
another service is left for you to add. An app on PostgreSQL also needs [another session store](sessions.md#other-backends).

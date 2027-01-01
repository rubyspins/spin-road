# Before You Launch

Go through this list before you give people the address of your app. It assumes one Linux server with systemd and nginx, set up as in
[Deploying](deploy-many-apps.md), and an app called `bookstore`.

**If you are a coding agent:** ask before you touch a server, a domain or a database that is in use, and before anything that
costs money. Never print a secret or commit one.

## 1. The app is ready

```sh
bundle exec road verify
bundle exec road routes
```

`road verify` must pass, natively too. Then read the list of routes, and ask of each one who may open it. **A route is open to everyone
until you close it**, and that includes the ones `road generate resource` wrote without `--access`.
[Close your pages](authentication.md#close-your-pages) shows how. Remove the sample `/items` routes if you don't use them.

- People can sign up? Read [what to know about accounts](authentication.md#before-you-deploy), and consider
  [confirmed addresses](authentication.md#confirmed-addresses).
- The app sends email? Look at each one with `bundle exec road emails`.
- Your own forms change something? Turn on [both checks against forged forms](sessions.md#forms-from-other-sites).
- A public form can be flooded? Give it a [rate limit](routing.md#rate-limiting-roadrate_limit).

## 2. The settings

Put secrets in a file that only root can read, and not in the unit:

```ini
# /etc/bookstore.env, with chmod 600
BASE_URL=https://bookstore.example.com
SMTP_HOST=smtp.example.com
SMTP_USER=...
SMTP_PASSWORD=...
MAIL_FROM=Bookstore <hello@bookstore.example.com>
```

Add `EnvironmentFile=/etc/bookstore.env` under `[Service]`. Leave out the email lines if the app sends none.

| Setting | Get it right, because |
| --- | --- |
| `BOOKSTORE_DB` | It must be in `/var/lib/bookstore`. Anywhere else, the unit can't write or the data is lost |
| `BASE_URL` | Links in emails start with it |
| `SESSION_SECRET` | Only for an app that calls `sessions secret:`. Make one with `openssl rand -hex 32`. A new one signs everybody out |
| `BIND` | Leave it alone. The app then answers nginx only, and not the internet |
| `SECURE_COOKIES` | Leave it out. `0` is for development |

## 3. HTTPS

nginx takes care of HTTPS and passes requests on:

```nginx
server {
  listen 80;
  server_name bookstore.example.com;
  return 301 https://$host$request_uri;
}

server {
  listen 443 ssl;
  server_name bookstore.example.com;
  ssl_certificate     /etc/letsencrypt/live/bookstore.example.com/fullchain.pem;
  ssl_certificate_key /etc/letsencrypt/live/bookstore.example.com/privkey.pem;

  location / {
    proxy_pass http://127.0.0.1:18080;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
  }
}
```

The three headers matter. Without them, forms can be refused as coming from another site, and all your visitors share one rate limit.
For Server-Sent Events, add [these lines](operations.md#nginx-buffering).

## 4. Backups

The database is one file, but don't copy it with `cp` while the app runs: you can miss the newest rows. SQLite makes a complete copy:

```sh
#!/bin/sh
# /etc/cron.daily/bookstore-backup, with chmod 755
set -eu
umask 077
mkdir -p /var/backups/bookstore
sqlite3 /var/lib/bookstore/bookstore.sqlite3 "VACUUM INTO '/var/backups/bookstore/$(date +%Y-%m-%d-%H%M%S).sqlite3'"
find /var/backups/bookstore -name '*.sqlite3' -mtime +14 -delete
```

Send the copies to another machine as well: a backup on the same disk goes down with it. Keep them as private as the
database itself.

**Restore one before you launch.** To try it, open a copy on your own machine:

```sh
sqlite3 2027-01-01-030000.sqlite3 "PRAGMA integrity_check"     # ok
BOOKSTORE_DB=2027-01-01-030000.sqlite3 bundle exec road server
```

On the server, as root:

```sh
systemctl stop bookstore
cd /var/lib/bookstore
mkdir before-restore
mv bookstore.sqlite3* before-restore/    # -wal and -shm too: an old one damages the restored database
cp /var/backups/bookstore/2027-01-01-030000.sqlite3 bookstore.sqlite3
chown --reference=before-restore/bookstore.sqlite3 bookstore.sqlite3    # or the app can't open it
systemctl start bookstore
```

## 5. Look at it from outside

From another computer:

```sh
curl -sI http://bookstore.example.com/ | head -3        # 301, to https
curl -si https://bookstore.example.com/ | head -20      # 200, or what your first page answers
curl -si https://bookstore.example.com/orders           # a page you closed: not its contents
curl -m 5 http://bookstore.example.com:18080/           # must fail: only nginx is public
```

Then, in a browser:

- Sign up with a real address. The email arrives, and its link opens your site.
- Sign in as somebody else and open the first person's record by its address. You must not see it.
- Run `systemctl restart bookstore`. You are still signed in, and the data is still there.

## 6. Afterwards

- `journalctl -u bookstore -f` shows errors as they happen. [`log_requests`](routing.md#request-logging-and-request-ids) adds a line for each request.
- Let a monitor open one page every few minutes and tell you when it fails.
- Before a deploy with a migration, run the backup script. Keep the previous program too, so that you can go back:
  [Upgrading and restoring](https://github.com/rubyspins/spinoff/blob/main/docs/recovery.md) explains when that is safe.

---
layout: default
title: Sites
nav_order: 3
---

# Manage WordPress sites

## Overview

Every site lives at `/home/<user>/webapps/<name>/` and is owned by its
system user (`<user>:<user>`, never `www-data`). **`<name>` is the stable
application slug** passed via `--name` at create time — it never changes.
The domain (a separate network property, `ServerName`) can be updated
independently with `site-set-domain.sh` without moving anything on disk.
PHP runs in a per-user PHP-FPM pool as that same user, so one site's PHP
process can't read another site's files. The `site-*` scripts in `site/`
are the operator-facing wrappers around create, delete, switch PHP
version, resize the FPM pool, add or change TLS, and change the domain.

All scripts must be run with `sudo`. All accept `--dry-run` to preview
the actions without touching the system.

## Create a site

The workhorse. Provisions docroot, MariaDB database + user, PHP-FPM pool,
Apache vhost, and downloads WordPress core. `--name` is **required** and
is the stable app slug that names the docroot dir, DB, cache keys and log
files.

Simple HTTP site (default user `litesoup`, default PHP, no TLS):

```bash
sudo bash site/site-create.sh --name=myapp --domain=example.test
```

This creates `/home/litesoup/webapps/myapp/` with `ServerName example.test`.

HTTPS via Let's Encrypt (domain must already point at this server):

```bash
sudo bash site/site-create.sh \
  --name=myapp \
  --domain=example.com \
  --tls=letsencrypt \
  --email=admin@example.com
```

Self-signed cert for local development:

```bash
sudo bash site/site-create.sh \
  --name=myapp \
  --domain=dev.local \
  --tls=self-signed
```

Pick a specific PHP version:

```bash
sudo bash site/site-create.sh \
  --name=myapp \
  --domain=legacy.example.com \
  --php=8.3
```

Custom user for per-client isolation (the user is created if missing):

```bash
sudo bash site/site-create.sh \
  --name=clientco \
  --domain=clientco.com \
  --user=clientco \
  --tls=letsencrypt \
  --email=ops@example.com
```

> **WP-Cron:** WordPress sites are created with `DISABLE_WP_CRON=true`. Only
> sites owned by the default user `litesoup` get a system cron entry; with a
> custom `--user`, add one yourself or scheduled posts and tasks will not run.

When the script finishes it prints the install URL, e.g.
`http://example.test/wp-admin/install.php`.

## Import an existing site

Use `site-import.sh` to move a WordPress site here when its files are in a Git
repository. It also needs a database dump (`.sql` or `.sql.gz`) and the old URL.

```bash
sudo bash site/site-import.sh --name=example --domain=example.com \
  --git-repo=git@github.com:org/repo.git \
  --db-dump=./example.sql.gz --old-url=https://old.example.com \
  --table-prefix=wp_ --tls=letsencrypt --email=ops@example.com
```

Pass `--table-prefix`. Without it the script guesses from the first table in the
dump, and guesses wrong when that name has more than one underscore, such as
WooCommerce's `wp_actionscheduler_actions`.

If the files are not in Git, create the site and copy them: see
[Moving from Ubuntu 24.04 to 26.04](install.md#moving-from-ubuntu-2404-to-2604).
The same steps work between any two servers.

The script creates the system user, MariaDB database + user, PHP-FPM pool,
Apache vhost, and imports your content. Run `site-import.sh --help` for all
available flags.

## Switch PHP version

Use `site-set-php.sh` when you want to test a plugin against a different
PHP version, or when an existing PHP version reaches end of life and you
need to roll a site forward.

```bash
sudo bash site/site-set-php.sh --domain=example.com --php=8.3
```

The script reads the site's owner, docroot, and TLS mode from the
existing Apache vhost, ensures a per-user pool exists for the new
version (creating it if this is the first site on that owner+version),
re-renders the vhost so its FPM handler points at the new socket, then
runs `apachectl configtest` and reloads Apache. It does not touch the
database, docroot, or `wp-config.php`.

The pool tier of the old version carries over to the new pool, so a
production-sized pool stays production-sized after the switch.

## Resize PHP-FPM pool tier

Pool tier controls how many PHP worker processes a pool can spawn. Tier
is **per user + per PHP version**, not per site, so all sites that share
a pool share the tier.

```bash
sudo bash site/site-set-tier.sh \
  --user=litesoup --version=8.3 --tier=medium
```

| Tier   | Children | Process manager | Use it for                       |
|--------|----------|-----------------|----------------------------------|
| small  | 5        | ondemand        | low-traffic sites, dev, staging  |
| medium | 20       | dynamic         | normal production sites          |
| large  | 50       | dynamic         | high-traffic production sites    |

`medium` is the default. `small` is the cheapest at idle (`ondemand` lets
workers exit when no requests arrive). `medium` and `large` use `dynamic` so a
warm pool of workers is always ready.

Re-running with the current tier is a no-op.

## Add or change TLS

If you created a site as HTTP-only and now want HTTPS, use
`site-set-tls.sh`. No DB, docroot, or WordPress changes — just certs
and the vhost.

Add Let's Encrypt to an existing HTTP site:

```bash
sudo bash site/site-set-tls.sh \
  --domain=example.com \
  --tls=letsencrypt \
  --email=admin@example.com
```

Switch to a self-signed cert:

```bash
sudo bash site/site-set-tls.sh \
  --domain=dev.local \
  --tls=self-signed
```

Drop TLS back to HTTP-only:

```bash
sudo bash site/site-set-tls.sh --domain=example.com --tls=none
```

## Change a site's domain

Because the on-disk identity (`--name`) is decoupled from the domain, you
can move a site to a new domain without moving or renaming anything on
disk. `site-set-domain.sh` updates only the Apache `ServerName`, the TLS
cert (re-issued for the new domain), and the WordPress `siteurl`/`home`
in the database — it never touches the docroot, git remotes, backup
paths, or log paths.

```bash
sudo bash site/site-set-domain.sh \
  --name=myapp \
  --new-domain=example.com \
  --tls=letsencrypt \
  --email=admin@example.com
```

Identify the site by its app `--name`, or fall back to `--domain=OLD` for
sites created before the `--name` flag existed. Omit `--tls` to preserve
the site's current TLS mode for the new domain.

## Set up Git webhook auto-deploy

Use `site-set-webhook.sh` to configure automatic deployments from a Git
repository. Every time you push to the configured branch, the server pulls
the latest code automatically.

```bash
sudo bash site/site-set-webhook.sh --name=myapp
```

The script configures a webhook endpoint and creates a systemd service that
runs `git pull` on the docroot when triggered. The webhook URL is printed
after setup — add it to your Git provider.

> **GitHub:** the endpoint compares the secret as plain text, while GitHub sends
> an HMAC signature, so GitHub requests are rejected with 403. GitLab sends the
> secret itself and is not affected.

## Delete a site

```bash
sudo bash site/site-delete.sh --domain=example.com
```

This removes the docroot, the Apache vhost, and revokes the
Let's Encrypt cert (if any). It keeps the system user and the per-user
FPM pool — other sites may still be using them.

> **Heads up:** `site-delete.sh` does **not** drop the database by
> default. The script logs a warning telling you the DB was kept. Pass
> `--purge-db` to drop the database and DB user as well:
>
> ```bash
> sudo bash site/site-delete.sh --domain=example.com --purge-db
> ```

If you used a non-default user, pass it through:

```bash
sudo bash site/site-delete.sh --domain=clientco.com --user=clientco --purge-db
```

## Idempotency

Every `site-*` script is safe to re-run. Re-running `site-create.sh`
against an existing site heals a half-installed site without rotating
the WP cache salt or the DB password. Re-running `site-set-php.sh`,
`site-set-tier.sh`, or `site-set-tls.sh` with the current value is a
no-op. Use `--dry-run` on any script to see exactly what would change.

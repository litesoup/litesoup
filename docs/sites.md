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

> **WP-Cron:** WordPress sites are created with `DISABLE_WP_CRON=true`, and the
> crontab of the site's user runs due events every 30 minutes with the site's own
> PHP version. The log is `/var/log/wp-cron/<name>.log` for sites of `litesoup`,
> and `~/logs/wp-cron/<name>.log` in the home of a custom user.
>
> Before v0.12.1, sites with a custom `--user` got no cron entry, so scheduled
> posts and tasks did not run. Update the runner, then add the entry (pick your
> own minutes):
>
> ```bash
> sudo install -m 0755 install/wp-cron-runner.sh /opt/litesoup/wp-cron-runner.sh
> sudo crontab -u clientco -e
> # 12,42 * * * * /opt/litesoup/wp-cron-runner.sh clientco
> ```

When the script finishes it prints the install URL, e.g.
`http://example.test/wp-admin/install.php`.

### Laravel and other PHP apps

Create a site from your Laravel repository in one command:

```bash
sudo bash site/site-create.sh \
  --name=myapp \
  --domain=example.com \
  --user=myapp \
  --framework=laravel \
  --git-repo=https://github.com/org/myapp.git \
  --tls=letsencrypt \
  --email=admin@example.com
```

This clones the repository and runs `composer install --no-dev`. If the app has
no `.env`, it is made from `.env.example` with the database login,
`APP_ENV=production` and `APP_DEBUG=false`. The script then creates the app key
and the storage link. It does not run your migrations: check `.env`, then use the
`artisan migrate` command printed at the end.

- For a private repository, see [Private repositories](#private-repositories).
- Without `--git-repo`, `--framework=laravel` starts a new Laravel project and
  runs its migrations.
- `--framework=generic` clones the repository (if you pass one) and leaves the
  rest to you.

Apache serves the `public/` folder for both. The database login is saved in
`/etc/litesoup/db/<database>.env`, readable by root only. The end of the output
shows the exact path.

If the first run stops half way, for example because the network fails, run the
same command again. It continues the setup.

### Private repositories

The site user needs an SSH key that your Git provider accepts. Create the user
first. `--ssh-key` is your own public key, for SFTP access:

```bash
sudo bash site/site-create-user.sh --name=myapp --ssh-key="ssh-ed25519 AAAA..." --no-site
```

Then create a deploy key for that user and print its public part:

```bash
sudo -H -u myapp ssh-keygen -t ed25519 -N "" -f /home/myapp/.ssh/id_ed25519
sudo cat /home/myapp/.ssh/id_ed25519.pub
```

Add the printed line to the repository as a read-only deploy key. Then run
`site-create.sh` with `--user=myapp` and the SSH address, for example
`--git-repo=git@github.com:org/myapp.git`. The script saves the host key of the Git
server on first use, so later pulls and webhooks work too.

## Import an existing site

Use `site-import.sh` to move a WordPress site here when its files are in a Git
repository. It also needs a database dump (`.sql` or `.sql.gz`) and the old URL.

```bash
sudo bash site/site-import.sh --name=example --domain=example.com \
  --git-repo=git@github.com:org/repo.git \
  --db-dump=./example.sql.gz --old-url=https://old.example.com \
  --table-prefix=wp_ --tls=letsencrypt --email=ops@example.com
```

The script reads the table prefix from the dump. Pass `--table-prefix` to set it
yourself. Leave `wp-config.php` out of the repository: if there is one, the script
keeps its database login, which belongs to the old server.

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

## 6G firewall

Add `--waf` to `site-create.sh` to block common exploit scans, bad bots and spam
referers in Apache, over HTTP and HTTPS:

```bash
sudo bash site/site-create.sh --name=myapp --domain=example.com --waf
```

Blocked requests get 403. `/wp-admin/` and `/wp-json/` are exempt. The rules also
block these, so check them before you use `--waf` for an API or a Laravel app:

- curl, wget, `python-requests` and other script clients
- the methods PUT, PATCH and DELETE
- query strings with words such as `config`, `system`, `exec` or `sleep`

To add the firewall to an existing site, copy the rules, then apply them by running
`site-set-tls.sh` with the site's current TLS mode (`--email` is needed for
`letsencrypt`):

```bash
sudo mkdir -p /etc/apache2/litesoup-waf.d
sudo cp templates/apache/waf-6g.conf /etc/apache2/litesoup-waf.d/example.com.conf
sudo bash site/site-set-tls.sh --domain=example.com --tls=letsencrypt --email=admin@example.com
```

`--waf` sites created before HTTPS was covered need only the last command.

To switch it off:

```bash
sudo rm /etc/apache2/litesoup-waf.d/example.com.conf
sudo systemctl reload apache2
```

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
cert (re-issued for the new domain), the WordPress `siteurl`/`home`
in the database, and the Git webhook — it never touches the docroot, git remotes, backup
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

With Let's Encrypt, point the DNS of the new domain at the server first, and
always pass `--email`, also when the site already uses Let's Encrypt. If the
certificate fails, nothing is switched: the old domain keeps working and you can
run the command again. The new domain must not belong to another site on the
server.

The 6G firewall (`--waf`) stays on. A Git webhook moves to the new domain with the same port, secret, branch and
post-deploy command. If the URL at your Git provider contains the server's IP,
it stays the same; if it contains the old domain, update it.

## Set up Git webhook auto-deploy

Use `site-set-webhook.sh` to configure automatic deployments from a Git
repository. Every time you push to the configured branch, the server pulls
the latest code automatically.

```bash
sudo bash site/site-set-webhook.sh --name=myapp
```

The script prints the webhook URL and secret. Add both to your Git provider and
choose push events. GitHub, Gitea and Forgejo sign each request with the secret;
GitLab sends it as a token. Requests without a valid signature or token get 403.
Requests over 10 MB are refused.

Each site has its own port, so the repository can have any name. If the firewall
is on, open that port: `sudo ufw allow PORT/tcp`.

A push to the tracked branch gets the answer 202, and then `git pull` and your
`--post-deploy` command run as the site user. See the result with
`journalctl -u litesoup-webhook@example.com`.

> **Webhooks set up with 0.11.0 or older never worked.** Run `site-set-webhook.sh`
> again for each site. Pass `--secret` to choose the secret, otherwise a new one
> is made. The port may change, so update the URL at your Git provider too.

## Delete a site

```bash
sudo bash site/site-delete.sh --domain=example.com
```

This removes the docroot, the Apache vhost, the WP-Cron entry and the Git webhook, and revokes the
Let's Encrypt cert (if any). If you opened a firewall port for the webhook, close
it: `sudo ufw delete allow PORT/tcp`. It keeps the system user and the per-user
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
the WP cache salt, the Laravel app key or the DB password. Re-running `site-set-php.sh`,
`site-set-tier.sh`, or `site-set-tls.sh` with the current value is a
no-op. Use `--dry-run` on any script to see exactly what would change.

---
layout: default
title: Install
nav_order: 2
---

# Install litesoup

Get a working WordPress stack on a fresh Ubuntu 24.04 or 26.04 server in about 10 to 15 minutes. One script, sane defaults, no surprises.

## Requirements

- **Ubuntu 24.04 LTS or 26.04 LTS.** The installer checks and refuses to run elsewhere. Support for 26.04 is new: it is tested in containers, not yet on a production server. Do not upgrade a litesoup server in place: see [Moving from Ubuntu 24.04 to 26.04](#moving-from-ubuntu-2404-to-2604).
- **Root SSH access.** You'll run the script as `root` (or via `sudo`).
- **A working SSH key on the host.** This only matters if you later pass `--no-password-auth` to `harden-ssh.sh`. The default install keeps password SSH on, so you won't lock yourself out — but adding a key now is still a good idea.
- **1 GB RAM minimum.** 2 GB or more is more comfortable. The installer auto-tunes Redis based on what's available.

## One-line install

```bash
curl -fsSL https://raw.githubusercontent.com/litesoup/litesoup/main/install.sh | sudo bash
```

The wrapper script shallow-clones the repo and runs `install/install-stack.sh`, then cleans up. All flags work the same way:

```bash
curl -fsSL https://raw.githubusercontent.com/litesoup/litesoup/main/install.sh | sudo bash -s -- --php-versions=8.3,8.4 --redis-maxmemory=1gb
curl -fsSL ... | sudo LITESOUP_PPA_FORCE_MIRROR=cloudpanel bash
```

**Or from a local clone** (inspect the code first):

```bash
git clone https://github.com/codetot-web/litesoup.git
cd litesoup
sudo bash install/install-stack.sh
```

That's it. Roughly 10 to 15 minutes later you'll have:

- Apache (mpm_event + HTTP/2)
- PHP-FPM 8.3 and 8.4 (one pool per version, side-by-side)
- MariaDB
- wp-cli
- certbot (for Let's Encrypt HTTPS)
- Redis (localhost only, password-protected, RAM-tiered)
- Memcached (localhost only, UDP off)
- UFW firewall
- fail2ban
- unattended-upgrades
- Hardened sshd, Apache, and php.ini

The installer also creates a default site owner `litesoup` at `/home/litesoup/webapps/` with its own PHP-FPM pool on PHP 8.4.

## Common flags

```bash
# With quick install:
curl -fsSL https://raw.githubusercontent.com/litesoup/litesoup/main/install.sh | sudo bash -s -- --help

# From a local clone:
sudo bash install/install-stack.sh --help
```

The flags you'll actually use:

- `--php-versions=8.4,8.5` — install only specific PHP versions. Default is `8.3,8.4`. Allowed: 8.3, 8.4 and 8.5. The default version (8.4) must be in the set.
- `--redis-maxmemory=512mb` — override the Redis cap. Default is auto: under 2 GB RAM gets 128 MB, 2 to 8 GB gets 512 MB, 8 GB and up gets 2 GB.
- `--skip-hardening` — skip stages 9 through 14 (firewall, fail2ban, auto-updates, sshd, Apache, php hardening). Use this on dev VMs or when something else manages security.
- `--dry-run` — print what would happen without changing anything.
- `--help` — show the full usage.

Example:

```bash
# Quick install with custom PHP version and Redis memory:
curl -fsSL https://raw.githubusercontent.com/litesoup/litesoup/main/install.sh | sudo bash -s -- --php-versions=8.3,8.4 --redis-maxmemory=1gb

# Same from a local clone:
sudo bash install/install-stack.sh --php-versions=8.3,8.4 --redis-maxmemory=1gb
```

## Networks that cannot reach packages.sury.org

PHP comes from [packages.sury.org](https://packages.sury.org/php/). If that host is unreachable, the installer falls back to the CloudPanel mirror by itself. To use the mirror from the start:

```bash
# With quick install:
curl -fsSL https://raw.githubusercontent.com/litesoup/litesoup/main/install.sh | sudo LITESOUP_PPA_FORCE_MIRROR=cloudpanel bash

# From a local clone:
sudo LITESOUP_PPA_FORCE_MIRROR=cloudpanel bash install/install-stack.sh
```

The mirror has the same PHP versions, with `redis`, `imagick` and `memcached` built into `phpX.Y-fpm`.

## Moving an existing server to packages.sury.org

Servers installed with v0.11.0 or older get PHP from `ppa:ondrej/php`, which has had no updates since 2026-11-20, or from the CloudPanel mirror. Re-running the installer keeps that repository. To switch:

```bash
sudo bash install/migrate-php-repo.sh --dry-run
sudo bash install/migrate-php-repo.sh
```

PHP versions, settings and extensions stay the same. PHP-FPM restarts while its packages are replaced, so sites can fail for a few seconds: pick a quiet hour. If packages.sury.org cannot replace every PHP package, the script puts the old repository back and installs nothing. That includes extensions such as ionCube that you enabled in a CloudPanel `php.ini`. The old source file stays in `/etc/apt/sources.list.d/` as `*.disabled`.

## Moving from Ubuntu 24.04 to 26.04

Upgrading a litesoup server in place (`do-release-upgrade`) is not supported: MariaDB moves from 10.11 to 11.8 and cannot go back. Install litesoup on a new 26.04 server, then move the sites one at a time. The old server keeps serving until you change DNS.

What differs on 26.04:

- PHP comes from the `resolute` suite of packages.sury.org, or of the CloudPanel mirror. The versions are the same: 8.3, 8.4 and 8.5. A site on 8.2 or older has to run on 8.3 or newer after the move, so test it first.
- MariaDB is 11.8.
- `sudo` is `sudo-rs`. The litesoup scripts work with it. Check your own `sudoers` rules, because `sudo-rs` does not support every option.

These steps move a WordPress site named `myapp`, owned by `litesoup`. On the **old** server, export the database and note the table prefix:

```bash
WP=/home/litesoup/webapps/myapp
sudo -H -u litesoup wp --path=$WP config get table_prefix
sudo -H -u litesoup wp --path=$WP db export - | gzip > /root/myapp.sql.gz
```

On the **new** server, create an empty site with the same name and domain, then copy the files and the database. Use a self-signed certificate until DNS points here:

```bash
sudo bash site/site-create.sh --name=myapp --domain=example.com --php=8.4 --tls=self-signed

WP=/home/litesoup/webapps/myapp
rsync -a --exclude=/wp-config.php root@OLD_SERVER:$WP/ $WP/
scp root@OLD_SERVER:/root/myapp.sql.gz /root/
chown -R litesoup:litesoup $WP

sudo -H -u litesoup wp --path=$WP config set table_prefix wp_ --type=variable
gunzip -c /root/myapp.sql.gz | sudo -H -u litesoup wp --path=$WP db import -
sudo -H -u litesoup wp --path=$WP cache flush
```

Replace `wp_` with the prefix from the old server. `wp-config.php` is not copied, because it holds the old database and Redis passwords: add any constants of your own to the new file by hand. Its login keys are new too, so users have to log in again.

Test the site with a `hosts` file entry on your computer. Orders, comments and uploads made on the old server after the export are not copied, so for a busy site turn on maintenance mode there and repeat the copy just before you change DNS. When DNS points to the new server, get the real certificate:

```bash
sudo bash site/site-set-tls.sh --name=myapp --tls=letsencrypt --email=ops@example.com
```

If the whole site is in a Git repository, [`site-import.sh`](sites.md#import-an-existing-site) does this in one command.

## Sites on PHP 8.2 or older

litesoup no longer installs PHP 8.2 or older, and new sites cannot use them. Existing sites on those versions keep running, and you can still change their pool tier, TLS mode and domain. To move one to 8.4:

```bash
sudo bash site/site-set-php.sh --name=APP --php=8.4
```

If PHP 8.4 is not installed yet, run `sudo bash install/install-stack.sh --php-versions=8.4` first. While PHP 8.2 or older is installed, the installer does not change the `php` command, because wp-cron uses it for every site. After moving the last site, switch it with `sudo update-alternatives --set php /usr/bin/php8.4`.

## Stage table

The installer runs in stages. You'll see `stage N/15:` in the log as it goes.

| Stage | What it does                                       |
|-------|----------------------------------------------------|
| 1     | apache (mpm_event + http2)                         |
| 2     | php-fpm (one pool per requested version)           |
| 3     | default site user `litesoup` + per-user FPM pool   |
| 4     | mariadb                                            |
| 5     | wp-cli                                             |
| 6     | certbot (Let's Encrypt + auto-renewal)             |
| 7     | redis (localhost, requirepass, RAM-tiered)         |
| 8     | memcached (localhost, UDP off)                     |
| 9     | sshd hardening (disable ssh.socket, standalone sshd on configured port) |
| 10    | ufw firewall                                       |
| 11    | fail2ban                                           |
| 12    | unattended-upgrades                                |
| 13    | Apache hardening                                   |
| 14    | php.ini hardening (per version)                    |
| 15    | litesoup SSH user + sudo (only with `--ssh-key`)   |

After the hardening stages, install-stack runs a **post-install SSH access
check** (`verify_ssh_access`) that confirms sshd is listening on the
configured port, UFW allows it, and `ssh.socket` is disabled — aborting
rather than declaring success if the operator is about to be locked out.
This is why sshd hardening (stage 9) runs **before** the firewall (stage
10): on Ubuntu, socket-activated SSH binds the default port
regardless of the `Port` directive, so the firewall must open the port
standalone sshd actually listens on.

With `--skip-hardening`, stages 9 through 15 are skipped and the installer reports 8 stages total instead of 15.

## After install

- For creating sites, see the [Sites](sites.md) page — it covers `site-create.sh` with TLS, per-user pools, and database provisioning.
- For tightening SSH further (key-only, no root login), see [Hardening](hardening.md). The opt-in flags `--no-password-auth` and `--no-root-login` on `harden/harden-ssh.sh` are how you get the strict posture. They're opt-in by design — see the v0.7.1 release notes in the CHANGELOG for why.

## Re-running

Everything is idempotent. Re-running `install-stack.sh` is safe — it detects existing state and only changes what's needed. You can run it again to:

- Add a PHP version you skipped the first time (`--php-versions=8.3,8.4,8.5`)
- Adjust Redis memory (`--redis-maxmemory=2gb`)
- Re-apply hardening after upstream package updates
- Recover from a partial install that bailed mid-stage

One caveat: re-running stage 12 (`harden-ssh`) under v0.7.1 rewrites `/etc/ssh/sshd_config.d/52-litesoup-harden.conf` with the gentler default. If you previously enabled `--no-password-auth` or `--no-root-login`, you need to pass those flags again — otherwise password and root SSH come back on. See the v0.7.1 notes in the CHANGELOG for the full story.

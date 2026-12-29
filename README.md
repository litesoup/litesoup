# litesoup

> WordPress hosting on your own VPS. Sane defaults, no lock-in.

[![CI](https://github.com/litesoup/litesoup/actions/workflows/ci.yml/badge.svg)](https://github.com/litesoup/litesoup/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/litesoup/litesoup)](https://github.com/litesoup/litesoup/releases/latest)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

One bash script turns a fresh **Ubuntu 24.04 or 26.04** box into a production-ready WordPress host:

- **Apache 2.4** + multi-version **PHP 8.3–8.5** + **MariaDB** + **wp-cli** + **certbot**
- **Redis** + **Memcached** with safe loopback defaults
- **ufw** + **fail2ban** + **unattended-upgrades** + per-service hardening (sshd / apache / php)
- PHP-FPM runs as the site owner, never as `www-data`; pass `--user` to give a site or client its own UNIX user and pool

Built for agencies hosting 5–50 client sites per box who don't want runcloud lock-in or Docker complexity.

## 30-second start

```bash
curl -fsSL https://raw.githubusercontent.com/litesoup/litesoup/main/install.sh | sudo bash
```

That's a working WordPress stack. ~10–15 min on a fresh box.

Ubuntu 26.04 support is new. It is tested in containers and on one real server. To go from 24.04 to 26.04, [move the sites to a new server](docs/install.md#moving-from-ubuntu-2404-to-2604); do not upgrade in place.

Once the stack is installed, create your first site:

```bash
# Clone the repo (needed for site scripts which source local lib files)
git clone https://github.com/litesoup/litesoup.git
cd litesoup
sudo bash site/site-create.sh --name=myapp --domain=example.com --tls=letsencrypt --email=ops@example.com
```

Prefer to run the full stack install from a local clone instead?

```bash
git clone https://github.com/litesoup/litesoup.git
cd litesoup
sudo bash install/install-stack.sh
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

## Documentation

Full docs at **[litesoup.com/docs](https://litesoup.com/docs)**, or in [`docs/`](docs/index.md) in this repo.

Quick links:

- [Install](docs/install.md) — full guide, requirements, all flags
- [Sites](docs/sites.md) — `site-create`, `site-set-php`, `site-set-tier`, `site-set-tls`
- [Hardening](docs/hardening.md) — what's locked down + opt-in stricter posture
- [Caching](docs/caching.md) — Redis / Memcached + recommended WP plugins
- [Backup](docs/backup.md) — per-site backups, S3 storage, schedule, restore
- [Audit](docs/audit.md) — read-only check scripts
- [Troubleshooting](docs/troubleshooting.md) — common issues + fixes
- [Architecture](docs/architecture.md) — how it's built, why bare-metal apt over Docker
- [Roadmap](docs/roadmap.md) — what's done + what's next
- [Contributing](docs/contributing.md) — dev setup + multi-agent dispatch pattern

## Get help

- Bug or feature request: [open an issue](https://github.com/litesoup/litesoup/issues/new)
- Questions: [GitHub Discussions](https://github.com/litesoup/litesoup/discussions)

## License

[Apache 2.0](LICENSE) — use it, fork it, ship it. No tracking, no telemetry, no upsell.

# litesoup

> WordPress hosting on your own VPS. Sane defaults, no lock-in.

[![CI](https://github.com/codetot-web/litesoup/actions/workflows/ci.yml/badge.svg)](https://github.com/codetot-web/litesoup/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/codetot-web/litesoup)](https://github.com/codetot-web/litesoup/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

One bash script turns a fresh **Ubuntu 24.04 or 26.04** box into a production-ready WordPress host:

- **Apache 2.4** + multi-version **PHP 8.3–8.5** + **MariaDB** + **wp-cli** + **certbot**
- **Redis** + **Memcached** with safe loopback defaults
- **ufw** + **fail2ban** + **unattended-upgrades** + per-service hardening (sshd / apache / php)
- Each WordPress site runs as its own UNIX user with isolated PHP-FPM, never as `www-data`

Built for agencies hosting 5–50 client sites per box who don't want runcloud lock-in or Docker complexity.

## 30-second start

```bash
curl -fsSL https://raw.githubusercontent.com/litesoup/litesoup/main/install.sh | sudo bash
```

That's a working WordPress stack. ~10–15 min on a fresh box.

Ubuntu 26.04 support is new and has only been tested in containers. To go from 24.04 to 26.04, [move the sites to a new server](https://docs.litesoup.com/install.html#moving-from-ubuntu-2404-to-2604); do not upgrade in place.

Once the stack is installed, create your first site:

```bash
# Clone the repo (needed for site scripts which source local lib files)
git clone https://github.com/litesoup/litesoup.git
cd litesoup
sudo bash site/site-create.sh --domain=example.com --tls=letsencrypt --email=ops@example.com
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

Full docs at **[docs.litesoup.com](https://docs.litesoup.com)**.

Quick links:

- [Install](https://docs.litesoup.com/install.html) — full guide, requirements, all flags
- [Sites](https://docs.litesoup.com/sites.html) — `site-create`, `site-set-php`, `site-set-tier`, `site-set-tls`
- [Hardening](https://docs.litesoup.com/hardening.html) — what's locked down + opt-in stricter posture
- [Caching](https://docs.litesoup.com/caching.html) — Redis / Memcached + recommended WP plugins
- [Audit](https://docs.litesoup.com/audit.html) — read-only check scripts
- [Troubleshooting](https://docs.litesoup.com/troubleshooting.html) — common issues + fixes
- [Architecture](https://docs.litesoup.com/architecture.html) — how it's built, why bare-metal apt over Docker
- [Roadmap](https://docs.litesoup.com/roadmap.html) — what's done + what's next
- [Contributing](https://docs.litesoup.com/contributing.html) — dev setup + multi-agent dispatch pattern

## Get help

- Bug or feature request: [open an issue](https://github.com/codetot-web/litesoup/issues/new)
- Questions: [GitHub Discussions](https://github.com/codetot-web/litesoup/discussions)

## License

[MIT](LICENSE) — use it, fork it, ship it. No tracking, no telemetry, no upsell.

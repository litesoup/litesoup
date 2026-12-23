#!/usr/bin/env bash
# Moves a box off an old PHP repository with install/migrate-php-repo.sh.
# Needs a box installed with LITESOUP_PPA_FORCE_MIRROR=cloudpanel (or the PPA)
# and not migrated yet.
set -Eeuo pipefail
trap 'echo "FAIL @ ${BASH_SOURCE##*/}:${LINENO}: ${BASH_COMMAND}" >&2' ERR
cd /opt/litesoup

fail() { echo "FAIL: $*" >&2; exit 1; }
# Lists are captured before matching: `cmd | grep -q` fails under pipefail.
vendor_pkgs() { dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' | grep -E '^ii .*(\+clp-|deb\.sury\.org)' || true; }
php_repos() { grep -lE 'ondrej/php|cloudfront\.net' /etc/apt/sources.list.d/*.sources 2>/dev/null || true; }
state() { find /etc/apt/sources.list.d /etc/php -type f -exec md5sum {} + | sort -k2; dpkg-query -W; }

[ -n "$(vendor_pkgs)" ] || fail "precondition: no PPA or CloudPanel PHP packages installed"

# A real site on the pool: the check is that it still runs afterwards.
bash site/site-create.sh --name=mig-test --domain=mig.test --tls=none >/dev/null
trap 'bash /opt/litesoup/site/site-delete.sh --domain=mig.test --purge-db >/dev/null 2>&1 || true' EXIT
echo '<?php echo "up ", PHP_VERSION, " ", get_current_user();' > /home/litesoup/webapps/mig-test/mig.php
chown litesoup: /home/litesoup/webapps/mig-test/mig.php
fetch() { curl -fsS -H 'Host: mig.test' http://127.0.0.1/mig.php; }
[[ "$(fetch)" == up\ * ]] || fail "precondition: site does not run PHP"

# CloudPanel builds load redis, imagick and memcached from inside php8.2-fpm.
modules() { "$1" -m 2>/dev/null | sort -u; }
fpm_before="$(modules php-fpm8.2)"; cli_before="$(modules php8.2)"

echo "[chk] --dry-run changes nothing"
before="$(state)"
bash install/migrate-php-repo.sh --dry-run
[ "${before}" = "$(state)" ] || fail "--dry-run changed the system"

auto_before="$(apt-mark showauto | sort)"
bash install/migrate-php-repo.sh

echo "[chk] packages and repository"
[ -z "$(vendor_pkgs)" ] || fail "still installed from the old repository: $(vendor_pkgs)"
[ -z "$(php_repos)" ]   || fail "old repository still active: $(php_repos)"
grep -q 'packages\.sury\.org' /etc/apt/sources.list.d/litesoup-php.sources
lost_auto="$(comm -23 <(echo "${auto_before}") <(apt-mark showauto | sort))"
[ -z "${lost_auto}" ] || fail "packages changed from auto to manual: ${lost_auto}"

echo "[chk] no PHP extension got lost, and PHP starts without warnings"
lost="$(comm -23 <(echo "${fpm_before}") <(modules php-fpm8.2))$(comm -23 <(echo "${cli_before}") <(modules php8.2))"
[ -z "${lost}" ] || fail "extensions lost: ${lost}"
warnings="$( { php-fpm8.2 -m; php8.2 -d display_startup_errors=1 -m; } 2>&1 | grep -i warning || true)"
[ -z "${warnings}" ] || fail "PHP startup warnings: ${warnings}"

echo "[chk] PHP still serves the site, only through litesoup pools"
[[ "$(fetch)" == up\ * ]] || fail "site does not run PHP after the migration"
for f in /etc/php/*/fpm/pool.d/*.conf; do
  case "${f##*/}" in litesoup-*|global.conf) ;; *) fail "vendor pool active: ${f}" ;; esac
done

echo "[chk] redis and imagick can be installed"
apt-get install -s php8.2-redis php8.2-imagick >/dev/null

echo "[chk] second run changes nothing"
before="$(state)"
bash install/migrate-php-repo.sh
[ "${before}" = "$(state)" ] || fail "second run changed the system"

echo "05_migrate_php_repo: PASS"

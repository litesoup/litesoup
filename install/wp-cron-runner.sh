#!/usr/bin/env bash
# install/wp-cron-runner.sh — run due WP-Cron events for ONE site.
#
# Called by cron, one line per site, staggered every 30 min, from the crontab of
# the user who owns the site:
#   M,30+M * * * * /opt/litesoup/wp-cron-runner.sh <site>
#
# Installed to /opt/litesoup/wp-cron-runner.sh by install-stack.sh; the cron line
# is added by site-create.sh (enable_system_wp_cron). It replaces the
# self-looping wp-cron.php (off via DISABLE_WP_CRON=true), which cuts constant
# background PHP load.
#
# The site can be under any /home/*/webapps. Its Apache vhost says which user and
# PHP version it runs with. From the crontab of another user, the runner goes on
# as the site's user through sudo, before it opens any log.
# Log: /var/log/wp-cron/<site>.log, or ~/logs/wp-cron/<site>.log of the site's
# user when they cannot write there. A log problem never stops the events.
set -u
SITE="${1:-}"
if [ -z "${SITE}" ]; then echo "usage: $0 <site>"; exit 1; fi

# Overridable for bats.
HOME_ROOT="${LITESOUP_HOME_ROOT:-/home}"
SITES_DIR="${LITESOUP_SITES_DIR:-/etc/apache2/sites-enabled}"
LOG_DIR="${LITESOUP_WP_CRON_LOG_DIR:-/var/log/wp-cron}"
WP_BIN="${LITESOUP_WP_BIN:-/usr/local/bin/wp}"
ME="$(id -un)"

say() { echo "$(date '+%F %T') $*"; }

can_append() { ( : >> "$1" ) 2>/dev/null; }

# Send all output to the log. Not as root: the folder belongs to a site user, who
# could put a link to a system file there. Without a log, cron gets the output.
open_log() {
  [ "${ME}" != "root" ] || return 0
  local log="${LOG_DIR}/${SITE}.log"
  if ! can_append "${log}"; then
    log="${HOME:-/nonexistent}/logs/wp-cron/${SITE}.log"
    mkdir -p "${log%/*}" 2>/dev/null
    can_append "${log}" || return 0
  fi
  exec >> "${log}" 2>&1
}

fail() { open_log; say "ERROR: $*"; exit 1; }

# --- the site's folder: own home first, then any other user's -----------------
WEBROOT=""
for dir in "${HOME_ROOT}/${ME}/webapps/${SITE}" "${HOME_ROOT}/litesoup/webapps/${SITE}" \
           "${HOME_ROOT}"/*/webapps/"${SITE}"; do
  if [ -f "${dir}/wp-config.php" ]; then WEBROOT="${dir}"; break; fi
done
[ -n "${WEBROOT}" ] || fail "not a WP site: ${SITE}"

# --- user and PHP version, from the FPM socket in the site's vhost ------------
# /run/php/<user>-php<X.Y>-fpm.sock
OWNER=""
PHP_BIN="php"
for vhost in "${SITES_DIR}"/*.conf; do
  [ -f "${vhost}" ] || continue
  awk -v root="${WEBROOT}" '$1 == "DocumentRoot" { gsub(/"/, "", $2); if ($2 == root) found = 1 }
    END { exit !found }' "${vhost}" 2>/dev/null || continue
  socket="$(grep -oE '/run/php/[A-Za-z0-9_.-]*php[0-9]+\.[0-9]+-fpm' "${vhost}" | head -n 1)"
  [ -n "${socket}" ] || continue
  version="${socket##*php}"; version="${version%-fpm}"
  if command -v "php${version}" >/dev/null 2>&1; then PHP_BIN="php${version}"; fi
  OWNER="${socket##*/}"; OWNER="${OWNER%php*}"; OWNER="${OWNER%-}"
  break
done
if [ -z "${OWNER}" ] || ! id "${OWNER}" >/dev/null 2>&1; then
  OWNER="$(stat -c '%U' "${WEBROOT}")"
fi

if [ "${OWNER}" != "${ME}" ]; then
  sudo -n -H -u "${OWNER}" true 2>/dev/null \
    || fail "${ME} cannot run as ${OWNER} for ${SITE}; move this line to the crontab of ${OWNER}"
  exec sudo -n -H -u "${OWNER}" "$(readlink -f "$0")" "${SITE}"
fi
[ "${ME}" != "root" ] || fail "${SITE} belongs to root; its code will not be run as root"

# --- run ----------------------------------------------------------------------
open_log
# The lock is on the folder itself: a lock file can be lost at a reboot or belong
# to another user, and then no event would run.
exec 9<"${WEBROOT}" || fail "cannot open ${WEBROOT}"
flock -n 9 || { say "skipped (previous run active)"; exit 0; }
echo "===== $(date '+%F %T') ===== (${PHP_BIN}, user ${ME})"
"${PHP_BIN}" "${WP_BIN}" --path="${WEBROOT}" cron event run --due-now

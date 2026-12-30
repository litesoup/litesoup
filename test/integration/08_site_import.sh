#!/usr/bin/env bash
# Moves a WordPress site with site-import.sh, over HTTPS and with a dump made on
# this server. Also checks that a new site gets its wp-cron entry: the test image
# has no cron, like a minimal server.
set -Eeuo pipefail
cd /opt/litesoup

fail() { echo "FAIL: $*" >&2; exit 1; }

systemctl is-active --quiet apache2 || bash install/install-stack.sh

OLD=/home/litesoup/webapps/import-old
NEW=/home/litesoup/webapps/import-new
TMP="$(mktemp -d)"
HTTP_PID=""
trap '[ -z "${HTTP_PID}" ] || kill "${HTTP_PID}" 2>/dev/null || true' EXIT
wp_() { local path="$1"; shift; sudo -H -u litesoup wp --path="${path}" "$@"; }

# --- the old site ------------------------------------------------------------
bash site/site-create.sh --name=import-old --domain=old.test
wp_ "${OLD}" core install --url=http://old.test --title=moved --admin_user=admin \
  --admin_password="$(openssl rand -hex 12)" --admin_email=admin@example.com --skip-email
systemctl is-active --quiet cron || fail "cron is not running"
entries="$(crontab -u litesoup -l)"
[[ "${entries}" == *"wp-cron-runner.sh import-old"* ]] || fail "no wp-cron entry for a new site"
wp_ "${OLD}" cron event schedule litesoup_probe now
sudo -H -u litesoup /opt/litesoup/wp-cron-runner.sh import-old
[ "$(wp_ "${OLD}" cron event list --hook=litesoup_probe --format=count)" = "0" ] \
  || fail "the wp-cron runner did not run a due event"
# A log file of root must not stop the events.
rm -f /var/log/wp-cron/import-old.log
touch /var/log/wp-cron/import-old.log
wp_ "${OLD}" cron event schedule litesoup_probe now
sudo -H -u litesoup /opt/litesoup/wp-cron-runner.sh import-old
[ "$(wp_ "${OLD}" cron event list --hook=litesoup_probe --format=count)" = "0" ] \
  || fail "no event ran with a log file of root"

# --- a site with its own user --------------------------------------------------
bash site/site-create.sh --name=cron-own --domain=cron-own.test --user=cronuser
OWN=/home/cronuser/webapps/cron-own
own_wp() { sudo -H -u cronuser wp --path="${OWN}" "$@"; }
own_wp core install --url=http://cron-own.test --title=own --admin_user=admin \
  --admin_password="$(openssl rand -hex 12)" --admin_email=admin@example.com --skip-email
entries="$(crontab -u cronuser -l)"
[[ "${entries}" == *"wp-cron-runner.sh cron-own"* ]] || fail "no wp-cron entry for a site with its own user"
# From its own crontab, and from the one of root.
for as in cronuser root; do
  own_wp cron event schedule litesoup_probe now
  sudo -H -u "${as}" /opt/litesoup/wp-cron-runner.sh cron-own
  [ "$(own_wp cron event list --hook=litesoup_probe --format=count)" = "0" ] \
    || fail "the runner started by ${as} did not run a due event"
done
log="$(cat /home/cronuser/logs/wp-cron/cron-own.log)"
[[ "${log}" == *"(php8.4, user cronuser)"* ]] || fail "wrong PHP version or user: ${log}"
[ -z "$(find "${OWN}" ! -user cronuser -print -quit)" ] || fail "files of another user in the site"
bash site/site-delete.sh --name=cron-own --user=cronuser --purge-db
entries="$(crontab -u cronuser -l 2>/dev/null || true)"
[[ "${entries}" != *cron-own* ]] || fail "site-delete left the wp-cron entry"

modules="$(php8.4 -m)"
[[ "${modules}" == *memcached* ]] || fail "PHP has no memcached extension"

# Sorts before every core table, as WooCommerce's tables do.
wp_ "${OLD}" db query 'CREATE TABLE wp_actionscheduler_actions (id INT)'
wp_ "${OLD}" db export - | gzip > "${TMP}/site.sql.gz"

cp -r "${OLD}" "${TMP}/src"
rm "${TMP}/src/wp-config.php"
git -C "${TMP}/src" init -q
git -C "${TMP}/src" add -A
git -C "${TMP}/src" -c user.name=t -c user.email=t@example.com commit -qm site
git clone -q --bare "${TMP}/src" "${TMP}/site.git"
git -C "${TMP}/site.git" update-server-info
python3 -m http.server 8099 --bind 127.0.0.1 --directory "${TMP}" >/dev/null 2>&1 &
HTTP_PID=$!
sleep 1

# --- the import --------------------------------------------------------------
bash site/site-import.sh --name=import-new --domain=new.test \
  --git-repo=http://127.0.0.1:8099/site.git --db-dump="${TMP}/site.sql.gz" \
  --old-url=http://old.test --tls=self-signed

[ "$(wp_ "${NEW}" option get blogname)" = "moved" ]        || fail "content not imported"
[ "$(wp_ "${NEW}" option get home)" = "https://new.test" ] || fail "address not replaced"
[ "$(wp_ "${NEW}" config get table_prefix)" = "wp_" ]      || fail "wrong table prefix"
[ "$(wp_ "${NEW}" config get DB_NAME)" != "$(wp_ "${OLD}" config get DB_NAME)" ] \
  || fail "uses the old database"
code="$(curl -ksS -o /dev/null -w '%{http_code}' --resolve new.test:443:127.0.0.1 https://new.test/wp-login.php)"
[ "${code}" = "200" ] || fail "login page returned ${code}"
code="$(curl -ksS -o /dev/null -w '%{http_code}' --resolve new.test:443:127.0.0.1 https://new.test/.git/config)"
[ "${code}" != "200" ] || fail ".git is public"

bash site/site-delete.sh --domain=old.test --purge-db
bash site/site-delete.sh --domain=new.test --purge-db

echo "08_site_import: PASS"

#!/usr/bin/env bash
# Backs up a WordPress site, damages it, and checks that the restore brings back
# both files and database. The restore used to report COMPLETE while it wrote the
# files to /<site>.
set -Eeuo pipefail
cd /opt/litesoup

fail() { echo "FAIL: $*" >&2; exit 1; }

systemctl is-active --quiet apache2 || bash install/install-stack.sh

DOMAIN=backup.test
WP=/home/litesoup/webapps/backup-test
UPLOAD="${WP}/wp-content/uploads/photo.txt"
wp_() { sudo -H -u litesoup wp --path="${WP}" "$@"; }

bash site/site-create.sh --name=backup-test --domain="${DOMAIN}"
wp_ core install --url="http://${DOMAIN}" --title=original --admin_user=admin \
  --admin_password="$(openssl rand -hex 12)" --admin_email=admin@example.com --skip-email
sudo -u litesoup mkdir -p "${WP}/wp-content/uploads"
echo original | sudo -u litesoup tee "${UPLOAD}" >/dev/null

bash backup/backup-site.sh --domain="${DOMAIN}"

damage() {
  echo changed > "${UPLOAD}"
  rm "${WP}/wp-login.php"
  wp_ option update blogname changed
}

# Everything.
damage
bash backup/backup-restore.sh --domain="${DOMAIN}"
[ "$(cat "${UPLOAD}")" = "original" ]             || fail "changed file not restored"
[ -s "${WP}/wp-login.php" ]                       || fail "deleted file not restored"
[ "$(wp_ option get blogname)" = "original" ]     || fail "database not restored"
[ "$(stat -c %U "${WP}/wp-login.php")" = litesoup ] || fail "restored file has the wrong owner"
[ ! -e /backup-test ]                             || fail "files written to /backup-test"
code="$(curl -sS -o /dev/null -w '%{http_code}' -H "Host: ${DOMAIN}" http://127.0.0.1/wp-login.php)"
[ "${code}" = "200" ]                             || fail "login page returned ${code}"

# Files only.
damage
bash backup/backup-restore.sh --domain="${DOMAIN}" --skip-db
[ "$(cat "${UPLOAD}")" = "original" ]             || fail "--skip-db: file not restored"
[ "$(wp_ option get blogname)" = "changed" ]      || fail "--skip-db changed the database"

# A damaged archive must not end in COMPLETE.
for f in /home/litesoup/backups/"${DOMAIN}"/*/files.tar.zst; do echo damaged > "${f}"; done
if bash backup/backup-restore.sh --domain="${DOMAIN}" --skip-db; then
  fail "restore of a damaged archive reported success"
fi

bash site/site-delete.sh --domain="${DOMAIN}" --purge-db

echo "07_backup_restore: PASS"

#!/usr/bin/env bash
# A Laravel site from Git in one command, its metadata after TLS / PHP / domain
# changes, and a signed webhook push (#98).
set -Eeuo pipefail
cd /opt/litesoup

fail() { echo "FAIL: $*" >&2; exit 1; }
meta() { sed -n "s/^$2=//p" "/etc/litesoup/vhost/$1.conf"; }

systemctl is-active --quiet apache2 || bash install/install-stack.sh
grep -q 'laravel.test' /etc/hosts || echo '127.0.0.1 laravel.test laravel2.test generic.test' >>/etc/hosts

# --- 1. Laravel from a real repository --------------------------------------
APP=/home/laravel/webapps/lapp
create_laravel() {
  bash site/site-create.sh --name=lapp --user=laravel --domain=laravel.test \
    --framework=laravel --git-repo=https://github.com/laravel/laravel.git
}
create_laravel

[ -d "${APP}/.git" ] || fail "not cloned"
[ ! -e "${APP}/wp-config.php" ] || fail "WordPress config in a Laravel site"
[ "$(stat -c '%U %a' "${APP}/.env")" = "laravel 600" ] || fail ".env owner or mode"
CREDS=/etc/litesoup/db/wp_lapp_.env
[ "$(stat -c '%U %a' "${CREDS}")" = "root 600" ] || fail "credentials file owner or mode"
# Works only if .env holds the right database password.
sudo -H -u laravel php8.4 "${APP}/artisan" migrate --force
code="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Host: laravel.test' http://127.0.0.1/)"
[ "${code}" = "200" ] || { tail -20 "${APP}/storage/logs/laravel.log" || true; fail "home page returned ${code}"; }

env_before="$(sha256sum "${APP}/.env")"
create_laravel
[ "$(sha256sum "${APP}/.env")" = "${env_before}" ] || fail ".env changed on re-run"
sudo -H -u laravel php8.4 "${APP}/artisan" migrate:status >/dev/null || fail "DB password rotated on re-run"

# --- 2. Metadata survives TLS, PHP and domain changes ------------------------
check_meta() {
  local roots
  [ "$(meta "$1" SITE_NAME)" = "lapp" ] || fail "$2: SITE_NAME=$(meta "$1" SITE_NAME)"
  [ "$(meta "$1" DOCROOT)" = "${APP}" ] || fail "$2: DOCROOT=$(meta "$1" DOCROOT)"
  roots="$(awk '$1=="DocumentRoot" {print $2}' "/etc/apache2/sites-available/$1.conf" | sort -u)"
  [ "${roots}" = "${APP}/public" ] || fail "$2: Apache serves ${roots}"
}
bash site/site-set-tls.sh --name=lapp --tls=self-signed
check_meta laravel.test site-set-tls
bash site/site-set-php.sh --name=lapp --php=8.3
check_meta laravel.test site-set-php
bash site/site-set-domain.sh --name=lapp --new-domain=laravel2.test
check_meta laravel2.test site-set-domain

# --- 3. Generic site + signed webhook ----------------------------------------
# https://git.test/ is served from a local bare repository.
git -C / config --system url."file:///srv/git/".insteadOf "https://git.test/"
git -C / config --system --add safe.directory '*'
mkdir -p /srv/git
git -C / init -q --bare -b main /srv/git/myapp.git
git -C / clone -q file:///srv/git/myapp.git /srv/work
commit() {
  mkdir -p /srv/work/public
  echo "$1" > /srv/work/public/version.txt
  git -C /srv/work add -A
  git -C /srv/work -c user.name=t -c user.email=t@example.test commit -qm "$1"
  git -C /srv/work push -q origin HEAD:main
}
commit one
GEN=/home/litesoup/webapps/gen
bash site/site-create.sh --name=gen --domain=generic.test --framework=generic \
  --git-repo=https://git.test/myapp.git
[ "$(curl -sS -H 'Host: generic.test' http://127.0.0.1/version.txt)" = "one" ] || fail "generic site not served"

bash site/site-set-webhook.sh --name=gen --secret=hooksecret --port=65201 \
  --post-deploy='echo done > post-deploy.txt'
# send SECRET -> HTTP status of a push event signed with it
send() {
  local body='{"ref":"refs/heads/main","repository":{"full_name":"org/myapp"}}' sig
  sig="$(printf '%s' "${body}" | openssl dgst -sha256 -hmac "$1" | sed 's/^.* //')"
  curl -sS --max-time 10 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    -H 'X-GitHub-Event: push' -H "X-Hub-Signature-256: sha256=${sig}" \
    --data-binary "${body}" http://127.0.0.1:65201/webhook || true
}
hook_fail() { journalctl -n 40 --no-pager -u 'litesoup-webhook@*' >&2 || true; fail "$1"; }
commit two
code="$(send wrong)"
[ "${code}" = "403" ] || hook_fail "wrong secret returned ${code}"
grep -qx one "${GEN}/public/version.txt" || fail "deployed on a wrong secret"
code="$(send hooksecret)"
[ "${code}" = "202" ] || hook_fail "signed push returned ${code}"
for _ in $(seq 1 30); do
  [ -f "${GEN}/post-deploy.txt" ] && break
  sleep 1
done
[ -f "${GEN}/post-deploy.txt" ] || hook_fail "post-deploy did not run"
grep -qx two "${GEN}/public/version.txt" || fail "push not deployed"
[ "$(stat -c '%U' "${GEN}/public/version.txt")" = "litesoup" ] || fail "deployed file owner"

bash site/site-set-webhook.sh --name=gen --remove
if ss -ltn | grep -q ':65201 '; then fail "port still open after --remove"; fi

# --- 4. Delete removes the saved credentials with the database ---------------
bash site/site-delete.sh --name=lapp --user=laravel --purge-db
[ ! -e "${CREDS}" ] || fail "credentials left after --purge-db"
[ ! -d "${APP}" ] || fail "app folder left after delete"
bash site/site-delete.sh --name=gen --purge-db

echo "06_laravel_git_webhook: PASS"

#!/usr/bin/env bash
# A Laravel site from Git in one command, its metadata after TLS / PHP / domain
# changes, a domain change with Let's Encrypt, and a signed webhook push that
# still works after a domain change (#98, #100).
set -Eeuo pipefail
cd /opt/litesoup

fail() { echo "FAIL: $*" >&2; exit 1; }
meta() { sed -n "s/^$2=//p" "/etc/litesoup/vhost/$1.conf"; }

systemctl is-active --quiet apache2 || bash install/install-stack.sh
grep -q 'laravel.test' /etc/hosts || echo '127.0.0.1 laravel.test laravel2.test laravel3.test generic.test generic2.test waf.test waf2.test waf3.test' >>/etc/hosts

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
bash site/site-set-php.sh --name=lapp --php=8.4   # Laravel's packages need 8.4
bash site/site-set-domain.sh --name=lapp --new-domain=laravel2.test
check_meta laravel2.test site-set-domain

# Let's Encrypt cannot reach this container, so a stand-in certbot does the same
# HTTP-01 check: put a token in the webroot and read it back through Apache.
cat > /usr/local/bin/certbot <<'CERTBOT'
#!/usr/bin/env bash
set -eu
cmd="$1"; shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --webroot-path) root="$2"; shift ;;
    --domain|--cert-name) domain="$2"; shift ;;
  esac
  shift
done
live="/etc/letsencrypt/live/${domain}"
case "${cmd}" in
  delete) rm -f "${live}/privkey.pem" "${live}/fullchain.pem"; rmdir "${live}" ;;
  certonly)
    acme="${root}/.well-known/acme-challenge"
    mkdir -p "${acme}"
    echo "token-${domain}" > "${acme}/t"
    # Its real user agent, because the 6G firewall blocks curl's.
    got="$(curl -sS -A "Mozilla/5.0 (compatible; Let's Encrypt validation server; +https://www.letsencrypt.org)" "http://${domain}/.well-known/acme-challenge/t" || true)"
    rm -f "${acme}/t"
    rmdir "${acme}" "${root}/.well-known"
    [ "${got}" = "token-${domain}" ] || { echo "HTTP-01 check failed for ${domain}: ${got}" >&2; exit 1; }
    mkdir -p "${live}"
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=${domain}" \
      -keyout "${live}/privkey.pem" -out "${live}/fullchain.pem" 2>/dev/null ;;
esac
CERTBOT
chmod 0755 /usr/local/bin/certbot

# https_code DOMAIN -> HTTP status of the home page over TLS
https_code() { curl -ksS -o /dev/null -w '%{http_code}' --resolve "$1:443:127.0.0.1" "https://$1/" || true; }

# nodns.test does not resolve, so its certificate fails: nothing may change.
if bash site/site-set-domain.sh --name=lapp --new-domain=nodns.test \
    --tls=letsencrypt --email=admin@example.test; then
  fail "site-set-domain succeeded without a certificate"
fi
check_meta laravel2.test "failed certificate"
[ "$(https_code laravel2.test)" = "200" ] || fail "old domain down after a failed certificate"
for f in /etc/apache2/sites-{available,enabled}/nodns.test.conf /etc/litesoup/vhost/nodns.test.conf; do
  if [ -e "${f}" ] || [ -L "${f}" ]; then fail "${f} left after a failed certificate"; fi
done

bash site/site-set-domain.sh --name=lapp --new-domain=laravel3.test \
  --tls=letsencrypt --email=admin@example.test || fail "domain change with Let's Encrypt"
check_meta laravel3.test "site-set-domain letsencrypt"
[ "$(https_code laravel3.test)" = "200" ] || fail "new domain not served over TLS"
grep -q '/etc/letsencrypt/live/laravel3.test/' /etc/apache2/sites-available/laravel3.test.conf \
  || fail "vhost does not use the new certificate"
[ ! -e /etc/apache2/sites-available/laravel2.test.conf ] || fail "old vhost left"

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

# The webhook moves with the domain: same port, secret, branch and post-deploy.
bash site/site-set-domain.sh --name=gen --new-domain=generic2.test
rm -f "${GEN}/post-deploy.txt"
commit three
code="$(send hooksecret)"
[ "${code}" = "202" ] || hook_fail "push after a domain change returned ${code}"
for _ in $(seq 1 30); do
  [ -f "${GEN}/post-deploy.txt" ] && break
  sleep 1
done
[ -f "${GEN}/post-deploy.txt" ] || hook_fail "post-deploy did not run after a domain change"
grep -qx three "${GEN}/public/version.txt" || hook_fail "push after a domain change not deployed"
systemctl is-active --quiet litesoup-webhook@generic2.test.socket || hook_fail "webhook not moved"
[ "$(stat -c '%U %a' /etc/litesoup/webhooks/generic2.test.conf)" = "root 600" ] || fail "webhook config mode"
if compgen -G '/etc/systemd/system/litesoup-webhook@generic.test.*' >/dev/null \
   || [ -e /etc/litesoup/webhooks/generic.test.conf ]; then
  fail "webhook files of the old domain left"
fi

bash site/site-set-webhook.sh --name=gen --remove
if ss -ltn | grep -q ':65201 '; then fail "port still open after --remove"; fi

# --- 3b. The 6G firewall stays on after a domain change ----------------------
WAF=/etc/apache2/litesoup-waf.d
# waf_code URL -> HTTP statuses of a normal request and of one to block. The
# firewall blocks curl's own user agent, so use another one.
waf_code() {
  curl -ksS -A Firefox -o /dev/null -w '%{http_code} ' "$1/version.txt"
  curl -ksS -A Firefox -o /dev/null -w '%{http_code}' "$1/version.txt?q=base64_encode"
}
bash site/site-create.sh --name=waf --domain=waf.test --framework=generic \
  --git-repo=https://git.test/myapp.git --waf
[ "$(waf_code http://waf.test)" = "200 403" ] || fail "firewall does not block on a new site"
# A failed change must keep the firewall and leave nothing behind.
if bash site/site-set-domain.sh --name=waf --new-domain=nodns.test \
    --tls=letsencrypt --email=admin@example.test; then
  fail "site-set-domain succeeded without a certificate"
fi
[ "$(waf_code http://waf.test)" = "200 403" ] || fail "firewall lost after a failed domain change"
[ ! -e "${WAF}/nodns.test.conf" ] || fail "firewall file left after a failed domain change"
bash site/site-set-domain.sh --name=waf --new-domain=waf2.test
[ "$(waf_code http://waf2.test)" = "200 403" ] || fail "firewall lost after a domain change"
[ ! -e "${WAF}/waf.test.conf" ] || fail "firewall file of the old domain left"
# Let's Encrypt gets through the firewall on the temporary HTTP vhost.
bash site/site-set-domain.sh --name=waf --new-domain=waf3.test \
  --tls=letsencrypt --email=admin@example.test || fail "firewall blocks the certificate check"
[ "$(waf_code https://waf3.test)" = "200 403" ] || fail "firewall does not block over HTTPS"
# What must keep working on an HTTPS site with the firewall:
code="$(curl -sS -A Firefox -o /dev/null -w '%{http_code}' http://waf3.test/version.txt)"
[ "${code}" = "301" ] || fail "HTTP does not redirect to HTTPS: ${code}"
/usr/local/bin/certbot certonly --webroot-path /home/litesoup/webapps/waf/public --domain waf3.test \
  || fail "firewall blocks the certificate renewal"
put_code() { curl -ksS -A Firefox -X PUT -o /dev/null -w '%{http_code}' "https://waf3.test/$1/x?q=config"; }
[ "$(put_code other)" = "403" ] || fail "firewall does not block PUT"
for path in wp-admin wp-json; do   # exempt; 405 because Apache itself does not accept PUT
  code="$(put_code "${path}")"
  [ "${code}" = "405" ] || fail "/${path}/ is not exempt from the firewall: ${code}"
done
bash site/site-set-tls.sh --domain=waf3.test --tls=self-signed
[ "$(waf_code https://waf3.test)" = "200 403" ] || fail "firewall lost after site-set-tls"
rm "${WAF}/waf3.test.conf"
systemctl restart apache2
[ "$(waf_code https://waf3.test)" = "200 200" ] || fail "firewall still on after its file was removed"
bash site/site-delete.sh --name=waf --purge-db

# --- 4. Delete removes the saved credentials with the database ---------------
bash site/site-delete.sh --name=lapp --user=laravel --purge-db
[ ! -e "${CREDS}" ] || fail "credentials left after --purge-db"
[ ! -d "${APP}" ] || fail "app folder left after delete"

# --- 5. Delete also removes the webhook --------------------------------------
bash site/site-set-webhook.sh --name=gen --port=65201
ss -ltn | grep -q ':65201 ' || hook_fail "webhook port not open"
bash site/site-delete.sh --name=gen --purge-db --dry-run
ss -ltn | grep -q ':65201 ' || fail "dry run closed the webhook port"
[ -e /etc/litesoup/webhooks/generic2.test.conf ] || fail "dry run removed the webhook config"
bash site/site-delete.sh --name=gen --purge-db
if ss -ltn | grep -q ':65201 '; then fail "webhook port still open after site-delete"; fi
if compgen -G '/etc/systemd/system/litesoup-webhook@generic2.test.*' >/dev/null \
   || [ -e /etc/litesoup/webhooks/generic2.test.conf ]; then
  fail "webhook files left after site-delete"
fi

# --- 6. Private repository over SSH, as docs/sites.md describes ---------------
systemctl start ssh
rm -f /run/nologin   # this container never finishes booting, which blocks SSH logins
ssh-keygen -q -t ed25519 -N "" -f /root/client-key
for u in client1 client2; do
  bash site/site-create-user.sh --name="${u}" --ssh-key="$(cat /root/client-key.pub)" --no-site
done
# Both clients stay restricted: the second must not remove the first one's block.
for u in client1 client2; do
  # Not through a pipe: grep -q stops reading early, which fails under pipefail.
  out="$(sshd -T -C "user=${u},host=localhost,addr=127.0.0.1")"
  grep -qx 'forcecommand internal-sftp' <<<"${out}" || fail "${u} is not restricted to SFTP"
  out="$(timeout 10 ssh -i /root/client-key -o StrictHostKeyChecking=no "${u}@localhost" echo shell 2>/dev/null || true)"
  [ "${out}" != "shell" ] || fail "${u} gets a shell"
done
bash site/site-user-list.sh | awk '$1=="client1" && $4=="yes" {ok=1} END {exit !ok}' \
  || fail "site-user-list does not show the SFTP restriction"

sudo -H -u client1 ssh-keygen -q -t ed25519 -N "" -f /home/client1/.ssh/id_ed25519
useradd --create-home --shell /bin/bash git
install -d -m 0700 -o git -g git /home/git/.ssh
private_site() {
  bash site/site-create.sh --name=priv --user=client1 --domain=priv.test \
    --framework=generic --git-repo=git@localhost:/srv/git/myapp.git
}
if out="$(private_site 2>&1)"; then fail "cloned without a deploy key"; fi
grep -q 'Permission denied' <<<"${out}" || fail "git's error is not shown: ${out}"
install -m 0600 -o git -g git /home/client1/.ssh/id_ed25519.pub /home/git/.ssh/authorized_keys
private_site
[ -f /home/client1/webapps/priv/public/version.txt ] || fail "private repository not cloned"

# --- 7. A new Laravel project that stops half way is finished by a re-run -----
new_project() { bash site/site-create.sh --name=newapp --domain=newapp.test --framework=laravel; }
composer_path="$(command -v composer)"
mv "${composer_path}" "${composer_path}.real"   # same folder: it loads files relative to itself
# Stops after the project files, before the packages.
cat > "${composer_path}" <<'COMPOSER'
<?php
$args = array_slice($argv, 1);
if ($args[0] === 'create-project') $args[] = '--no-install';
passthru('php8.4 ' . escapeshellarg($argv[0] . '.real') . ' ' . implode(' ', array_map('escapeshellarg', $args)), $rc);
exit($args[0] === 'create-project' ? 1 : $rc);
COMPOSER
chmod 0755 "${composer_path}"
if new_project; then fail "site-create succeeded although composer failed"; fi
[ -f /home/litesoup/webapps/newapp/artisan ] || fail "test setup: no project files"
mv -f "${composer_path}.real" "${composer_path}"
new_project
grep -qx 'DB_CONNECTION=mysql' /home/litesoup/webapps/newapp/.env || fail "no MariaDB login in .env"
grep -q 'newapp.test' /etc/hosts || echo '127.0.0.1 newapp.test' >>/etc/hosts
code="$(curl -sS -o /dev/null -w '%{http_code}' http://newapp.test/)"
[ "${code}" = "200" ] || fail "finished project returned ${code}"

echo "06_laravel_git_webhook: PASS"

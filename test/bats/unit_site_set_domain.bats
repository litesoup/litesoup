#!/usr/bin/env bats

load test_helper

@test "site-set-domain help mentions --name and --new-domain" {
  run -0 bash "${REPO_ROOT}/site/site-set-domain.sh" --help
  assert_output --partial "--name=APP"
  assert_output --partial "--new-domain=NEW"
}

@test "site-set-domain --dry-run issues NO cert calls (guards steps 1 and 5)" {
  STUBS_FILE="${BATS_TEST_TMPDIR}/stubs.sh"
  cat >"${STUBS_FILE}" <<'STUBS'
require_root() { :; }
_find_vhost() { [ "$1" = "example.test" ] && echo "/etc/apache2/sites-available/example.test.conf"; }
existing_site_owner() { echo "litesoup"; }
existing_site_php() { echo "8.2"; }
existing_site_docroot() { echo "/home/litesoup/webapps/example.test"; }
write_vhost() { echo "VHOST: tls=${TLS_MODE} domain=${DOMAIN}"; }
certbot_obtain() { echo "OBTAIN: $*"; }
certbot_self_signed() { echo "SELFSIGNED: $*"; }
certbot_revoke() { echo "REVOKE: $*"; }
STUBS
  run -0 env LITESOUP_ALLOW_TEST_STUBS=1 LITESOUP_TEST_STUBS="${STUBS_FILE}" DRY_RUN=1 \
    bash "${REPO_ROOT}/site/site-set-domain.sh" \
      --domain=example.test --new-domain=new.test --tls=letsencrypt --email=admin@example.test --dry-run
  assert_output --partial "[DRYRUN] would re-issue TLS cert for new.test"
  assert_output --partial "[DRYRUN] would revoke old-domain cert for example.test"
  refute_output --partial "OBTAIN:"
  refute_output --partial "SELFSIGNED:"
  refute_output --partial "REVOKE:"
}

@test "site-set-domain without --dry-run calls cert functions" {
  STUBS_FILE="${BATS_TEST_TMPDIR}/stubs.sh"
  cat >"${STUBS_FILE}" <<'STUBS'
require_root() { :; }
_find_vhost() { [ "$1" = "example.test" ] && echo "/etc/apache2/sites-available/example.test.conf"; }
existing_site_owner() { echo "litesoup"; }
existing_site_php() { echo "8.2"; }
existing_site_docroot() { echo "/home/litesoup/webapps/example.test"; }
write_vhost() { echo "VHOST: tls=${TLS_MODE} domain=${DOMAIN}"; }
certbot_obtain() { echo "OBTAIN: $*"; }
certbot_self_signed() { echo "SELFSIGNED: $*"; }
certbot_revoke() { echo "REVOKE: $*"; }
a2dissite() { echo "A2DISSITE: $*"; }
systemctl() { echo "SYSTEMCTL: $*"; }
rm() { echo "RM: $*"; }
STUBS
  run -0 env LITESOUP_ALLOW_TEST_STUBS=1 LITESOUP_TEST_STUBS="${STUBS_FILE}" DRY_RUN=0 \
    bash "${REPO_ROOT}/site/site-set-domain.sh" \
      --domain=example.test --new-domain=new.test --tls=self-signed
  assert_output --partial "SELFSIGNED: new.test"
  assert_output --partial "REVOKE: example.test"
}

@test "site-set-domain requires --new-domain" {
  run -64 bash "${REPO_ROOT}/site/site-set-domain.sh" --name=myapp
  assert_output --partial "--new-domain=NEW is required"
}

# Stubs that log every step; certbot_obtain fails when FAIL_CERT=1.
write_step_stubs() {
  STUBS_FILE="${BATS_TEST_TMPDIR}/stubs.sh"
  cat >"${STUBS_FILE}" <<'STUBS'
require_root() { :; }
_find_vhost() { case "$1" in example.test|taken.test) echo "/etc/apache2/sites-available/$1.conf" ;; *) return 1 ;; esac; }
existing_site_owner() { echo "litesoup"; }
existing_site_php() { echo "8.4"; }
existing_site_docroot() { echo "/home/litesoup/webapps/example.test"; }
write_vhost() { echo "VHOST: tls=${TLS_MODE} domain=${DOMAIN}"; }
certbot_obtain() { echo "OBTAIN: $1"; [ "${FAIL_CERT:-0}" != "1" ]; }
certbot_revoke() { echo "REVOKE: $*"; }
webhook_move() { echo "WEBHOOK: $*"; }
a2dissite() { echo "A2DISSITE: $*" >&3; }
systemctl() { echo "SYSTEMCTL: $*"; }
rm() { echo "RM: $*"; }
exec 3>&1
STUBS
}

set_domain() {
  env LITESOUP_ALLOW_TEST_STUBS=1 LITESOUP_TEST_STUBS="${STUBS_FILE}" DRY_RUN=0 \
    bash "${REPO_ROOT}/site/site-set-domain.sh" --domain=example.test "$@"
}

@test "site-set-domain letsencrypt: HTTP vhost, then cert, then HTTPS vhost, then old site" {
  write_step_stubs
  run -0 set_domain --new-domain=new.test --tls=letsencrypt --email=a@example.test
  steps="$(grep -E '^(VHOST|OBTAIN|A2DISSITE|WEBHOOK|REVOKE)' <<<"${output}")"
  assert_equal "${steps}" "VHOST: tls=none domain=new.test
OBTAIN: new.test
VHOST: tls=letsencrypt domain=new.test
A2DISSITE: example.test.conf
WEBHOOK: example.test new.test
REVOKE: example.test"
}

@test "site-set-domain letsencrypt failure removes only the new vhost" {
  write_step_stubs
  FAIL_CERT=1 run -1 set_domain --new-domain=new.test --tls=letsencrypt --email=a@example.test
  assert_output --partial "A2DISSITE: new.test.conf"
  assert_output --partial "RM: -f /etc/apache2/sites-available/new.test.conf /etc/litesoup/vhost/new.test.conf"
  assert_output --partial "the site still uses example.test"
  refute_output --partial "A2DISSITE: example.test.conf"
  refute_output --partial "sites-available/example.test.conf"
  refute_output --partial "WEBHOOK:"
  refute_output --partial "REVOKE:"
}

@test "site-set-domain refuses a domain that another site uses, or the same domain" {
  write_step_stubs
  for d in taken.test example.test; do
    run -1 set_domain --new-domain="${d}" --tls=none
    assert_output --partial "${d} is already used by a site on this server"
    refute_output --partial "VHOST:"
    refute_output --partial "RM:"
  done
}

@test "site-set-domain keeps the 6G firewall on, also on the temporary HTTP vhost" {
  write_step_stubs
  export LITESOUP_WAF_DIR="${BATS_TEST_TMPDIR}/waf"
  mkdir -p "${LITESOUP_WAF_DIR}"
  echo 'write_vhost() { echo "VHOST: tls=${TLS_MODE} waf=${WAF_ENABLED:-0}"; }' >>"${STUBS_FILE}"

  run -0 set_domain --new-domain=new.test --tls=letsencrypt --email=a@example.test
  assert_line "VHOST: tls=none waf=0"

  touch "${LITESOUP_WAF_DIR}/example.test.conf"
  run -0 set_domain --new-domain=new.test --tls=letsencrypt --email=a@example.test
  assert_line "VHOST: tls=none waf=1"
  assert_line "VHOST: tls=letsencrypt waf=1"
  assert_line --partial "${LITESOUP_WAF_DIR}/example.test.conf"

  FAIL_CERT=1 run -1 set_domain --new-domain=new.test --tls=letsencrypt --email=a@example.test
  assert_output --partial "${LITESOUP_WAF_DIR}/new.test.conf"
  refute_output --partial "${LITESOUP_WAF_DIR}/example.test.conf"
}

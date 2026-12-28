#!/usr/bin/env bats
# write_vhost puts the 6G firewall rules in the HTTP and the HTTPS vhost.

load test_helper

# render TLS_MODE WAF_ENABLED -> the rendered vhost
render() {
  # Write the vhost to the test folder instead of /etc.
  python3() { command python3 -c "${2//\/etc\/apache2\/sites-available/${BATS_TEST_TMPDIR}}"; }
  a2enmod() { :; }
  a2ensite() { :; }
  apache2ctl() { :; }
  systemctl() { :; }
  refresh_fail2ban_logs() { :; }
  TLS_MODE="$1" WAF_ENABLED="$2" write_vhost
  cat "${BATS_TEST_TMPDIR}/example.test.conf"
}

setup() {
  export LITESOUP_WAF_DIR="${BATS_TEST_TMPDIR}/waf" LITESOUP_VHOST_META_DIR="${BATS_TEST_TMPDIR}/meta"
  source "${REPO_ROOT}/install/lib/common.sh"
  source "${REPO_ROOT}/install/lib/php.sh"
  source "${REPO_ROOT}/install/lib/certbot.sh"
  source "${REPO_ROOT}/site/_vhost_render.sh"
  trap - ERR
  DOMAIN=example.test SITE_USER=u PHP_VERSION=8.4
  DOCROOT=/home/u/webapps/app VHOST_DOCROOT=/home/u/webapps/app
}

@test "vhost: --waf puts the rules in both the HTTP and the HTTPS block" {
  run -0 render self-signed 1
  blocks="$(awk '/^<VirtualHost/ {b=$2} /IncludeOptional .*waf\/example.test.conf/ {print b}' <<<"${output}")"
  assert_equal "${blocks}" "*:80>
*:443>"
}

@test "vhost: no firewall rules without --waf" {
  run -0 render self-signed 0
  assert_output --partial "<VirtualHost *:443>"
  refute_output --partial "IncludeOptional"
}

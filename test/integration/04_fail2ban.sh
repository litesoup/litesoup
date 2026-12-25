#!/usr/bin/env bash
# Proves the Apache-side fail2ban jails actually BAN, not just that they load.
# `fail2ban-client status JAIL` succeeds for a jail that watches nothing, which
# is how these jails stayed inert on Ubuntu 24.04 (distro [DEFAULT] backend =
# systemd makes fail2ban ignore logpath).
set -Eeuo pipefail
trap 'echo "FAIL @ ${BASH_SOURCE##*/}:${LINENO}: ${BASH_COMMAND}" >&2' ERR
cd /opt/litesoup

systemctl is-active --quiet apache2 || bash install/install-stack.sh
systemctl is-active --quiet fail2ban

LOG_DIR=/var/log/apache2
DOMAIN=f2b.test

# Created AFTER fail2ban started: its log must be picked up without a manual
# fail2ban reload.
bash site/site-create.sh --name=f2b-test --domain="${DOMAIN}" --tls=self-signed

watches() {
  fail2ban-client get "$1" logpath | grep -qF "$2" \
    || { echo "FAIL: jail $1 does not watch $2" >&2; fail2ban-client get "$1" logpath >&2; exit 1; }
}
watches wp-login       "${LOG_DIR}/${DOMAIN}-ssl-access.log"
watches apache-badbots "${LOG_DIR}/${DOMAIN}-ssl-access.log"
watches apache-auth    "${LOG_DIR}/${DOMAIN}-ssl-error.log"

# The ban must reach the firewall: fail2ban lists an IP as banned even when its
# ban command failed.
in_firewall() {
  { iptables -S 2>/dev/null; nft list ruleset 2>/dev/null; } | grep -F "$1" >/dev/null
}
expect_ban() {
  local jail="$1" ip="$2"
  for _ in $(seq 1 20); do
    if fail2ban-client get "${jail}" banip | grep -F "${ip}" >/dev/null && in_firewall "${ip}"; then
      echo "[chk] ${jail} banned ${ip}"
      return 0
    fi
    sleep 1
  done
  echo "FAIL: ${jail} did not ban ${ip}" >&2
  fail2ban-client status "${jail}" >&2
  tail -20 /var/log/fail2ban.log >&2
  exit 1
}

# Addresses from the documentation ranges (RFC 5737).
access_line() { # IP REQUEST USER_AGENT [STATUS]
  printf '%s - - [%s] "%s HTTP/1.1" %s 1234 "-" "%s"\n' \
    "$1" "$(date '+%d/%b/%Y:%H:%M:%S %z')" "$2" "${4:-200}" "$3"
}

# An admin: opens the login page often and logs in successfully (302). Written
# first, so it has been read by the time the bans below appear.
for _ in $(seq 1 25); do
  access_line 203.0.113.50 "GET /wp-login.php" "Mozilla/5.0"
  access_line 203.0.113.50 "POST /wp-login.php" "Mozilla/5.0" 302
done >> "${LOG_DIR}/${DOMAIN}-ssl-access.log"
for _ in $(seq 1 20); do
  access_line 203.0.113.10 "POST /wp-login.php" "Mozilla/5.0"
done >> "${LOG_DIR}/${DOMAIN}-ssl-access.log"
access_line 203.0.113.20 "GET /" "Mozilla/3.0 (compatible; Indy Library)" \
  >> "${LOG_DIR}/${DOMAIN}-ssl-access.log"
for _ in $(seq 1 5); do
  printf '[%s] [authz_core:error] [pid 1:tid 1] [client 203.0.113.30:5000] AH01630: client denied by server configuration: /srv/x\n' \
    "$(date '+%a %b %d %H:%M:%S.000000 %Y')"
done >> "${LOG_DIR}/${DOMAIN}-ssl-error.log"
# Ordinary traffic and a few failed logins stay below every threshold.
for _ in 1 2 3; do
  access_line 203.0.113.40 "POST /wp-login.php" "Mozilla/5.0"
done >> "${LOG_DIR}/${DOMAIN}-ssl-access.log"

expect_ban wp-login       203.0.113.10
expect_ban apache-badbots 203.0.113.20
expect_ban apache-auth    203.0.113.30
for ip in 203.0.113.40 203.0.113.50; do
  if in_firewall "${ip}"; then
    echo "FAIL: normal visitor or admin ${ip} was banned" >&2
    exit 1
  fi
done

for jail in wp-login apache-badbots apache-auth; do
  fail2ban-client set "${jail}" unbanip 203.0.113.10 203.0.113.20 203.0.113.30 >/dev/null || true
done
bash site/site-delete.sh --domain="${DOMAIN}" --purge-db

echo "04_fail2ban: PASS"

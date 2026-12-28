#!/usr/bin/env bash
# harden/harden-fail2ban.sh — configure fail2ban with managed sshd + apache-auth jails.
# Usage: sudo bash harden-fail2ban.sh [--dry-run] [--help]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../install/lib/common.sh
source "${SCRIPT_DIR}/../install/lib/common.sh"

JAIL_DIR="/etc/fail2ban/jail.d"
SSHD_JAIL="${JAIL_DIR}/litesoup-sshd.local"
APACHE_JAIL="${JAIL_DIR}/litesoup-apache-auth.local"
APACHE_LOG_DIR="/var/log/apache2"

# Detect the active sshd Port from the FULL config chain, including
# /etc/ssh/sshd_config.d/*.conf drop-ins (where cloud-init / VPS
# providers commonly set a non-standard port). Must match the same
# function in harden-firewall.sh — if these diverge, the firewall
# opens one port while fail2ban watches a different one (= no SSH
# brute-force protection).
#
# Primary method: `sshd -T` (resolves the full include chain).
# Fallback: manual awk over /etc/ssh/sshd_config.
# Ultimate fallback: 22.
detect_ssh_port() {
  local port=""
  if command -v sshd &>/dev/null; then
    # Fails while /run/sshd is missing (socket-activated SSH that nobody has
    # connected to yet); the fallback below handles that.
    port="$(sshd -T 2>/dev/null | sed -n 's/^port //p' | tail -1 || true)"
  fi
  if [ -z "${port}" ]; then
    local conf="/etc/ssh/sshd_config"
    if [ -r "${conf}" ]; then
      port="$(awk '
        /^[[:space:]]*#/ { next }
        {
          sub(/^[[:space:]]+/, "")
          if ($1 == "Port" && $2 ~ /^[0-9]+$/) last = $2
        }
        END { if (last != "") print last }
      ' "${conf}")"
    fi
  fi
  printf '%s' "${port:-22}"
}

usage() {
  cat <<'EOF'
litesoup harden-fail2ban — install + configure fail2ban

Usage: sudo bash harden-fail2ban.sh [options]

Options:
  --dry-run   Print actions without executing
  --help      Show this help

Installs fail2ban (if missing) and writes four managed jails under
/etc/fail2ban/jail.d/:
  - litesoup-sshd.local         [sshd] — systemd backend, 3 retries / 1h ban
  - litesoup-apache-auth.local  [apache-auth] — apache2 error logs, 5 retries
  - litesoup-apache-badbots.local  [apache-badbots] — scanner user agents, 1 hit / 7d ban
  - litesoup-wp-login.local     [wp-login] — /wp-login.php brute-force in access
    logs (catches 200/302 that apache-auth misses), 8 retries / 4h ban

The apache-auth jail is skipped (with a warning) if /var/log/apache2/ is
absent (Apache not installed).

Idempotent: jail files are only rewritten when content differs; fail2ban is
only restarted when at least one file changed (active bans are kept).
EOF
}

# write_jail_if_changed PATH CONTENT
# Writes CONTENT to PATH (mode 0644 root:root) only if it differs from the
# current file. Sets the global `changed` flag to 1 on write.
write_jail_if_changed() {
  local path="$1" content="$2"

  if [ "${DRY_RUN}" = "1" ]; then
    if [ -f "${path}" ] && printf '%s' "${content}" | cmp -s - "${path}"; then
      log_info "[DRYRUN] ${path} already up to date"
    else
      log_info "[DRYRUN] would write ${path} (mode 0644 root:root)"
      changed=1
    fi
    return 0
  fi

  local tmp
  tmp="$(mktemp)"
  printf '%s' "${content}" > "${tmp}"
  if [ -f "${path}" ] && cmp -s "${tmp}" "${path}"; then
    log_info "fail2ban: ${path} already up to date"
    rm -f "${tmp}"
  else
    log_info "fail2ban: writing ${path}"
    install -m 0644 -o root -g root "${tmp}" "${path}"
    rm -f "${tmp}"
    changed=1
  fi
}

main() {
  local arg
  for arg in "$@"; do
    case "${arg}" in
      --dry-run) DRY_RUN=1 ;;
      --help|-h) usage; exit 0 ;;
      *) log_error "unknown argument: ${arg}"; usage; exit 64 ;;
    esac
  done
  export DRY_RUN

  require_root

  # 1. Install fail2ban if the binary is missing.
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    log_info "fail2ban: installing package"
    run_or_dryrun env DEBIAN_FRONTEND=noninteractive apt-get update -y
    run_or_dryrun env DEBIAN_FRONTEND=noninteractive apt-get install -y fail2ban
  else
    log_info "fail2ban: package already installed"
  fi

  # /etc/fail2ban/jail.d/ is created by the package; sanity-check.
  if [ "${DRY_RUN}" != "1" ] && [ ! -d "${JAIL_DIR}" ]; then
    log_error "fail2ban: ${JAIL_DIR} missing after install"
    exit 1
  fi

  local changed=0

  # 2. sshd jail — always managed. Port matches sshd_config so fail2ban
  #    actually watches the port sshd is listening on (not just `ssh` →
  #    /etc/services 22, which silently misses non-default ports).
  local ssh_port
  ssh_port="$(detect_ssh_port)"
  log_info "fail2ban: sshd jail will watch port ${ssh_port}/tcp"
  local sshd_content
  sshd_content="$(cat <<EOF
# /etc/fail2ban/jail.d/litesoup-sshd.local — managed by litesoup harden-fail2ban.sh.
# Re-running harden-fail2ban.sh may overwrite this file.
[sshd]
enabled = true
port = ${ssh_port}
maxretry = 3
bantime = 3600
findtime = 600
backend = systemd
EOF
)"
  write_jail_if_changed "${SSHD_JAIL}" "${sshd_content}"$'\n'

  # 3. apache-auth jail — only if Apache log dir exists.
  #
  # 🔴 Every jail that reads log FILES must set `backend = polling`. Ubuntu 24.04's
  # defaults-debian.conf sets `backend = systemd` under [DEFAULT], which makes
  # fail2ban ignore `logpath`: the jail loads, reports a healthy status, and
  # never matches anything.
  local apache_skipped=0
  if [ -d "${APACHE_LOG_DIR}" ]; then
    local apache_content
    apache_content="$(cat <<'EOF'
# /etc/fail2ban/jail.d/litesoup-apache-auth.local — managed by litesoup harden-fail2ban.sh.
# Re-running harden-fail2ban.sh may overwrite this file.
[apache-auth]
enabled = true
port = http,https
backend = polling
logpath = /var/log/apache2/*error.log
maxretry = 5
bantime = 3600
EOF
)"
    write_jail_if_changed "${APACHE_JAIL}" "${apache_content}"$'\n'

    # 3b. apache-badbots jail — blocks known scanner user agents at the
    #     fail2ban level (complements the vhost-level WAF rules).
    local badbots_content
    badbots_content="$(cat <<'EOF'
# /etc/fail2ban/jail.d/litesoup-apache-badbots.local — managed by litesoup harden-fail2ban.sh.
# Re-running harden-fail2ban.sh may overwrite this file.
[apache-badbots]
enabled = true
port = http,https
backend = polling
logpath = /var/log/apache2/*access.log
maxretry = 1
bantime = 604800
findtime = 86400
EOF
)"
    local BADBOTS_JAIL="${JAIL_DIR}/litesoup-apache-badbots.local"
    write_jail_if_changed "${BADBOTS_JAIL}" "${badbots_content}"$'\n'

    # 3c. wp-login jail — catches wp-login.php brute-force, where every failed
    #     login returns 200. The stock apache-auth jail only sees 401/403 auth failures
    #     (error log), so it is BLIND to wp-login brute-force; this jail matches
    #     the access log instead. Managed filter + jail, idempotent.
    #
    #     *access.log covers HTTP and HTTPS sites, and always matches Apache's
    #     own access.log. With only the *-ssl-access.log glob, a fresh box (no
    #     TLS site yet) has no matching file and fail2ban refuses to start.
    #
    #     Ban through the distro default (nftables), not a hardcoded iptables
    #     action: iptables only arrives with ufw, so on a --skip-hardening box
    #     fail2ban would report the IP as banned while blocking nothing.
    local WP_LOGIN_FILTER="/etc/fail2ban/filter.d/litesoup-wp-login.conf"
    local wp_login_filter_content
    wp_login_filter_content="$(cat <<'EOF'
# /etc/fail2ban/filter.d/litesoup-wp-login.conf — managed by litesoup harden-fail2ban.sh.
# Matches POST to /wp-login.php only (GET = admin opening login page / expired
# session) and ignores 302 (successful login) so a real admin editing the site
# is never banned. A failed login returns 200.
[Definition]
failregex = ^<HOST> -[^"]*"POST /wp-login\.php[^"]*"
ignoreregex = ^<HOST> -[^"]*"POST /wp-login\.php[^"]*" 302 \d+
EOF
)"
    write_jail_if_changed "${WP_LOGIN_FILTER}" "${wp_login_filter_content}"$'\n'

    local WP_LOGIN_JAIL="${JAIL_DIR}/litesoup-wp-login.local"
    local wp_login_content
    wp_login_content="$(cat <<'EOF'
# /etc/fail2ban/jail.d/litesoup-wp-login.local — managed by litesoup harden-fail2ban.sh.
# Re-running harden-fail2ban.sh may overwrite this file.
[wp-login]
enabled = true
port = http,https
filter = litesoup-wp-login
backend = polling
logpath = /var/log/apache2/*access.log
maxretry = 20
findtime = 600
bantime = 14400
banaction = %(banaction_allports)s
EOF
)"
    write_jail_if_changed "${WP_LOGIN_JAIL}" "${wp_login_content}"$'\n'
  else
    apache_skipped=1
    log_warn "fail2ban: ${APACHE_LOG_DIR} not found — skipping apache-auth jail (Apache not installed?)"
  fi

  # 4. Enable + start fail2ban.
  #
  # Detect whether this call actually STARTED the service: if it did, the jails
  # written above are already loaded and the step-5 restart is both redundant and
  # racy (see below).
  local started_here=0
  if [ "${DRY_RUN}" != "1" ]; then
    if ! systemctl is-active --quiet fail2ban; then
      started_here=1
    fi
    if ! systemctl enable --now fail2ban; then
      # Bare "Job for fail2ban.service failed." tells us nothing — dump the
      # journal so the next person does not have to re-derive it.
      log_error "fail2ban: systemctl enable --now failed — diagnostics below"
      systemctl status fail2ban --no-pager -l 2>&1 | tail -30 >&2 || true
      journalctl -u fail2ban --no-pager -n 50 2>&1 | tail -40 >&2 || true
      exit 1
    fi
  else
    run_or_dryrun systemctl enable --now fail2ban
  fi

  # 5. Restart only if any managed file changed AND the service was already
  #    running before this call.
  #
  # Restart, not reload: when a jail's ban action changes, a reload drops the old
  # action without adding the new one ("No actions for jail wp-login"), and the
  # jail then reports bans that block nothing. Active bans survive a restart --
  # fail2ban restores them from its database.
  #
  # 🔴 Do NOT restart or reload straight after `enable --now`: systemd starts fail2ban
  # asynchronously, so the immediately-following `fail2ban-client reload` runs
  # before the server socket is up and dies with "ERROR Could not find server"
  # (exit 255). Uncaught under `set -e`, that aborted the whole install at stage
  # 13. It is also pointless — a freshly started server has already read the new
  # jail files. Observed deterministically in CI and on a fresh container
  # (2026-11).
  if [ "${changed}" = "1" ] && [ "${started_here}" = "0" ]; then
    run_or_dryrun systemctl restart fail2ban
  elif [ "${changed}" = "1" ]; then
    log_info "fail2ban: started with the new jails — restart not needed"
  else
    log_info "fail2ban: no jail file changes — skipping restart"
  fi

  # 6. Smoke tests + final status (skipped in dry-run).
  if [ "${DRY_RUN}" = "1" ]; then
    log_info "[DRYRUN] would run: fail2ban-client status sshd"
    [ "${apache_skipped}" = "0" ] && log_info "[DRYRUN] would run: fail2ban-client status apache-auth" && log_info "[DRYRUN] would run: fail2ban-client status apache-badbots" && log_info "[DRYRUN] would run: fail2ban-client status wp-login"
    log_info "[DRYRUN] would run: fail2ban-client status"
    return 0
  fi

  # Give fail2ban a moment to register its jails; wp-login is the last one.
  local _i
  for _i in $(seq 1 10); do
    if fail2ban-client status sshd >/dev/null 2>&1 \
        && { [ "${apache_skipped}" = "1" ] || fail2ban-client status wp-login >/dev/null 2>&1; }; then
      break
    fi
    sleep 1
  done

  if ! fail2ban-client status sshd; then
    log_error "fail2ban: sshd jail failed to load"
    exit 1
  fi
  log_info "fail2ban: sshd jail loaded"

  if [ "${apache_skipped}" = "0" ]; then
    if ! fail2ban-client status apache-auth; then
      log_error "fail2ban: apache-auth jail failed to load"
      exit 1
    fi
    log_info "fail2ban: apache-auth jail loaded"
    if ! fail2ban-client status apache-badbots; then
      log_error "fail2ban: apache-badbots jail failed to load"
      exit 1
    fi
    log_info "fail2ban: apache-badbots jail loaded"
    if ! fail2ban-client status wp-login; then
      log_error "fail2ban: wp-login jail failed to load"
      exit 1
    fi
    log_info "fail2ban: wp-login jail loaded"
  fi

  fail2ban-client status
}

main "$@"

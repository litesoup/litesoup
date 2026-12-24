#!/usr/bin/env bash
# site/_webhook.sh -- webhook files and systemd units shared by
# site-set-webhook.sh, site-set-domain.sh and site-delete.sh. Not meant to be executed directly.
#
# A webhook is keyed by domain: LITESOUP_WEBHOOK_DIR/<domain>.conf plus the
# litesoup-webhook@<domain> socket and service units.
# Requires: install/lib/common.sh sourced first.

[ -n "${LITESOUP_WEBHOOK_SH:-}" ] && return 0
LITESOUP_WEBHOOK_SH=1

# Overridable for bats.
LITESOUP_WEBHOOK_DIR="${LITESOUP_WEBHOOK_DIR:-/etc/litesoup/webhooks}"
WEBHOOK_UNIT_DIR="${LITESOUP_WEBHOOK_UNIT_DIR:-/etc/systemd/system}"
WEBHOOK_LISTENER="/usr/lib/litesoup/site/webhook-listener.py"

# webhook_write_units DOMAIN PORT -- write the socket and service units.
webhook_write_units() {
  local domain="${1:?domain required}" port="${2:?port required}"
  local unit="${WEBHOOK_UNIT_DIR}/litesoup-webhook@${domain}"

  # Socket unit — systemd listens on the port and starts the service of the same
  # name on the first request. Accept=no hands it the listening socket; with
  # Accept=yes systemd would look for a differently named template unit.
  cat > "${unit}.socket" <<SOCKETEOF || return 1
[Unit]
Description=litesoup webhook socket for ${domain}

[Socket]
ListenStream=${port}
Accept=no

[Install]
WantedBy=sockets.target
SOCKETEOF

  # Service unit — answers requests, exits when idle
  cat > "${unit}.service" <<SERVICEEOF || return 1
[Unit]
Description=litesoup webhook handler for ${domain}
After=network-online.target

[Service]
Type=simple
ExecStart=${WEBHOOK_LISTENER} ${domain}
User=root
# Timeout: some deploys (composer, npm) can be slow
TimeoutStopSec=180
SERVICEEOF
}

# webhook_delete_files DOMAIN -- remove the config and units (already stopped).
webhook_delete_files() {
  local domain="${1:?domain required}"
  rm -f "${LITESOUP_WEBHOOK_DIR}/${domain}.conf" \
        "${WEBHOOK_UNIT_DIR}/litesoup-webhook@${domain}.service" \
        "${WEBHOOK_UNIT_DIR}/litesoup-webhook@${domain}.socket"
}

# webhook_remove DOMAIN -- stop a site's webhook, close its port and remove its
# files. No-op when the site has no webhook.
webhook_remove() {
  local domain="${1:?domain required}" unit
  unit="litesoup-webhook@${domain}"
  if [ ! -f "${LITESOUP_WEBHOOK_DIR}/${domain}.conf" ] \
     && [ ! -f "${WEBHOOK_UNIT_DIR}/${unit}.socket" ] \
     && [ ! -f "${WEBHOOK_UNIT_DIR}/${unit}.service" ]; then
    return 0
  fi
  # The socket first: it would start the service again.
  run_or_dryrun systemctl disable --now "${unit}.socket" \
    || log_warn "webhook: could not stop ${unit}.socket"
  run_or_dryrun systemctl stop "${unit}.service" \
    || log_warn "webhook: could not stop ${unit}.service"
  run_or_dryrun webhook_delete_files "${domain}"
  run_or_dryrun systemctl daemon-reload
}

# webhook_move OLD NEW -- move a site's webhook to its new domain, keeping the
# port, secret, branch and post-deploy command. No-op when OLD has no webhook.
# Returns 1 when it fails; the webhook of OLD is then started again.
webhook_move() {
  local old="${1:?old domain required}" new="${2:?new domain required}"
  local old_conf="${LITESOUP_WEBHOOK_DIR}/${old}.conf"
  local new_conf="${LITESOUP_WEBHOOK_DIR}/${new}.conf"
  local old_unit="litesoup-webhook@${old}" new_unit="litesoup-webhook@${new}" port
  [ -f "${old_conf}" ] || return 0

  if [ "${DRY_RUN}" = "1" ]; then
    log_info "[DRYRUN] would move the webhook from ${old} to ${new} (same port and secret)"
    return 0
  fi

  port="$(sed -n 's/^ListenStream=//p' "${WEBHOOK_UNIT_DIR}/${old_unit}.socket" 2>/dev/null || true)"
  if [ -z "${port}" ]; then
    log_error "webhook: no port found in ${WEBHOOK_UNIT_DIR}/${old_unit}.socket"
    return 1
  fi

  # The secret must never be readable by others, not even for a moment.
  if install -m 0600 /dev/null "${new_conf}" \
     && sed -e "s/^WEBHOOK_DOMAIN=.*/WEBHOOK_DOMAIN=${new}/" \
            -e "s/^# litesoup webhook config for .*/# litesoup webhook config for ${new}/" \
            "${old_conf}" > "${new_conf}" \
     && webhook_write_units "${new}" "${port}" \
     && systemctl daemon-reload; then
    # Both sockets use the same port, so the old one has to stop first.
    systemctl disable --now "${old_unit}.socket" 2>/dev/null || true
    systemctl stop "${old_unit}.service" 2>/dev/null || true
    if systemctl enable --now "${new_unit}.socket"; then
      webhook_delete_files "${old}"
      systemctl daemon-reload || true
      log_info "webhook: moved from ${old} to ${new} (port ${port}, same secret)"
      return 0
    fi
  fi

  log_error "webhook: could not move from ${old} to ${new}; restoring ${old}"
  systemctl disable --now "${new_unit}.socket" 2>/dev/null || true
  webhook_delete_files "${new}"
  systemctl daemon-reload || true
  systemctl enable --now "${old_unit}.socket" \
    || log_error "webhook: ${old_unit}.socket did not start again"
  return 1
}

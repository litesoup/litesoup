#!/bin/bash
# fix-fail2ban-fleet.sh — run as root on one host. Idempotent.
#
# Fixes found in the 2026-12-24 fleet audit:
#   1. Jails with a `logpath` were blind because /etc/fail2ban/jail.d/defaults-debian.conf
#      sets [DEFAULT] backend = systemd, which ignores logpath. Add `backend = polling`.
#   2. The wp-login filter counted GET as well -> real admins (opening the login page /
#      expired session) got banned. Replace with POST-only + ignore 302, maxretry 20.
#   3. Missing apache-auth / apache-badbots jails on Apache boxes.
#   4. Missing /etc/fail2ban/jail.local (ignoreip for internal fleet IPs) -> fail2ban could
#      ban a fleet host. Create a minimal one when absent.
#   5. Add the 4xx scanner-flood jail ONLY where the access log provably holds real client
#      IPs (mod_remoteip + trusted proxies linked AND no Cloudflare edge IP in $1).
#
# Usage: ssh root@<ip> 'bash -s' < fix-fail2ban-fleet.sh
#        FORCE_4XXSCAN=0 to skip step 5, DRY_RUN=1 to only print.
#        EXTRA_IGNOREIP="203.0.113.10 203.0.113.11" lists your own servers, for step 4:
#        ssh root@<ip> 'EXTRA_IGNOREIP="203.0.113.10" bash -s' < fix-fail2ban-fleet.sh
set -u
JD=/etc/fail2ban/jail.d
FD=/etc/fail2ban/filter.d
STAMP=$(date +%Y%m%d%H%M)
BK="/root/fail2ban-backup-$STAMP"
DRY=${DRY_RUN:-0}
EXTRA_IGNOREIP=${EXTRA_IGNOREIP:-}
CHANGED=0
say() { echo "$@"; }
do_run() { if [ "$DRY" = 1 ]; then echo "    [dry-run] $*"; else "$@"; fi; }

[ -d /etc/fail2ban ] || { echo "RESULT=NO_FAIL2BAN"; exit 0; }
systemctl is-active --quiet fail2ban || { echo "RESULT=F2B_INACTIVE"; exit 0; }

if [ "$DRY" != 1 ] && [ ! -d "$BK" ]; then cp -a /etc/fail2ban "$BK"; say "BACKUP $BK"; fi

# ---- 1. backend = polling on every jail stub that declares logpath
for f in "$JD"/*; do
  [ -f "$f" ] || continue
  grep -qE '^[[:space:]]*logpath[[:space:]]*=' "$f" || continue
  if grep -qE '^[[:space:]]*backend[[:space:]]*=' "$f"; then
    if grep -qE '^[[:space:]]*backend[[:space:]]*=[[:space:]]*systemd' "$f"; then
      do_run sed -i -E 's/^([[:space:]]*)backend[[:space:]]*=[[:space:]]*systemd/\1backend = polling/' "$f"
      say "FIX backend systemd->polling in $f"; CHANGED=1
    fi
  else
    do_run sed -i -E 's/^([[:space:]]*logpath[[:space:]]*=.*)$/\1\nbackend = polling/' "$f"
    say "FIX backend=polling added to $f"; CHANGED=1
  fi
done

# ---- 2. wp-login filter: POST-only, ignore 302 (successful login)
#      Fix whichever filter file the jail actually references.
WL_FILTER_BODY='# fleet standard (litesoup) — POST-only, 302 (successful login) ignored,
# so a real admin opening wp-login.php or with an expired session is never banned.
[Definition]
failregex = ^<HOST> -[^"]*"POST /wp-login\.php[^"]*"
ignoreregex = ^<HOST> -[^"]*"POST /wp-login\.php[^"]*" 302 \d+'
# Any wp-login jail must be able to resolve its filter: if the jail says
# `litesoup-wp-login` the file must EXIST, otherwise `fail2ban-client -t` fails and the
# whole reload is refused. Create it when missing; rewrite it when it still counts GET.
for f in "$JD"/*wp-login*; do
  [ -f "$f" ] || continue
  case "$f" in *.bak*) continue ;; esac
  FNAME=$(grep -oE '^[[:space:]]*filter[[:space:]]*=[[:space:]]*\S+' "$f" | tail -1 | sed -E 's/.*=[[:space:]]*//')
  [ -n "$FNAME" ] || FNAME=litesoup-wp-login
  FF="$FD/$FNAME.conf"
  # NOTE: `grep -c` prints "0" AND exits 1 when nothing matches — `$(grep -c … || echo 0)`
  # would capture "0\n0" and never be `= 0`, silently skipping the fix.
  CNT=$(grep -c 'POST /wp-login' "$FF" 2>/dev/null || true)
  if [ ! -f "$FF" ] || [ "${CNT:-0}" = 0 ]; then
    if [ "$DRY" = 1 ]; then echo "    [dry-run] write filter $FF"; else
      { echo "# /etc/fail2ban/filter.d/$FNAME.conf — managed by CODETOT fleet fix."; echo "$WL_FILTER_BODY"; } > "$FF"
    fi
    say "FIX filter $FNAME.conf (missing or counting GET)"; CHANGED=1
  fi
  if grep -qE '^[[:space:]]*maxretry[[:space:]]*=' "$f" && ! grep -qE '^[[:space:]]*maxretry[[:space:]]*=[[:space:]]*20[[:space:]]*$' "$f"; then
    do_run sed -i -E 's/^([[:space:]]*)maxretry[[:space:]]*=.*/\1maxretry = 20/' "$f"
    say "FIX wp-login maxretry=20 in $f"; CHANGED=1
  fi
  # logpath must match at least one existing file or fail2ban refuses to start the jail.
  if grep -qE '^\s*logpath\s*=\s*/var/log/apache2/\*-ssl-access\.log\s*$' "$f" \
     && [ -z "$(ls /var/log/apache2/*-ssl-access.log 2>/dev/null)" ]; then
    do_run sed -i -E 's#^([[:space:]]*logpath[[:space:]]*=[[:space:]]*)/var/log/apache2/\*-ssl-access\.log[[:space:]]*$#\1/var/log/apache2/*access.log#' "$f"
    say "FIX wp-login logpath -> *access.log (no ssl logs on this box)"; CHANGED=1
  fi
done

# ---- 3. jail.local: must exist (ignoreip is load-bearing)
if [ ! -f /etc/fail2ban/jail.local ]; then
  if [ "$DRY" = 1 ]; then echo "    [dry-run] create jail.local"; else
    cat > /etc/fail2ban/jail.local <<EOF
# /etc/fail2ban/jail.local — fleet default (litesoup). Kept separate from the managed
# jail.d/litesoup-*.local files so re-running harden-fail2ban.sh is safe.
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1${EXTRA_IGNOREIP:+ $EXTRA_IGNOREIP}
bantime = 3600
findtime = 600
maxretry = 5
EOF
  fi
  say "FIX created missing /etc/fail2ban/jail.local (fleet ignoreip)"; CHANGED=1
fi

# ---- 4. jail parity on Apache boxes
if systemctl is-active --quiet apache2; then
  if [ ! -f "$JD/litesoup-apache-auth.local" ]; then
    if [ "$DRY" = 1 ]; then echo "    [dry-run] add apache-auth jail"; else
      printf '%s\n' '# fleet standard (litesoup)' '[apache-auth]' 'enabled = true' 'port = http,https' \
        'logpath = /var/log/apache2/*error.log' 'backend = polling' 'maxretry = 5' 'bantime = 3600' \
        > "$JD/litesoup-apache-auth.local"; fi
    say "FIX added apache-auth jail"; CHANGED=1
  fi
  if [ ! -f "$JD/litesoup-apache-badbots.local" ]; then
    if [ "$DRY" = 1 ]; then echo "    [dry-run] add apache-badbots jail"; else
      printf '%s\n' '# fleet standard (litesoup)' '[apache-badbots]' 'enabled = true' 'port = http,https' \
        'logpath = /var/log/apache2/*access.log' 'backend = polling' 'maxretry = 1' 'bantime = 604800' \
        'findtime = 86400' > "$JD/litesoup-apache-badbots.local"; fi
    say "FIX added apache-badbots jail"; CHANGED=1
  fi
fi

# ---- 5. 4xx scanner-flood jail — only when the log provably holds real client IPs
FOURXX=0
if [ "${FORCE_4XXSCAN:-1}" = 1 ] && systemctl is-active --quiet apache2; then
  # Decisive test: an iptables ban is only safe when NO site on this box is
  # Cloudflare-proxied. A proxied site resolves to a CF anycast range; a direct
  # site resolves to the origin IP.
  DOTS=$(grep -Rhs -E '^[[:space:]]*(ServerName|ServerAlias)' /etc/apache2/sites-enabled/ 2>/dev/null \
         | sed -E 's/^[[:space:]]*(ServerName|ServerAlias)[[:space:]]+//' | tr ' ' '\n' \
         | grep -vE '^\*|^$|\.local$' | sort -u)
  PROXIED=0
  UNRESOLVED=0
  for d in $DOTS; do
    # DNS can hang on a box with a dead resolver — never let one lookup stall the run.
    res=$(timeout 3 getent ahostsv4 "$d" 2>/dev/null | awk 'NR==1{print $1}')
    if [ -z "$res" ]; then UNRESOLVED=$((UNRESOLVED+1)); continue; fi
    case "$res" in
      172.6[4-9].*|172.7[01].*|104.1[6-9].*|104.2[0-9].*|104.3[01].*|162.15[89].*|188.114.*|141.101.*|108.162.*|190.93.*|198.41.*) PROXIED=$((PROXIED+1)) ;;
    esac
  done
  # Secondary: $1 must never be a CF edge IP. tail -q so file headers don't become $1.
  CFEDGE=$(tail -q -n 300 /var/log/apache2/*-ssl-access.log 2>/dev/null | awk '$1 ~ /^[0-9]+\./ {print $1}' | \
           grep -cE '^(172\.6[4-9]\.|172\.7[01]\.|104\.1[6-9]\.|104\.2[0-9]\.|104\.3[01]\.|162\.15[89]\.|188\.114\.|141\.101\.|108\.162\.|190\.93\.|198\.41\.)')
  if [ "$PROXIED" = 0 ] && [ "$UNRESOLVED" = 0 ] && [ "$CFEDGE" = 0 ] && [ -n "$(ls /var/log/apache2/*-ssl-access.log 2>/dev/null)" ]; then
    FOURXX=1
  else
    say "SKIP 4xxscan (cf_proxied_domains=$PROXIED unresolved_domains=$UNRESOLVED cf_edge_ips_in_log=$CFEDGE ssl_logs=$(find /var/log/apache2 -maxdepth 1 -name '*-ssl-access.log' 2>/dev/null | wc -l)) — roll out mod_remoteip / fix CF first"
  fi
fi
if [ "$FOURXX" = 1 ]; then
  if [ "$DRY" = 1 ]; then echo "    [dry-run] add 4xxscan jail"; else
    printf '%s\n' '# CODETOT scanner flood jail — counts 400/403/404 (path probing).' \
      '# Benign noise ignored: missing static assets, /autodiscover/ (Outlook loop),' \
      '# /wp-json/ (Gutenberg admin polling), /.well-known/, robots/favicon/ads.' \
      '[Definition]' \
      'failregex = ^<HOST> -[^"]*"[A-Z]+ [^"]*" (?:400|403|404) \d+' \
      'ignoreregex = ^<HOST> -[^"]*"[A-Z]+ [^"]*\.(?:js|mjs|css|map|png|jpe?g|gif|svg|webp|ico|woff2?|ttf|eot|otf|mp4|webm|pdf)(?:\?[^"]*)? HTTP/[^"]*" (?:400|403|404) \d+' \
      '              ^<HOST> -[^"]*"[A-Z]+ /autodiscover/' \
      '              ^<HOST> -[^"]*"[A-Z]+ /wp-json/' \
      '              ^<HOST> -[^"]*"[A-Z]+ /\.well-known/' \
      '              ^<HOST> -[^"]*"[A-Z]+ /(?:robots\.txt|favicon\.ico|ads\.txt|sitemap[^ ]*) HTTP' \
      > "$FD/litesoup-4xxscan.conf"
    printf '%s\n' '# CODETOT scanner flood jail. Safe only where the access log holds real' \
      '# client IPs (mod_remoteip + trusted proxies; never Cloudflare edge IPs).' '[4xxscan]' \
      'enabled = true' 'port = http,https' 'filter = litesoup-4xxscan' \
      'logpath = /var/log/apache2/*-ssl-access.log' 'maxretry = 120' 'findtime = 3600' \
      'bantime = 86400' 'backend = polling' 'action = iptables-allports' \
      > "$JD/litesoup-4xxscan.local"; fi
  say "FIX added 4xxscan jail (real client IPs in log)"; CHANGED=1
fi

# ---- 6. apply
if [ "$CHANGED" = 1 ]; then
  if [ "$DRY" = 1 ]; then echo "APPLIED dry-run (no reload)"; exit 0; fi
  if fail2ban-client -t >/dev/null 2>&1; then
    systemctl reload fail2ban; sleep 3; say "APPLIED reload ok"
  else
    fail2ban-client -t 2>&1 | tail -5
    cp -a "$BK/." /etc/fail2ban/
    say "APPLIED FAILED — config test bad, restored from $BK"; exit 1
  fi
fi

# ---- 7. verify: no logpath jail may be blind
BLIND=""
for j in $(fail2ban-client status 2>/dev/null | awk -F: '/Jail list/{gsub(/[ \t]/,"",$2); print $2}' | tr ',' ' '); do
  case "$j" in sshd|*ddos|runcloud-agent) continue ;; esac
  lp=$(fail2ban-client get "$j" logpath 2>&1)
  echo "$lp" | grep -q 'No file is currently monitored' && BLIND="$BLIND $j"
done
if [ "$BLIND" != "" ]; then
  echo "RESULT=BLIND_REMAINS:$BLIND jails=[$(fail2ban-client status 2>/dev/null | awk -F: '/Jail list/{gsub(/[ \t]/,"",$2); print $2}')]"
else
  echo "RESULT=OK jails=[$(fail2ban-client status 2>/dev/null | awk -F: '/Jail list/{gsub(/[ \t]/,"",$2); print $2}')]"
fi

#!/usr/bin/env bash
# install/lib/php.sh -- PHP-FPM from packages.sury.org (single version for plan I.A;
# multi-version + per-site --php=X.Y comes in plan I.B). Provides a per-user
# pool helper so each site owner runs PHP under their own UID with open_basedir.
# Requires: install/lib/users.sh (ensure_user) sourced first.

[ -n "${LITESOUP_PHP_SH:-}" ] && return 0
LITESOUP_PHP_SH=1

PHP_VERSION_DEFAULT="8.4"

# All PHP versions this installer knows how to provision.
# Plan I.B scope; expand here when a new release lands.
SUPPORTED_PHP_VERSIONS=(8.3 8.4 8.5)

# Versions older litesoup releases installed. Never installed now, and no new
# site can use them, but sites already on them can still be managed: pool tier,
# TLS, domain, and install/migrate-php-repo.sh.
LEGACY_PHP_VERSIONS=(8.0 8.1 8.2)

# validate_php_version VERSION -- exits 0 if VERSION is in SUPPORTED_PHP_VERSIONS,
# 1 otherwise. Caller is responsible for any user-facing error message.
validate_php_version() {
  local v="${1:?validate_php_version: version required}"
  local s
  for s in "${SUPPORTED_PHP_VERSIONS[@]}"; do
    [ "${s}" = "${v}" ] && return 0
  done
  return 1
}

# validate_managed_php_version VERSION -- like validate_php_version, but also
# accepts versions that only existing sites use.
validate_managed_php_version() {
  [[ " ${LEGACY_PHP_VERSIONS[*]} " == *" $1 "* ]] || validate_php_version "$1"
}

# All FPM pool sizing tiers this installer knows about. Tier is a property of
# the per-user+version pool, not the site -- multiple sites sharing the same
# pool share the tier.
SUPPORTED_POOL_TIERS=(small medium large)

# validate_pool_tier TIER -- exits 0 if TIER is in SUPPORTED_POOL_TIERS,
# 1 otherwise. Caller is responsible for any user-facing error message.
validate_pool_tier() {
  local t="${1:?validate_pool_tier: tier required}"
  local s
  for s in "${SUPPORTED_POOL_TIERS[@]}"; do
    [ "${s}" = "${t}" ] && return 0
  done
  return 1
}

# php_pool_tier_block TIER -- echo the multi-line pm.* block for the requested
# tier, ready to substitute into the pool template's __TIER_BLOCK__ placeholder.
# All knobs are set together so a tier change re-tunes the whole pool.
php_pool_tier_block() {
  local t="${1:?tier required}"
  case "${t}" in
    small)
      # ondemand only honors max_children + max_requests + process_idle_timeout.
      # start_servers / min_spare_servers / max_spare_servers are dynamic-only;
      # including them under ondemand makes `php-fpm --test` reject the pool
      # config (caught by Plan I.C ship adversarial review).
      cat <<'EOF'
pm = ondemand
pm.max_children = 5
pm.max_requests = 500
pm.process_idle_timeout = 30s
EOF
      ;;
    medium)
      # dynamic ignores process_idle_timeout — drop it so the rendered conf
      # doesn't carry dead directives that confuse operators reading it.
      cat <<'EOF'
pm = dynamic
pm.max_children = 20
pm.start_servers = 4
pm.min_spare_servers = 2
pm.max_spare_servers = 8
pm.max_requests = 1000
EOF
      ;;
    large)
      cat <<'EOF'
pm = dynamic
pm.max_children = 50
pm.start_servers = 10
pm.min_spare_servers = 5
pm.max_spare_servers = 20
pm.max_requests = 2000
EOF
      ;;
    *)
      log_error "php: unsupported pool tier ${t} (allowed: ${SUPPORTED_POOL_TIERS[*]})"
      return 1
      ;;
  esac
}

# Extensions installed for every requested PHP version.
#
# CORE = required for the stack to function. install-stack.sh aborts if any
#        of these are missing from the configured apt sources.
# OPTIONAL = best-effort. Skipped with a log_warn when not resolvable: WP Redis
#        Object Cache then uses its bundled Predis client, and image processing
#        uses GD (already in CORE). CloudPanel builds have all three inside
#        php8.x-fpm, loaded from php.ini; there they are left alone.
PHP_EXTENSIONS_CORE=(
  fpm cli common opcache mysql mbstring xml curl gd zip intl bcmath soap
)
PHP_EXTENSIONS_OPTIONAL=(
  imagick redis memcached
)

# Resolve the litesoup repo root (works whether sourced from install-stack.sh or
# from site-create.sh). Allows test override via LITESOUP_REPO_ROOT.
_php_repo_root() {
  if [ -n "${LITESOUP_REPO_ROOT:-}" ]; then echo "${LITESOUP_REPO_ROOT}"; return; fi
  ( cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd )
}

# php_extension_dir VERSION -- where that PHP keeps its .so files; "" if absent.
php_extension_dir() {
  "/usr/bin/php${1}" -n -r 'echo PHP_EXTENSION_DIR;' 2>/dev/null || true
}

: "${PHP_ETC_DIR:=/etc/php}"

# php_ini_packaged_extensions VERSION -- names of the extensions that php.ini
# loads and that have to come from a package, one per line. A .so file that no
# package owns was built by hand: it stays where it is and is not listed.
php_ini_packaged_extensions() {
  local v="$1" dir name owner
  dir="$(php_extension_dir "${v}")"
  sed -nE 's/^[[:space:]]*(zend_)?extension[[:space:]]*=[[:space:]]*"?([^";[:space:]]+).*/\2/p' \
      "${PHP_ETC_DIR}/${v}"/{fpm,cli}/php.ini 2>/dev/null | sed 's/\.so$//' | sort -u \
    | while read -r name; do
        case "${name}" in */*) continue ;; esac
        if [ -e "${dir}/${name}.so" ]; then
          owner="$(dpkg-query -S "${dir}/${name}.so" 2>/dev/null || true)"
          [ -n "${owner}" ] || continue
        fi
        echo "${name}"
      done
}

# php_ini_disable_extension VERSION NAME -- comment out NAME in php.ini, for when
# a package loads it from conf.d. Loading it twice makes PHP warn on every start.
php_ini_disable_extension() {
  local v="$1" name="$2" f
  for f in "${PHP_ETC_DIR}/${v}"/{fpm,cli}/php.ini; do
    [ -f "${f}" ] || continue
    sed -i -E "s/^([[:space:]]*extension[[:space:]]*=[[:space:]]*\"?${name}(\.so)?\"?[[:space:]]*(;.*)?)\$/;\1/" "${f}"
  done
}

# ensure_php_fpm VERSION -- install PHP <VERSION> + extensions + FPM from
# packages.sury.org (or the CloudPanel mirror, see install/lib/apt.sh), then disable any
# vendor-shipped default pool so every site must run via a per-user pool.
# Idempotent.
ensure_php_fpm() {
  local v="${1:?ensure_php_fpm: version required}"
  validate_php_version "${v}" \
    || { log_error "php: unsupported version ${v} (allowed: ${SUPPORTED_PHP_VERSIONS[*]})"; return 1; }

  ensure_php_repo "${v}" \
    || { log_error "php: no usable repository for PHP ${v}"; return 1; }

  local core_pkgs=() opt_pkgs=() ext
  for ext in "${PHP_EXTENSIONS_CORE[@]}"; do
    # PHP 8.5 builds opcache in; there is no php8.5-opcache package.
    [ "${v}:${ext}" = "8.5:opcache" ] && continue
    core_pkgs+=("php${v}-${ext}")
  done
  ensure_pkgs "${core_pkgs[@]}"

  local ext_dir
  ext_dir="$(php_extension_dir "${v}")"
  for ext in "${PHP_EXTENSIONS_OPTIONAL[@]}"; do
    # Bundled in php-fpm (CloudPanel): the package would overwrite its file.
    if [ -e "${ext_dir}/${ext}.so" ]; then continue; fi
    opt_pkgs+=("php${v}-${ext}")
  done
  if [ "${#opt_pkgs[@]}" -gt 0 ]; then ensure_pkgs_optional "${opt_pkgs[@]}"; fi

  # Default `php` CLI -> PHP_VERSION_DEFAULT (only set when installing it). Not
  # while an older PHP is installed: wp-cron runs every site through `php`, and
  # sites still on that version would jump to the new one.
  if [ "${v}" = "${PHP_VERSION_DEFAULT}" ] && command -v update-alternatives >/dev/null 2>&1; then
    local old legacy_installed=()
    for old in "${LEGACY_PHP_VERSIONS[@]}"; do
      if is_pkg_installed "php${old}-cli"; then legacy_installed+=("${old}"); fi
    done
    if [ "${#legacy_installed[@]}" -eq 0 ]; then
      run_or_dryrun update-alternatives --set php "/usr/bin/php${v}"
    else
      log_warn "php: PHP ${legacy_installed[*]} is no longer supported; the php command is left unchanged"
      log_warn "php: move sites with site/site-set-php.sh, then: update-alternatives --set php /usr/bin/php${v}"
    fi
  fi

  # Start FPM with its default pool first, then disable any vendor-shipped
  # pool that isn't ours so every site runs via a per-user pool.
  run_or_dryrun systemctl enable --now "php${v}-fpm"

  disable_vendor_php_pools "${v}"
}

# disable_vendor_php_pools VERSION -- rename every pool config that is not ours,
# then reload FPM (or stop it when no pool is left).
disable_vendor_php_pools() {
  local v="${1:?disable_vendor_php_pools: version required}"

  # Different upstreams ship different default pool filenames:
  #   - Ubuntu and sury.org php-fpm packages: /etc/php/X.Y/fpm/pool.d/www.conf
  #     ([www] pool, runs as www-data on a unix socket)
  #   - CloudPanel mirror (repackaged Sury): default.conf
  #     ([default] pool, runs as www-data on TCP 127.0.0.1:17000 with
  #     pm.max_children=250 -- same security/resource hole, just renamed)
  # Disable any *.conf in pool.d/ that doesn't belong to litesoup, regardless
  # of vendor naming. Files we manage are <user>-php<version>.conf.
  local pool_dir="${PHP_ETC_DIR}/${v}/fpm/pool.d"
  local disabled_any=0
  if [ "${DRY_RUN}" = "1" ]; then
    log_info "[DRYRUN] would disable vendor pools (not <user>-php${v}.conf) in ${pool_dir}"
  elif [ -d "${pool_dir}" ]; then
    local pool_file
    while IFS= read -r -d '' pool_file; do
      local base="${pool_file##*/}"
      case "${base}" in
        *"-php${v}.conf") continue ;;    # ours: one pool per site user
        global.conf)                     # CloudPanel ships this -- it's the
          # [global] section, not a pool. Leave alone (master fpm needs it).
          continue ;;
      esac
      log_info "php: disabling vendor-shipped pool ${pool_file}"
      mv "${pool_file}" "${pool_file}.disabled"
      disabled_any=1
    done < <(find "${pool_dir}" -maxdepth 1 -type f -name '*.conf' -print0 2>/dev/null)
    # `[ x = y ] && cmd` as the function's LAST statement is a set -e
    # footgun: when the test is false (nothing needed disabling on a
    # re-run), the && short-circuits and the function returns 1, which
    # trips set -e in the caller. Use explicit if/fi instead.
    if [ "${disabled_any}" = "1" ]; then
      # Reload fails with exit 78 (CONFIG) when no pools remain. Stop+disable
      # instead; ensure_php_pool_for_user will re-enable when the first pool
      # is written.
      local remaining_pools
      remaining_pools=$(find "${pool_dir}" -maxdepth 1 -type f -name '*.conf' 2>/dev/null | wc -l)
      if [ "${remaining_pools}" -gt 0 ]; then
        run_or_dryrun systemctl reload "php${v}-fpm"
      else
        run_or_dryrun systemctl stop "php${v}-fpm"
        run_or_dryrun systemctl disable "php${v}-fpm"
        log_info "php: php${v}-fpm stopped (no pools yet; will start when first pool is created)"
      fi
    fi
  fi
}

# Per-user FPM socket path. Pool key = <user>-php<version>.
php_fpm_socket_for_user() {
  local user="${1:?user required}" v="${2:-${PHP_VERSION_DEFAULT}}"
  echo "/run/php/${user}-php${v}-fpm.sock"
}

# ensure_php_pool_for_user USER VERSION -- create a per-user FPM pool for
# PHP <VERSION>, owned by USER, listening on /run/php/<USER>-php<VERSION>-fpm.sock.
# Idempotent. Validates that PHP <VERSION> is installed before writing the pool.
ensure_php_pool_for_user() {
  local user="${1:?user required}"
  local v="${2:?version required}"
  local tier="${3:-small}"
  validate_managed_php_version "${v}" \
    || { log_error "php: unsupported version ${v}"; return 1; }
  validate_pool_tier "${tier}" \
    || { log_error "php: unsupported tier ${tier}"; return 1; }

  if [ "${DRY_RUN}" != "1" ] && [ ! -d "/etc/php/${v}/fpm/pool.d" ]; then
    log_error "php: php${v}-fpm is not installed (run install-stack with --php-versions including ${v})"
    return 1
  fi

  local pool="${user}-php${v}"
  local conf="/etc/php/${v}/fpm/pool.d/${pool}.conf"
  local socket
  socket="$(php_fpm_socket_for_user "${user}" "${v}")"
  local repo_root
  repo_root="$(_php_repo_root)"

  ensure_user "${user}"

  # Pre-create per-user PHP runtime dirs
  if [ "${DRY_RUN}" = "1" ]; then
    log_info "[DRYRUN] would ensure /home/${user}/{.php_tmp,.php_sessions,.logs}"
  else
    local d
    for d in ".php_tmp" ".php_sessions" ".logs"; do
      if [ ! -d "/home/${user}/${d}" ]; then
        install -d -o "${user}" -g "${user}" -m 0700 "/home/${user}/${d}"
      fi
    done
  fi

  # Detect same-tier re-run as no-op; otherwise re-render.
  if [ -f "${conf}" ]; then
    local current_tier
    current_tier="$(_php_pool_current_tier "${conf}")"
    if [ "${current_tier}" = "${tier}" ]; then
      log_info "php: pool ${pool} already configured (tier=${tier})"
      return 0
    fi
    log_info "php: pool ${pool} retuning tier ${current_tier} -> ${tier}"
  else
    log_info "php: creating pool ${pool} (socket ${socket}, tier=${tier})"
  fi

  if [ "${DRY_RUN}" = "1" ]; then
    log_info "[DRYRUN] would render ${conf} from templates/php/pool.conf.tmpl (tier=${tier})"
    return 0
  fi

  local tier_block
  tier_block="$(php_pool_tier_block "${tier}")"

  # python3 for the multi-line __TIER_BLOCK__ substitution (sed with newlines
  # in the replacement is portability-fragile; python3 is in the baseline via
  # python3-certbot-apache from Plan I.D's install-stack stage 6).
  python3 -c "
tmpl = open('${repo_root}/templates/php/pool.conf.tmpl').read()
out = (tmpl
  .replace('__POOL_NAME__',   '''${pool}''')
  .replace('__USER__',        '''${user}''')
  .replace('__SOCKET__',      '''${socket}''')
  .replace('__PHP_VERSION__', '''${v}''')
  .replace('__TIER_BLOCK__',  '''${tier_block}''')
)
open('${conf}', 'w').write(out)
"

  # Capture --test stderr so the operator sees actual syntax errors instead
  # of a generic failure (same defense as I.D's adversarial-fix on certbot).
  local fpm_test_err
  fpm_test_err="$(mktemp)"
  if ! "/usr/sbin/php-fpm${v}" --test 2>"${fpm_test_err}"; then
    log_error "php: pool config test failed for php${v}-fpm"
    cat "${fpm_test_err}" >&2
    rm -f "${fpm_test_err}"
    return 1
  fi
  rm -f "${fpm_test_err}"

  # Re-enable + start if the service was stopped (no pools before this one).
  if ! systemctl is-enabled --quiet "php${v}-fpm" 2>/dev/null; then
    run_or_dryrun systemctl enable --now "php${v}-fpm"
  else
    run_or_dryrun systemctl reload "php${v}-fpm" \
      || run_or_dryrun systemctl restart "php${v}-fpm"
  fi
}

# _php_pool_current_tier CONF_PATH -- inspect a rendered pool conf and echo
# the tier name (small|medium|large) based on its pm.max_children value.
# Returns "unknown" for hand-edited or pre-tier pools.
_php_pool_current_tier() {
  local conf="${1:?conf path required}"
  local mc
  mc="$(grep -E '^pm\.max_children\s*=' "${conf}" 2>/dev/null | head -1 | awk -F'=' '{gsub(/ /,"",$2); print $2}')"
  case "${mc}" in
    5)  echo "small" ;;
    20) echo "medium" ;;
    50) echo "large" ;;
    *)  echo "unknown" ;;
  esac
}

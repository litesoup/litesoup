#!/usr/bin/env bash
# install/migrate-php-repo.sh — move an existing box from ppa:ondrej/php or the
# CloudPanel mirror to packages.sury.org. Same PHP versions, same config files.
# Safe to re-run; a run that was interrupted continues where it stopped.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/apt.sh
source "${SCRIPT_DIR}/lib/apt.sh"
# shellcheck source=lib/php.sh
source "${SCRIPT_DIR}/lib/php.sh"

usage() {
  cat <<'EOF'
litesoup migrate-php-repo — get PHP from packages.sury.org on an existing box

Usage: sudo bash install/migrate-php-repo.sh [options]

Options:
  --dry-run   Show what would change, without changing anything
  --help      Show this help

Replaces ppa:ondrej/php (no updates since 2026-11-20) or the CloudPanel mirror,
then installs the packages.sury.org build of every PHP package that came from
there. PHP-FPM restarts while its packages are replaced, so sites can fail for a
few seconds: run it at a quiet hour.

CloudPanel builds load redis, imagick and memcached from php.ini. The script
installs those as packages and comments out the php.ini lines.

The old source file is kept as <file>.disabled. If packages.sury.org cannot
replace every PHP package, the old source is put back and nothing is installed.
EOF
}

# Source files moved aside by this run, for restore_sources.
DISABLED=()

restore_sources() {
  local f
  log_warn "migrate: putting the old PHP repository back"
  rm -f "${PHP_REPO_FILE}"
  for f in "${DISABLED[@]}"; do mv "${f}.disabled" "${f}"; done
  apt_update_fresh
}

# installed_fpm_versions -- X.Y of every installed phpX.Y-fpm, one per line.
installed_fpm_versions() {
  local v
  for v in "${LEGACY_PHP_VERSIONS[@]}" "${SUPPORTED_PHP_VERSIONS[@]}"; do
    if is_pkg_installed "php${v}-fpm"; then echo "${v}"; fi
  done
}

# extension_targets VERSION... -- PKG=VERSION for the extensions that php.ini
# loads today but that vanish with the old php-fpm package. Fails if
# packages.sury.org lacks one: the site may depend on it.
extension_targets() {
  local v name new rc=0
  for v in "$@"; do
    while read -r name; do
      [ -n "${name}" ] || continue
      if is_pkg_installed "php${v}-${name}"; then continue; fi
      new="$(_pkg_version_from "php${v}-${name}" "${SURY_HOST}")"
      if [ -n "${new}" ]; then
        echo "php${v}-${name}=${new}"
      else
        log_error "migrate: PHP ${v} loads ${name}, which ${SURY_HOST} does not have"
        rc=1
      fi
    done < <(php_ini_packaged_extensions "${v}")
  done
  return "${rc}"
}

# use_packaged_extensions VERSION -- stop php.ini from loading extensions that
# now come from a package.
use_packaged_extensions() {
  local v="$1" name
  while read -r name; do
    [ -n "${name}" ] || continue
    if is_pkg_installed "php${v}-${name}"; then
      php_ini_disable_extension "${v}" "${name}"
      log_info "migrate: ${name} now comes from php${v}-${name}, not php.ini"
    fi
  done < <(php_ini_packaged_extensions "${v}")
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

  local legacy=() versions=() f v
  mapfile -t legacy < <(legacy_php_repos)
  mapfile -t versions < <(installed_fpm_versions)

  if [ "${#versions[@]}" -eq 0 ]; then
    log_info "migrate: no PHP-FPM installed — nothing to do"
    exit 0
  fi
  if [ "${#legacy[@]}" -eq 0 ] && [ ! -e "${PHP_REPO_FILE}" ]; then
    log_info "migrate: no ppa:ondrej/php or CloudPanel repository found — nothing to do"
    exit 0
  fi

  if [ "${DRY_RUN}" = "1" ]; then
    for f in "${legacy[@]}"; do log_info "[DRYRUN] would disable ${f}"; done
    log_info "[DRYRUN] would add ${SURY_HOST} and reinstall PHP ${versions[*]} from it"
    exit 0
  fi

  # 1. Swap the repository. The old one has to go first: both would offer the
  #    same packages, and apt ranks CloudPanel's version strings higher.
  if [ "${#legacy[@]}" -gt 0 ]; then
    ensure_pkgs ca-certificates curl gnupg
    for f in "${legacy[@]}"; do
      log_info "migrate: disabling ${f}"
      mv "${f}" "${f}.disabled"
      DISABLED+=("${f}")
    done
    if ! _ensure_repo_sury_php "${versions[0]}"; then
      restore_sources
      log_error "migrate: ${SURY_HOST} is not usable from here; nothing was changed"
      exit 1
    fi
  fi

  # 2. Work out the exact versions and let apt simulate the change.
  local targets_out targets=()
  local apt_args=(
    -y --allow-downgrades --no-remove --no-install-recommends
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
  )
  local ext_out
  if ! targets_out="$(php_migration_targets)" || ! ext_out="$(extension_targets "${versions[@]}")"; then
    [ "${#DISABLED[@]}" -eq 0 ] || restore_sources
    log_error "migrate: not every PHP package can be replaced; nothing was installed"
    exit 1
  fi
  if [ -z "${targets_out}${ext_out}" ]; then
    for v in "${versions[@]}"; do use_packaged_extensions "${v}"; done
    log_info "migrate: all PHP packages already come from ${SURY_HOST}"
    exit 0
  fi
  mapfile -t targets < <(printf '%s\n' "${targets_out}" "${ext_out}" | sed '/^$/d')
  if ! apt-get install -s "${apt_args[@]}" "${targets[@]}" >/dev/null; then
    [ "${#DISABLED[@]}" -eq 0 ] || restore_sources
    log_error "migrate: apt cannot make this change (see above); nothing was installed"
    exit 1
  fi

  # 3. Install. Naming a package marks it as manually installed, so remember
  #    which ones were automatic.
  local auto=()
  mapfile -t auto < <(apt-mark showauto "${targets[@]%%=*}")
  log_info "migrate: installing ${#targets[@]} packages from ${SURY_HOST}"
  if ! env DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFOLD=1 NEEDRESTART_MODE=a \
      apt-get install "${apt_args[@]}" "${targets[@]}"; then
    log_error "migrate: apt failed part-way. Fix the error above, then run this script again."
    exit 1
  fi
  if [ "${#auto[@]}" -gt 0 ]; then apt-mark auto "${auto[@]}" >/dev/null; fi

  # 4. Extensions move from php.ini to packages. And sury.org ships www.conf, which CloudPanel boxes never had: a pool running
  #    as www-data, outside the per-user isolation.
  local failed=0
  for v in "${versions[@]}"; do
    use_packaged_extensions "${v}"
    disable_vendor_php_pools "${v}"
    if ! systemctl is-enabled --quiet "php${v}-fpm"; then continue; fi
    if "/usr/sbin/php-fpm${v}" --test && systemctl restart "php${v}-fpm"; then
      log_info "migrate: php${v}-fpm restarted ($("/usr/bin/php${v}" -r 'echo PHP_VERSION;'))"
    else
      log_error "migrate: php${v}-fpm does not start — see: journalctl -u php${v}-fpm"
      failed=1
    fi
  done
  [ "${failed}" = "0" ] || exit 1

  log_info "migrate: done"
}

main "$@"

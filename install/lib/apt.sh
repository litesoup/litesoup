#!/usr/bin/env bash
# install/lib/apt.sh — idempotent apt and PHP repository helpers.

[ -n "${LITESOUP_APT_SH:-}" ] && return 0
LITESOUP_APT_SH=1

_APT_UPDATED=0

apt_update_once() {
  if [ "${_APT_UPDATED}" = "1" ]; then return 0; fi
  run_or_dryrun env DEBIAN_FRONTEND=noninteractive apt-get update -qq
  _APT_UPDATED=1
}

# apt_update_fresh -- refresh the lists now, e.g. after changing a source. A
# source that fails to fetch is not an error here: callers check what they need.
apt_update_fresh() {
  env DEBIAN_FRONTEND=noninteractive apt-get update -qq || log_warn "apt: apt-get update reported errors"
  _APT_UPDATED=1
}

apt_install() {
  apt_update_once
  run_or_dryrun env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@"
}

is_pkg_installed() {
  local pkg="$1"
  dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null | grep -q "install ok installed"
}

ensure_pkgs() {
  local missing=()
  local pkg
  for pkg in "$@"; do
    if ! is_pkg_installed "${pkg}"; then
      missing+=("${pkg}")
    fi
  done
  if [ "${#missing[@]}" -eq 0 ]; then
    log_info "apt: all packages already installed (${*})"
    return 0
  fi
  log_info "apt: installing missing packages: ${missing[*]}"
  apt_install "${missing[@]}"
}

# ensure_pkgs_optional PKG [PKG …] -- best-effort install. Packages not
# resolvable in any configured repo are logged as warnings and skipped
# (instead of failing the whole apt-get install). Use for extensions that
# are nice-to-have but not required for the stack to function -- e.g.
# php8.X-imagick / php8.X-redis when we're running off the CloudPanel
# mirror, which doesn't carry PECL extensions. apt_update_once is invoked
# so the apt-cache lookup sees fresh metadata.
ensure_pkgs_optional() {
  apt_update_once
  local -a available=() missing=()
  local pkg policy
  for pkg in "$@"; do
    if is_pkg_installed "${pkg}"; then continue; fi
    # `apt-cache show` returns 0 even for packages that are only referenced
    # as a dep name in another package's metadata (no actual installable
    # version). `apt-cache policy` returns "Candidate: (none)" in that case
    # AND for genuinely-missing packages -- so absence of "Candidate: (none)"
    # is the reliable installable check.
    #
    # Capture first, match second: with `apt-cache | grep -q`, grep closes the
    # pipe on its first match, apt-cache dies of SIGPIPE, and pipefail reports
    # an available package as missing.
    policy="$(apt-cache policy "${pkg}" 2>/dev/null || true)"
    if [[ "${policy}" == *"Candidate:"* && "${policy}" != *"Candidate: (none)"* ]]; then
      available+=("${pkg}")
    else
      missing+=("${pkg}")
    fi
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    log_warn "apt: optional packages not available in configured repos, skipping: ${missing[*]}"
  fi
  if [ "${#available[@]}" -gt 0 ]; then
    log_info "apt: installing optional packages: ${available[*]}"
    apt_install "${available[@]}"
  fi
}

# --- PHP repository ---------------------------------------------------------
#
# Primary: packages.sury.org, Ondrej Sury's own repository. Launchpad's
# ppa:ondrej/php is labelled deprecated and has had no builds since 2026-11-20.
# Fallback: the CloudPanel mirror, for networks that cannot reach sury.org.

: "${APT_SOURCES_DIR:=/etc/apt/sources.list.d}"
: "${APT_KEYRING_DIR:=/usr/share/keyrings}"
: "${PHP_REPO_FILE:=${APT_SOURCES_DIR}/litesoup-php.sources}"

SURY_HOST="packages.sury.org"
SURY_KEY_FPR="15058500A0235D97F5D10063B188E2B695BD4743"   # expires 2028-02
CLOUDPANEL_KEY_FPR="4FFD41A7CB8F2CEA5F75E6CC1FD0B9CFEFC59AC9"

# ensure_php_repo VERSION -- make php<VERSION> packages installable. Idempotent.
# Set LITESOUP_PPA_FORCE_MIRROR=cloudpanel to go straight to the mirror.
ensure_php_repo() {
  local v="${1:?ensure_php_repo: version required}" legacy

  if [ -e "${PHP_REPO_FILE}" ]; then
    log_info "apt: PHP repository already added (${PHP_REPO_FILE} exists)"
    return 0
  fi

  # Boxes installed before this file existed. Switching their PHP builds is the
  # operator's call, not a side effect of re-running the installer.
  legacy="$(legacy_php_repos)"
  if [ -n "${legacy}" ]; then
    log_warn "apt: keeping the existing PHP repository (${legacy//$'\n'/ })"
    log_warn "apt: to move it to ${SURY_HOST} (ppa:ondrej/php gets no more updates): sudo bash install/migrate-php-repo.sh"
    return 0
  fi

  if [ "${DRY_RUN}" = "1" ]; then
    log_info "[DRYRUN] would add ${SURY_HOST} as ${PHP_REPO_FILE}"
    return 0
  fi

  ensure_pkgs ca-certificates curl gnupg

  case "${LITESOUP_PPA_FORCE_MIRROR:-}" in
    "") ;;
    cloudpanel)
      log_info "apt: LITESOUP_PPA_FORCE_MIRROR=cloudpanel -- skipping ${SURY_HOST}"
      _ensure_repo_cloudpanel_php "${v}"
      return $?
      ;;
    *) log_warn "apt: ignoring unknown LITESOUP_PPA_FORCE_MIRROR=${LITESOUP_PPA_FORCE_MIRROR}" ;;
  esac

  if _ensure_repo_sury_php "${v}"; then return 0; fi
  log_warn "apt: ${SURY_HOST} unusable, falling back to the CloudPanel mirror"
  _ensure_repo_cloudpanel_php "${v}"
}

# legacy_php_repos -- list active source files that serve PHP from the Ondrej
# PPA or the CloudPanel mirror, one per line.
legacy_php_repos() {
  local f
  for f in "${APT_SOURCES_DIR}"/*.list "${APT_SOURCES_DIR}"/*.sources; do
    [ -f "${f}" ] || continue
    if grep -qE '^[^#]*(ondrej/php|d17k9fuiwb52nc|d2xpdm4jldf31f)' "${f}"; then
      echo "${f}"
    fi
  done
}

_ensure_repo_sury_php() {
  local v="$1" keyring="${APT_KEYRING_DIR}/litesoup-sury-php.gpg"
  _install_pinned_key "https://${SURY_HOST}/php/apt.gpg" "${SURY_KEY_FPR}" "${keyring}" || return 1
  _register_php_repo "${v}" "${SURY_HOST}" "https://${SURY_HOST}/php/" "main" "${keyring}"
}

# CloudPanel CE repackages Sury's PHP builds behind CloudFront: same package
# names and paths, a +clp version suffix, no PECL extensions (imagick, redis).
# It is a third party we do not control, hence the pinned key.
_ensure_repo_cloudpanel_php() {
  local v="$1" arch host keyring="${APT_KEYRING_DIR}/cloudpanel-php.gpg"
  arch="$(dpkg --print-architecture)"
  case "${arch}" in
    amd64) host="d17k9fuiwb52nc.cloudfront.net" ;;
    arm64) host="d2xpdm4jldf31f.cloudfront.net" ;;
    *)
      log_error "apt: cloudpanel mirror has no origin for arch '${arch}' (only amd64/arm64 supported)"
      return 1
      ;;
  esac
  _install_pinned_key "https://${host}/key.gpg" "${CLOUDPANEL_KEY_FPR}" "${keyring}" || return 1
  # One component per PHP version; list all of SUPPORTED_PHP_VERSIONS (php.sh)
  # so any later --php-versions= choice resolves.
  _register_php_repo "${v}" "${host}" "https://${host}/" \
    "main php-8.0 php-8.1 php-8.2 php-8.3 php-8.4 php-8.5" "${keyring}"
}

# _register_php_repo VERSION HOST URI COMPONENTS KEYRING -- write PHP_REPO_FILE
# and keep it only if HOST really offers php<VERSION>-fpm.
_register_php_repo() {
  local v="$1" host="$2" uri="$3" components="$4" keyring="$5" codename
  codename="$(_os_codename)" || return 1
  cat > "${PHP_REPO_FILE}" <<EOF
# Managed by litesoup install/lib/apt.sh.
Types: deb
URIs: ${uri}
Suites: ${codename}
Components: ${components}
Signed-By: ${keyring}
EOF
  apt_update_fresh
  # Ask for the package from HOST, not just any candidate: Ubuntu ships one PHP
  # version of its own (8.3 on 24.04), and a reachable repo can be empty.
  if [ -z "$(_pkg_version_from "php${v}-fpm" "${host}")" ]; then
    log_warn "apt: ${host} does not offer php${v}-fpm for ${codename}"
    rm -f "${PHP_REPO_FILE}"
    return 1
  fi
  log_info "apt: added ${host} (suite=${codename}) as ${PHP_REPO_FILE}"
}

_os_codename() {
  local codename
  # shellcheck disable=SC1090
  codename="$( . "${OS_RELEASE_PATH:-/etc/os-release}" && echo "${VERSION_CODENAME:-}" )"
  if [ -z "${codename}" ]; then
    log_error "apt: no VERSION_CODENAME in ${OS_RELEASE_PATH:-/etc/os-release}; cannot pick a repository suite"
    return 1
  fi
  echo "${codename}"
}

# _pkg_version_from PKG HOST -- newest version of PKG that HOST offers, or "".
_pkg_version_from() {
  local versions
  versions="$(apt-cache madison "$1" 2>/dev/null || true)"
  awk -v host="//$2" '!done && index($0, host) {print $3; done=1}' <<<"${versions}"
}

# _install_pinned_key URL FINGERPRINT KEYRING -- fetch a signing key and install
# it only if it is exactly the expected one. A second key in the file would be
# trusted too, so that is a mismatch.
_install_pinned_key() {
  local url="$1" want="$2" keyring="$3" tmp got rc=0
  tmp="$(mktemp)"
  if ! curl -fsSL --max-time 30 "${url}" -o "${tmp}"; then
    log_warn "apt: failed to fetch signing key ${url}"
    rm -f "${tmp}"
    return 1
  fi
  got="$(gpg --batch --show-keys --with-colons "${tmp}" 2>/dev/null \
          | awk -F: '/^pub:/ {pub=1} /^fpr:/ && pub {printf "%s%s", sep, $10; sep=" "; pub=0}' || true)"
  if [ "${got}" != "${want}" ]; then
    log_error "apt: signing key fingerprint mismatch for ${url} (got '${got}', want '${want}')"
    log_error "apt: this may be a key rotation -- audit before extending trust"
    rc=1
  elif grep -q 'BEGIN PGP' "${tmp}"; then
    gpg --batch --yes --dearmor -o "${keyring}" < "${tmp}" && chmod 0644 "${keyring}" || rc=1
  else
    install -m 0644 "${tmp}" "${keyring}" || rc=1
  fi
  rm -f "${tmp}"
  return "${rc}"
}

# php_migration_targets -- print PKG=VERSION for every installed package built
# by the Ondrej PPA or CloudPanel, with the version sury.org offers. Explicit
# versions, because apt ranks 8.2.37-1+clp-noble above the matching sury build.
# Fails if sury.org lacks an installed php* package.
php_migration_targets() {
  local status pkg ver new rc=0
  while read -r status pkg ver; do
    [ "${status}" = "ii" ] || continue
    case "${ver}" in *+clp-*|*deb.sury.org*) ;; *) continue ;; esac
    new="$(_pkg_version_from "${pkg}" "${SURY_HOST}")"
    if [ -n "${new}" ]; then
      echo "${pkg}=${new}"
    elif [[ "${pkg}" == php* ]]; then
      log_error "apt: ${SURY_HOST} has no ${pkg}"
      rc=1
    else
      log_warn "apt: ${SURY_HOST} has no ${pkg}; leaving ${ver}"
    fi
  done < <(dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n')
  return "${rc}"
}

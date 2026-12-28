#!/usr/bin/env bats

load test_helper

setup() {
  source "${REPO_ROOT}/install/lib/common.sh"
  source "${REPO_ROOT}/install/lib/apt.sh"
}

@test "is_pkg_installed returns 0 when dpkg-query reports installed" {
  dpkg-query() { echo "install ok installed"; return 0; }
  export -f dpkg-query
  run -0 is_pkg_installed bash
}

@test "is_pkg_installed returns 1 when dpkg-query reports not-installed" {
  dpkg-query() { return 1; }
  export -f dpkg-query
  run is_pkg_installed nonexistent-pkg
  [ "$status" -ne 0 ]
}

@test "ensure_pkgs is no-op when all packages installed" {
  is_pkg_installed() { return 0; }
  export -f is_pkg_installed
  apt_install() { echo "SHOULD NOT CALL"; return 1; }
  export -f apt_install
  run -0 ensure_pkgs foo bar
  refute_output --partial "SHOULD NOT CALL"
}

# --- ensure_pkgs_optional ---

@test "ensure_pkgs_optional installs a package whose apt-cache output is long" {
  # `apt-cache policy | grep -q` closed the pipe on the first match; apt-cache
  # then died of SIGPIPE and pipefail turned that into "not available".
  apt_update_once() { :; }
  is_pkg_installed() { return 1; }
  apt-cache() {
    printf '%s:\n  Installed: (none)\n  Candidate: 1.0\n' "$2"
    local i; for i in $(seq 1 20000); do echo "     1.0 500 http://example.test noble/main"; done
  }
  apt_install() { echo "INSTALL: $*"; }
  run -0 ensure_pkgs_optional php8.2-redis
  assert_output --partial "INSTALL: php8.2-redis"
}

@test "ensure_pkgs_optional skips packages with Candidate: (none)" {
  apt_update_once() { :; }
  is_pkg_installed() { return 1; }
  apt-cache() {
    case "$2" in
      php8.2-imagick|php8.2-redis) printf '%s:\n  Installed: (none)\n  Candidate: (none)\n  Version table:\n' "$2" ;;
      *)                            printf '%s:\n  Installed: (none)\n  Candidate: 1.0\n' "$2" ;;
    esac
  }
  apt_install() { echo "INSTALL: $*"; }
  export -f apt_update_once is_pkg_installed apt-cache apt_install
  run -0 ensure_pkgs_optional php8.2-imagick php8.2-redis php8.2-fpm
  assert_output --partial "skipping: php8.2-imagick php8.2-redis"
  assert_output --partial "INSTALL: php8.2-fpm"
  refute_output --partial "INSTALL: php8.2-imagick"
}

@test "ensure_pkgs_optional skips packages absent from apt-cache entirely" {
  apt_update_once() { :; }
  is_pkg_installed() { return 1; }
  apt-cache() { return 1; }   # nothing known
  apt_install() { echo "INSTALL: $*"; }
  export -f apt_update_once is_pkg_installed apt-cache apt_install
  run -0 ensure_pkgs_optional ghost-pkg
  assert_output --partial "skipping: ghost-pkg"
  refute_output --partial "INSTALL:"
}

@test "ensure_pkgs_optional is no-op when packages already installed" {
  apt_update_once() { :; }
  is_pkg_installed() { return 0; }
  apt-cache()   { echo "SHOULD NOT CALL"; return 1; }
  apt_install() { echo "SHOULD NOT CALL"; return 1; }
  export -f apt_update_once is_pkg_installed apt-cache apt_install
  run -0 ensure_pkgs_optional php8.2-redis
  refute_output --partial "SHOULD NOT CALL"
  refute_output --partial "skipping"
}

# --- PHP repository ---

# Points every path the repo code touches at a scratch directory.
php_repo_sandbox() {
  APT_SOURCES_DIR="${BATS_TEST_TMPDIR}/sources"
  PHP_REPO_FILE="${APT_SOURCES_DIR}/litesoup-php.sources"
  APT_KEYRING_DIR="${BATS_TEST_TMPDIR}/keys"
  OS_RELEASE_PATH="${BATS_TEST_TMPDIR}/os-release"
  mkdir -p "${APT_SOURCES_DIR}" "${APT_KEYRING_DIR}"
  printf 'ID=ubuntu\nVERSION_CODENAME=noble\n' > "${OS_RELEASE_PATH}"
  ensure_pkgs() { :; }
  apt_update_fresh() { :; }
  _install_pinned_key() { :; }
  dpkg() { echo amd64; }
}

# madison_from HOST -- apt-cache offers php8.3-fpm from Ubuntu, plus HOST if given.
madison_from() {
  MADISON_HOST="$1"
  apt-cache() {
    [ "$1" = madison ] || return 1
    [ -z "${MADISON_HOST}" ] || echo " $2 | 8.3.99-1 | https://${MADISON_HOST} noble/main amd64 Packages"
    echo " $2 | 8.3.6-0ubuntu0.24.04.5 | http://archive.ubuntu.com/ubuntu noble-updates/main amd64 Packages"
  }
}

@test "ensure_php_repo registers sury for the running codename" {
  php_repo_sandbox; madison_from packages.sury.org/php
  printf 'ID=ubuntu\nVERSION_CODENAME=resolute\n' > "${OS_RELEASE_PATH}"
  run -0 ensure_php_repo 8.3
  run -0 cat "${PHP_REPO_FILE}"
  assert_output --partial "URIs: https://packages.sury.org/php/"
  assert_output --partial "Suites: resolute"
  assert_output --partial "Signed-By: ${APT_KEYRING_DIR}/litesoup-sury-php.gpg"
}

@test "ensure_php_repo falls back to CloudPanel when only Ubuntu offers the package" {
  # noble ships its own php8.3-fpm, so "a candidate exists" proves nothing.
  php_repo_sandbox; madison_from ""
  _ensure_repo_cloudpanel_php() { echo "CLOUDPANEL: $1"; }
  run -0 ensure_php_repo 8.3
  assert_output --partial "CLOUDPANEL: 8.3"
}

@test "ensure_php_repo leaves no repo file behind when every source fails" {
  php_repo_sandbox; madison_from ""
  run ensure_php_repo 8.3
  [ "$status" -ne 0 ]
  [ ! -e "${PHP_REPO_FILE}" ]
}

@test "ensure_php_repo refuses to guess a missing codename" {
  php_repo_sandbox; madison_from packages.sury.org/php
  echo 'ID=ubuntu' > "${OS_RELEASE_PATH}"
  run ensure_php_repo 8.3
  [ "$status" -ne 0 ]
  assert_output --partial "VERSION_CODENAME"
  [ ! -e "${PHP_REPO_FILE}" ]
}

@test "ensure_php_repo honours LITESOUP_PPA_FORCE_MIRROR=cloudpanel" {
  php_repo_sandbox; madison_from d17k9fuiwb52nc.cloudfront.net
  LITESOUP_PPA_FORCE_MIRROR=cloudpanel run -0 ensure_php_repo 8.3
  run -0 cat "${PHP_REPO_FILE}"
  assert_output --partial "cloudfront.net"
  refute_output --partial "sury.org"
}

@test "ensure_php_repo keeps an existing PPA and names the migration script" {
  php_repo_sandbox
  printf 'URIs: https://ppa.launchpadcontent.net/ondrej/php/ubuntu/\n' \
    > "${APT_SOURCES_DIR}/ondrej-ubuntu-php-noble.sources"
  run -0 ensure_php_repo 8.3
  assert_output --partial "migrate-php-repo.sh"
  [ ! -e "${PHP_REPO_FILE}" ]
}

@test "ensure_php_repo dry-run writes nothing" {
  php_repo_sandbox
  DRY_RUN=1 run -0 ensure_php_repo 8.3
  [ ! -e "${PHP_REPO_FILE}" ]
}

@test "legacy_php_repos ignores disabled files and the sury repo" {
  php_repo_sandbox
  echo 'URIs: https://packages.sury.org/php/' > "${PHP_REPO_FILE}"
  echo 'URIs: https://d17k9fuiwb52nc.cloudfront.net/' > "${APT_SOURCES_DIR}/ondrej-ubuntu-php-noble.sources"
  echo 'URIs: https://ppa.launchpadcontent.net/ondrej/php/ubuntu' > "${APT_SOURCES_DIR}/old.sources.disabled"
  run -0 legacy_php_repos
  assert_output "${APT_SOURCES_DIR}/ondrej-ubuntu-php-noble.sources"
}

# make_key NAME -- creates a throwaway key; exported binary at NAME.gpg.
make_key() {
  export GNUPGHOME="${BATS_TEST_TMPDIR}/gnupg"
  mkdir -p -m 700 "${GNUPGHOME}"
  gpg --batch --quiet --passphrase '' --quick-gen-key "$1" ed25519 sign never 2>/dev/null
  gpg --export "$1" > "${BATS_TEST_TMPDIR}/$1.gpg"
  FPR="$(gpg --with-colons --list-keys "$1" | awk -F: '/^fpr:/{print $10; exit}')"
}

@test "_install_pinned_key installs the key with the pinned fingerprint" {
  make_key good
  run -0 _install_pinned_key "file://${BATS_TEST_TMPDIR}/good.gpg" "${FPR}" "${BATS_TEST_TMPDIR}/out.gpg"
  cmp "${BATS_TEST_TMPDIR}/good.gpg" "${BATS_TEST_TMPDIR}/out.gpg"
}

@test "_install_pinned_key converts an armored key to binary" {
  make_key good
  gpg --export --armor good > "${BATS_TEST_TMPDIR}/good.asc"
  run -0 _install_pinned_key "file://${BATS_TEST_TMPDIR}/good.asc" "${FPR}" "${BATS_TEST_TMPDIR}/out.gpg"
  cmp "${BATS_TEST_TMPDIR}/good.gpg" "${BATS_TEST_TMPDIR}/out.gpg"
}

@test "_install_pinned_key rejects a file that carries a second key" {
  make_key evil; make_key good
  cat "${BATS_TEST_TMPDIR}/good.gpg" "${BATS_TEST_TMPDIR}/evil.gpg" > "${BATS_TEST_TMPDIR}/both.gpg"
  run _install_pinned_key "file://${BATS_TEST_TMPDIR}/both.gpg" "${FPR}" "${BATS_TEST_TMPDIR}/out.gpg"
  [ "$status" -ne 0 ]
  assert_output --partial "fingerprint"
  [ ! -e "${BATS_TEST_TMPDIR}/out.gpg" ]
}

@test "php_migration_targets pins vendor builds to the sury version" {
  dpkg-query() {
    printf 'ii  php8.2-fpm 8.2.37-1+clp-noble\n'
    printf 'ii  php8.2-redis 6.1.0-1+ubuntu24.04.1+deb.sury.org+1\n'
    printf 'ii  php8.3-cli 8.3.40-1+debsuryorg24.04.1+1\n'
    printf 'ii  bash 5.2.21-2ubuntu4\n'
    printf 'rc  php8.1-fpm 8.1.30-1+clp-noble\n'
  }
  apt-cache() {
    echo " $2 | 9.9-1+clp-noble | https://d17k9fuiwb52nc.cloudfront.net noble/main amd64 Packages"
    echo " $2 | 8.8-1+debsuryorg24.04.1+1 | https://packages.sury.org/php noble/main amd64 Packages"
    echo " $2 | 8.7-1+debsuryorg24.04.1+1 | https://packages.sury.org/php noble/main amd64 Packages"
  }
  run -0 php_migration_targets
  assert_output "php8.2-fpm=8.8-1+debsuryorg24.04.1+1
php8.2-redis=8.8-1+debsuryorg24.04.1+1"
}

@test "php_migration_targets fails when sury lacks an installed PHP package" {
  dpkg-query() { printf 'ii  php8.2-fpm 8.2.37-1+clp-noble\n'; }
  apt-cache() { :; }
  run php_migration_targets
  [ "$status" -ne 0 ]
  assert_output --partial "php8.2-fpm"
}

# --- install/migrate-php-repo.sh ---

@test "migrate-php-repo.sh --help exits 0" {
  run -0 bash "${REPO_ROOT}/install/migrate-php-repo.sh" --help
  assert_output --partial "--dry-run"
}

@test "migrate-php-repo.sh rejects unknown arguments" {
  run -64 bash "${REPO_ROOT}/install/migrate-php-repo.sh" --nope
}

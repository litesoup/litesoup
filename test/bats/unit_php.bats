#!/usr/bin/env bats

load test_helper

setup() {
  source "${REPO_ROOT}/install/lib/common.sh"
  source "${REPO_ROOT}/install/lib/apt.sh"
  source "${REPO_ROOT}/install/lib/users.sh"
  source "${REPO_ROOT}/install/lib/php.sh"
}

@test "only PHP 8.3 to 8.5 can be installed" {
  [ "${SUPPORTED_PHP_VERSIONS[*]}" = "8.3 8.4 8.5" ]
}

@test "PHP_VERSION_DEFAULT is 8.4" {
  [ "${PHP_VERSION_DEFAULT}" = "8.4" ]
}

@test "ensure_php_fpm refuses to install PHP 8.2" {
  run -1 ensure_php_fpm "8.2"
  assert_output --partial "8.3 8.4 8.5"
}

# cli_default_case INSTALLED_PKG -- run ensure_php_fpm 8.4 on a box that has it.
cli_default_case() {
  HAVE="$1"
  ensure_php_repo() { :; }
  ensure_pkgs() { :; }
  ensure_pkgs_optional() { :; }
  is_pkg_installed() { [ "$1" = "${HAVE}" ]; }
  update-alternatives() { :; }
  DRY_RUN=1 run -0 ensure_php_fpm "8.4"
}

@test "the php command becomes 8.4 on a new box" {
  cli_default_case none
  assert_output --partial "update-alternatives --set php /usr/bin/php8.4"
}

@test "the php command stays as it is while PHP 8.2 is installed" {
  # wp-cron runs every site through the default php command.
  cli_default_case php8.2-cli
  refute_output --partial "[DRYRUN] update-alternatives"
  assert_output --partial "site-set-php"
}

@test "existing PHP 8.2 pools can still be managed" {
  ensure_user() { :; }; export -f ensure_user
  DRY_RUN=1 run -0 ensure_php_pool_for_user alice "8.2" medium
  assert_output --partial "alice-php8.2"
}

@test "validate_php_version accepts supported versions" {
  run -0 validate_php_version "8.3"
}

@test "validate_php_version rejects unsupported versions" {
  run -1 validate_php_version "7.4"
  run -1 validate_php_version "8.2"
  run -1 validate_php_version "9.0"
  run -1 validate_php_version "garbage"
}

@test "php_fpm_socket_for_user encodes version" {
  [ "$(php_fpm_socket_for_user alice 8.3)" = "/run/php/alice-php8.3-fpm.sock" ]
  [ "$(php_fpm_socket_for_user bob 8.0)"   = "/run/php/bob-php8.0-fpm.sock" ]
}

@test "ensure_php_fpm rejects unsupported version" {
  run -1 ensure_php_fpm "7.4"
}

@test "ensure_php_fpm dry-run installs version-specific packages" {
  ensure_php_repo() { :; }
  ensure_pkgs() { local p; for p in "$@"; do echo "PKGS: $p"; done; }
  run_or_dryrun() { echo "RUN: $*"; }
  export -f ensure_php_repo ensure_pkgs run_or_dryrun
  DRY_RUN=1 run -0 ensure_php_fpm "8.3"
  assert_output --partial "PKGS: php8.3-fpm"
  assert_output --partial "PKGS: php8.3-cli"
  assert_output --partial "RUN: systemctl enable --now php8.3-fpm"
  refute_output --partial "php8.4-fpm"
}

@test "ensure_php_fpm skips the opcache package for 8.5, which builds it in" {
  ensure_php_repo() { :; }
  ensure_pkgs() { local p; for p in "$@"; do echo "PKGS: $p"; done; }
  ensure_pkgs_optional() { :; }
  DRY_RUN=1 run -0 ensure_php_fpm "8.5"
  assert_output --partial "PKGS: php8.5-fpm"
  refute_output --partial "opcache"
  DRY_RUN=1 run -0 ensure_php_fpm "8.4"
  assert_output --partial "PKGS: php8.4-opcache"
}

@test "ensure_php_fpm leaves extensions bundled in php-fpm alone" {
  # CloudPanel ships redis.so and imagick.so inside php8.x-fpm. Installing
  # Ubuntu's php8.3-redis on top of that is a dpkg file conflict.
  ensure_php_repo() { :; }
  ensure_pkgs() { :; }
  is_pkg_installed() { return 1; }
  ensure_pkgs_optional() { echo "OPTIONAL: $*"; }
  php_extension_dir() { echo "${BATS_TEST_TMPDIR}"; }
  touch "${BATS_TEST_TMPDIR}/redis.so"
  DRY_RUN=1 run -0 ensure_php_fpm "8.3"
  assert_output --partial "OPTIONAL: php8.3-imagick"
  refute_output --partial "OPTIONAL: php8.3-imagick php8.3-redis"
}

@test "ensure_php_fpm installs the memcached extension" {
  ensure_php_repo() { :; }
  ensure_pkgs() { :; }
  is_pkg_installed() { return 1; }
  ensure_pkgs_optional() { echo "OPTIONAL: $*"; }
  php_extension_dir() { echo "${BATS_TEST_TMPDIR}"; }
  DRY_RUN=1 run -0 ensure_php_fpm "8.4"
  assert_output --partial "php8.4-memcached"
}

@test "disable_vendor_php_pools keeps the pools of site users" {
  # Running the installer again used to take down every site with its own user.
  PHP_ETC_DIR="${BATS_TEST_TMPDIR}/etc"
  local d="${PHP_ETC_DIR}/8.3/fpm/pool.d"
  mkdir -p "${d}"
  touch "${d}"/{www,default,global,litesoup-php8.3,client-php8.3,my-client-php8.3}.conf
  systemctl() { echo "systemctl $*"; }
  DRY_RUN=0 run -0 disable_vendor_php_pools 8.3
  [ -f "${d}/client-php8.3.conf" ]
  [ -f "${d}/my-client-php8.3.conf" ]
  [ -f "${d}/litesoup-php8.3.conf" ]
  [ -f "${d}/global.conf" ]
  [ -f "${d}/www.conf.disabled" ]
  [ -f "${d}/default.conf.disabled" ]
  assert_output --partial "systemctl reload php8.3-fpm"
}

# ini_sandbox -- a php.ini as CloudPanel writes it, plus a self-compiled module.
ini_sandbox() {
  PHP_ETC_DIR="${BATS_TEST_TMPDIR}/etc"
  mkdir -p "${PHP_ETC_DIR}/8.2/fpm" "${PHP_ETC_DIR}/8.2/cli" "${BATS_TEST_TMPDIR}/so"
  printf '%s\n' 'memory_limit = 128M' ';extension=mysqli' ';zend_extension=ioncube_loader_lin_8.2.so' \
    'extension=memcached.so' 'extension = redis' 'extension=custom.so' > "${PHP_ETC_DIR}/8.2/fpm/php.ini"
  cp "${PHP_ETC_DIR}/8.2/fpm/php.ini" "${PHP_ETC_DIR}/8.2/cli/php.ini"
  php_extension_dir() { echo "${BATS_TEST_TMPDIR}/so"; }
  touch "${BATS_TEST_TMPDIR}/so/"{redis,custom}.so      # memcached.so: already gone
  dpkg-query() { [[ "$*" == *redis.so ]] && echo "php8.2-fpm: redis.so"; }
}

@test "php_ini_packaged_extensions lists what a package has to provide" {
  ini_sandbox
  run -0 php_ini_packaged_extensions 8.2
  assert_output "memcached
redis"
}

@test "php_ini_disable_extension comments out only that extension" {
  ini_sandbox
  run -0 php_ini_disable_extension 8.2 redis
  run -0 cat "${PHP_ETC_DIR}/8.2/fpm/php.ini"
  assert_line ";extension = redis"
  assert_line "extension=memcached.so"
  assert_line "extension=custom.so"
  run -0 grep -c '^;extension = redis' "${PHP_ETC_DIR}/8.2/cli/php.ini"
}

@test "ensure_php_pool_for_user rejects unsupported version" {
  ensure_user() { :; }; export -f ensure_user
  run -1 ensure_php_pool_for_user alice "7.4"
}

@test "ensure_php_pool_for_user dry-run renders version-specific pool" {
  ensure_user() { :; }; export -f ensure_user
  systemctl() { echo "SYSTEMCTL: $*"; }; export -f systemctl
  log_info() { echo "INFO: $*"; }; export -f log_info

  DRY_RUN=1 run -0 ensure_php_pool_for_user alice "8.3"
  assert_output --partial "INFO: php: creating pool alice-php8.3"
  assert_output --partial "/run/php/alice-php8.3-fpm.sock"
  refute_output --partial "alice-php8.4"
}

@test "SUPPORTED_POOL_TIERS contains small, medium, large" {
  for t in small medium large; do
    [[ " ${SUPPORTED_POOL_TIERS[*]} " == *" ${t} "* ]] \
      || { echo "missing ${t} in SUPPORTED_POOL_TIERS"; return 1; }
  done
}

@test "validate_pool_tier accepts supported tiers" {
  run -0 validate_pool_tier "small"
  run -0 validate_pool_tier "medium"
  run -0 validate_pool_tier "large"
}

@test "validate_pool_tier rejects unsupported tiers" {
  run -1 validate_pool_tier "huge"
  run -1 validate_pool_tier "garbage"
}

@test "php_pool_tier_block small uses ondemand-only directives" {
  run -0 php_pool_tier_block "small"
  assert_output --partial "pm = ondemand"
  assert_output --partial "pm.max_children = 5"
  assert_output --partial "pm.max_requests = 500"
  assert_output --partial "pm.process_idle_timeout = 30s"
  # ondemand rejects start/spare-server tunables -- their presence makes
  # `php-fpm --test` reject the rendered pool conf.
  refute_output --partial "pm.start_servers"
  refute_output --partial "pm.min_spare_servers"
  refute_output --partial "pm.max_spare_servers"
}

@test "php_pool_tier_block medium uses dynamic with proper sizing" {
  run -0 php_pool_tier_block "medium"
  assert_output --partial "pm = dynamic"
  assert_output --partial "pm.max_children = 20"
  assert_output --partial "pm.start_servers = 4"
  assert_output --partial "pm.min_spare_servers = 2"
  assert_output --partial "pm.max_spare_servers = 8"
  assert_output --partial "pm.max_requests = 1000"
  # process_idle_timeout is ondemand-only; not meaningful under dynamic.
  refute_output --partial "process_idle_timeout"
}

@test "php_pool_tier_block large uses dynamic with high sizing" {
  run -0 php_pool_tier_block "large"
  assert_output --partial "pm = dynamic"
  assert_output --partial "pm.max_children = 50"
  assert_output --partial "pm.start_servers = 10"
  assert_output --partial "pm.min_spare_servers = 5"
  assert_output --partial "pm.max_spare_servers = 20"
  assert_output --partial "pm.max_requests = 2000"
  refute_output --partial "process_idle_timeout"
}

@test "php_pool_tier_block rejects unsupported tier" {
  run -1 php_pool_tier_block "huge"
}

@test "ensure_php_pool_for_user accepts optional tier arg, default small" {
  ensure_user() { :; }; export -f ensure_user
  log_info() { echo "INFO: $*"; }; export -f log_info

  DRY_RUN=1 run -0 ensure_php_pool_for_user alice "8.3"
  assert_output --partial "tier=small"
}

@test "ensure_php_pool_for_user with tier=medium logs tier=medium" {
  ensure_user() { :; }; export -f ensure_user
  log_info() { echo "INFO: $*"; }; export -f log_info

  DRY_RUN=1 run -0 ensure_php_pool_for_user alice "8.3" "medium"
  assert_output --partial "tier=medium"
}

@test "ensure_php_pool_for_user rejects unsupported tier" {
  ensure_user() { :; }; export -f ensure_user
  run -1 ensure_php_pool_for_user alice "8.3" "huge"
}

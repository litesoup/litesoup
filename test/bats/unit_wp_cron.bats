#!/usr/bin/env bats
# The wp-cron runner, and the cron entries of site-create and site-delete.

load test_helper

# load_function FILE NAME -- define one function of a script without running it.
load_function() { eval "$(sed -n "/^$2() {/,/^}/p" "${REPO_ROOT}/$1")"; }

setup() {
  source "${REPO_ROOT}/install/lib/common.sh"
  ME="$(id -un)"
  export LITESOUP_HOME_ROOT="${BATS_TEST_TMPDIR}/home"
  export LITESOUP_SITES_DIR="${BATS_TEST_TMPDIR}/sites-enabled"
  export LITESOUP_WP_CRON_LOG_DIR="${BATS_TEST_TMPDIR}/log"
  export LITESOUP_WP_BIN="/fake/wp"
  export HOME="${BATS_TEST_TMPDIR}/own-home" CALLS="${BATS_TEST_TMPDIR}/calls"
  BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${LITESOUP_HOME_ROOT}" "${LITESOUP_SITES_DIR}" "${LITESOUP_WP_CRON_LOG_DIR}" "${HOME}" "${BIN}"
  stub php; stub php8.3
  # Runs the runner again as the "other" user, like sudo would.
  printf '#!/bin/bash\necho "sudo $*" >> "%s"\nexit "${SUDO_EXIT:-0}"\n' "${CALLS}" > "${BIN}/sudo"
  chmod +x "${BIN}/sudo"
  PATH="${BIN}:${PATH}"
}

# stub NAME -- a command that notes its call and prints one line.
stub() {
  printf '#!/bin/bash\necho "%s $*" >> "%s"\necho "ran events"\n' "$1" "${CALLS}" > "${BIN}/$1"
  chmod +x "${BIN}/$1"
}

make_site() {   # USER SITE
  mkdir -p "${LITESOUP_HOME_ROOT}/$1/webapps/$2"
  touch "${LITESOUP_HOME_ROOT}/$1/webapps/$2/wp-config.php"
}

make_vhost() {  # USER SITE PHP
  cat > "${LITESOUP_SITES_DIR}/$2.conf" <<VHOST
<VirtualHost *:80>
    DocumentRoot ${LITESOUP_HOME_ROOT}/$1/webapps/$2
    SetHandler "proxy:unix:/run/php/$1-php$3-fpm.sock|fcgi://localhost"
</VirtualHost>
VHOST
}

runner() { bash "${REPO_ROOT}/install/wp-cron-runner.sh" "$@"; }

# --- runner ---

@test "wp-cron runner finds a site under its own user and logs the result" {
  make_site "${ME}" shop
  run -0 runner shop
  grep -q -- "--path=${LITESOUP_HOME_ROOT}/${ME}/webapps/shop cron event run --due-now" "${CALLS}"
  grep -q "ran events" "${LITESOUP_WP_CRON_LOG_DIR}/shop.log"
}

@test "wp-cron runner uses the PHP version of the site" {
  make_site "${ME}" shop
  make_vhost "${ME}" shop 8.3
  run -0 runner shop
  grep -q "^php8.3 /fake/wp" "${CALLS}"
}

@test "wp-cron runner uses the default PHP when the site's version is missing" {
  make_site "${ME}" shop
  make_vhost "${ME}" shop 9.9
  run -0 runner shop
  grep -q "^php /fake/wp" "${CALLS}"
}

@test "wp-cron runner still runs the events when it cannot write the shared log" {
  make_site "${ME}" shop
  mkdir "${LITESOUP_WP_CRON_LOG_DIR}/shop.log"   # as unwritable as a file of root
  run -0 runner shop
  grep -q "cron event run" "${CALLS}"
  grep -q "ran events" "${HOME}/logs/wp-cron/shop.log"
}

@test "wp-cron runner still runs the events when it cannot write any log" {
  make_site "${ME}" shop
  HOME=/proc/none LITESOUP_WP_CRON_LOG_DIR=/proc/none run -0 runner shop
  grep -q "cron event run" "${CALLS}"
  assert_output --partial "ran events"
}

@test "wp-cron runner skips when the previous run is active" {
  make_site "${ME}" shop
  exec 8<"${LITESOUP_HOME_ROOT}/${ME}/webapps/shop"
  flock -n 8
  run -0 runner shop
  exec 8<&-
  [ ! -e "${CALLS}" ]
  grep -q "previous run active" "${LITESOUP_WP_CRON_LOG_DIR}/shop.log"
}

@test "wp-cron runner continues as the user of the site" {
  make_site daemon shop
  make_vhost daemon shop 8.3
  run -0 runner shop
  grep -qE "sudo -n -H -u daemon .*/wp-cron-runner.sh shop" "${CALLS}"
  ! grep -q "cron event run" "${CALLS}"
}

@test "wp-cron runner says so when it may not run as the user of the site" {
  make_site daemon shop
  make_vhost daemon shop 8.3
  SUDO_EXIT=1 run -1 runner shop
  grep -q "cannot run as daemon" "${LITESOUP_WP_CRON_LOG_DIR}/shop.log"
}

@test "wp-cron runner reports a site that does not exist" {
  run -1 runner gone
  grep -q "not a WP site: gone" "${LITESOUP_WP_CRON_LOG_DIR}/gone.log"
}

# --- site-create, site-delete ---

# crontab_stub -- crontabs are files in ${TABS}; `crontab -l` fails without one.
crontab_stub() {
  TABS="${BATS_TEST_TMPDIR}/tabs"; mkdir -p "${TABS}"
  export LITESOUP_CRONTABS_DIR="${TABS}"
  crontab() {   # -u USER -l | -u USER -
    if [ "$3" = "-l" ]; then cat "${TABS}/$2" 2>/dev/null; else cat > "${TABS}/$2"; fi
  }
  sudo() { echo "bool(true)"; }
  FRAMEWORK=wordpress DRY_RUN=0 DOCROOT=/x DEFAULT_SITE_USER=litesoup
  RUNNER=/opt/litesoup/wp-cron-runner.sh
  install() { :; }; mkdir() { :; }; chown() { :; }
  load_function site/site-create.sh enable_system_wp_cron
}

@test "site-create adds the cron entry to the crontab of the site's own user" {
  crontab_stub
  SITE_USER=client1 SITE_NAME=shop run -0 enable_system_wp_cron
  [ "$(cat "${TABS}/client1")" = "0,30 * * * * ${RUNNER} shop" ]
  [ ! -e "${TABS}/litesoup" ]
}

@test "site-create picks a minute that no user's site has" {
  crontab_stub
  echo "0,30 * * * * ${RUNNER} a" > "${TABS}/litesoup"
  echo "3,33 * * * * ${RUNNER} b" > "${TABS}/client2"
  SITE_USER=client1 SITE_NAME=shop run -0 enable_system_wp_cron
  grep -q "^6,36 .* shop$" "${TABS}/client1"
}

@test "site-create keeps the cron entry of a site whose name starts the same" {
  crontab_stub
  echo "0,30 * * * * ${RUNNER} shop-2" > "${TABS}/litesoup"
  echo "9,39 * * * * ${RUNNER} shop" >> "${TABS}/litesoup"
  SITE_USER=litesoup SITE_NAME=shop run -0 enable_system_wp_cron
  grep -q " shop-2$" "${TABS}/litesoup"
  [ "$(grep -c " shop$" "${TABS}/litesoup")" = "1" ]
}

@test "site-delete removes only the cron entry of that site" {
  crontab_stub
  load_function site/site-delete.sh remove_wp_cron
  printf '%s\n' "MAILTO=x" "0,30 * * * * ${RUNNER} shop" "3,33 * * * * ${RUNNER} shop-2" > "${TABS}/client1"
  run -0 remove_wp_cron client1 shop
  [ "$(cat "${TABS}/client1")" = "$(printf '%s\n' "MAILTO=x" "3,33 * * * * ${RUNNER} shop-2")" ]
}

@test "site-delete leaves the crontab alone in a dry run and without an entry" {
  crontab_stub
  load_function site/site-delete.sh remove_wp_cron
  echo "0,30 * * * * ${RUNNER} shop" > "${TABS}/client1"
  DRY_RUN=1 run -0 remove_wp_cron client1 shop
  grep -q " shop$" "${TABS}/client1"
  run -0 remove_wp_cron client9 shop
  [ ! -e "${TABS}/client9" ]
}

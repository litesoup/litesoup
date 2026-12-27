#!/usr/bin/env bats
# What a minimal Ubuntu server lacks, and site-import helpers. Found on a real
# 26.04 server that had neither git nor cron.

load test_helper

# load_function FILE NAME -- define one function of a script without running it.
load_function() { eval "$(sed -n "/^$2() {/,/^}/p" "${REPO_ROOT}/$1")"; }

setup() {
  source "${REPO_ROOT}/install/lib/common.sh"
}

# --- install.sh ---

@test "install.sh installs git when it is missing" {
  local bin="${BATS_TEST_TMPDIR}/bin" tool
  mkdir "${bin}"
  for tool in bash mktemp rm mkdir cat chmod; do ln -s "$(command -v "${tool}")" "${bin}/${tool}"; done
  cat > "${bin}/apt-get" <<EOF
#!/bin/bash
[[ "\$*" == *install*git* ]] || exit 0
cat > "${bin}/git" <<'GIT'
#!/bin/bash
for dir; do :; done
mkdir -p "\${dir}/install"
echo 'echo "STACK: \$*"' > "\${dir}/install/install-stack.sh"
GIT
chmod +x "${bin}/git"
EOF
  chmod +x "${bin}/apt-get"
  PATH="${bin}" run -0 bash "${REPO_ROOT}/install.sh" --dry-run
  assert_output --partial "STACK: --dry-run"
}

# --- WP-Cron ---

@test "site-create leaves WP-Cron on when there is no crontab command" {
  load_function site/site-create.sh enable_system_wp_cron
  command() { [ "$*" != "-v crontab" ] && builtin command "$@"; }
  sudo() { echo "$*" >> "${BATS_TEST_TMPDIR}/sudo.log"; }
  FRAMEWORK=wordpress DRY_RUN=0 SITE_NAME=x DOCROOT=/x
  DEFAULT_SITE_USER=litesoup SITE_USER=litesoup
  run -0 enable_system_wp_cron
  assert_output --partial "crontab not found"
  [ ! -e "${BATS_TEST_TMPDIR}/sudo.log" ]   # wp-config.php is not touched
}

@test "install-stack installs cron" {
  grep -qE 'ensure_pkgs cron\b' "${REPO_ROOT}/install/install-stack.sh"
}

# --- site-import: table prefix ---

@test "site-import finds the table prefix, whatever table comes first" {
  load_function site/site-import.sh auto_detect_table_prefix
  local dump="${BATS_TEST_TMPDIR}/a.sql"
  printf 'CREATE TABLE `%s` (\n' ab_1_actionscheduler_actions ab_1_options ab_1_usermeta ab_1_users > "${dump}"
  [ "$(auto_detect_table_prefix "${dump}")" = "ab_1_" ]
  gzip -k "${dump}"
  [ "$(auto_detect_table_prefix "${dump}.gz")" = "ab_1_" ]
  echo 'CREATE TABLE IF NOT EXISTS `wp_usermeta` (' > "${dump}"
  [ "$(auto_detect_table_prefix "${dump}")" = "wp_" ]
}

@test "site-import falls back to wp_ when the dump has no usermeta table" {
  load_function site/site-import.sh auto_detect_table_prefix
  echo '-- empty' > "${BATS_TEST_TMPDIR}/a.sql"
  [ "$(auto_detect_table_prefix "${BATS_TEST_TMPDIR}/a.sql")" = "wp_" ]
}

# --- harden-ssh ---

@test "harden-ssh says when sshd does not listen on the configured port yet" {
  load_function harden/harden-ssh.sh warn_if_port_not_active
  assert_ssh_healthy() { return 1; }
  run -0 warn_if_port_not_active 2222
  assert_output --partial "port 2222"
  assert_output --partial "systemctl reload ssh"
  assert_ssh_healthy() { return 0; }
  run -0 warn_if_port_not_active 2222
  assert_output ""
}

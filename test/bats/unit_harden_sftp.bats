#!/usr/bin/env bats
# harden-sftp.sh: every SFTP user keeps their own restriction.

load test_helper

setup() {
  export LITESOUP_SSHD_CONF_DIR="${BATS_TEST_TMPDIR}/sshd"
  export LITESOUP_HOME_ROOT="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${LITESOUP_SSHD_CONF_DIR}" "${LITESOUP_HOME_ROOT}"/{client1,client2,deploy}/webapps
  STUBS_FILE="${BATS_TEST_TMPDIR}/stubs.sh"
  # client1 and client2 have a root-owned home, as the chroot needs; deploy does not.
  cat >"${STUBS_FILE}" <<'STUBS'
require_root() { :; }
id() { [ -d "${LITESOUP_HOME_ROOT}/$1" ]; }
getent() { echo "$2:x:1:1::${LITESOUP_HOME_ROOT}/$2:/bin/bash"; }
stat() {
  local user="${3#"${LITESOUP_HOME_ROOT}"/}"
  case "${user}" in
    */webapps) user="${user%/webapps}" ;;
    client*)   user=root ;;
  esac
  if [ "$2" = "%U" ]; then echo "${user}"; else echo "${user}:${user}"; fi
}
chown() { echo "CHOWN: $*"; }
sshd() { :; }
systemctl() { echo "SYSTEMCTL: $*"; }
STUBS
}

harden() {
  run -0 env LITESOUP_ALLOW_TEST_STUBS=1 LITESOUP_TEST_STUBS="${STUBS_FILE}" \
    bash "${REPO_ROOT}/harden/harden-sftp.sh" --user="$1" --no-ssh
}
restricted() { cat "${LITESOUP_SSHD_CONF_DIR}"/*.conf | sed -n 's/^Match User //p' | sort | xargs; }

@test "a second user does not remove the first user's restriction" {
  harden client1
  harden client2
  assert_output --partial "SYSTEMCTL: reload sshd"
  [ "$(restricted)" = "client1 client2" ]
  harden client2
  refute_output --partial "SYSTEMCTL"
}

@test "the user in the old shared file is moved to their own file" {
  printf 'Match User client1\n  ForceCommand internal-sftp\n  ChrootDirectory %s/client1\n' \
    "${LITESOUP_HOME_ROOT}" > "${LITESOUP_SSHD_CONF_DIR}/52-litesoup-sftp-chroot.conf"
  harden client2
  [ "$(restricted)" = "client1 client2" ]
  [ ! -e "${LITESOUP_SSHD_CONF_DIR}/52-litesoup-sftp-chroot.conf" ]
  refute_output --partial "has no SFTP restriction"
}

@test "users who lost their restriction are named, others are not" {
  harden client2
  assert_output --partial "client1 has no SFTP restriction"
  refute_output --partial "deploy has no"
  [ "$(restricted)" = "client2" ]
}

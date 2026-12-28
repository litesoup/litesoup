#!/usr/bin/env bats

load test_helper

# check_distro ID VERSION_ID -- run the installer's distro check against a fake
# /etc/os-release.
check_distro() {
  printf 'ID=%s\nVERSION_ID="%s"\n' "$1" "$2" > "${BATS_TEST_TMPDIR}/os-release"
  run bash -c "export OS_RELEASE_PATH=${BATS_TEST_TMPDIR}/os-release; \
               source ${REPO_ROOT}/install/lib/common.sh; \
               source ${REPO_ROOT}/install/lib/distro.sh; require_supported_ubuntu"
}

@test "require_supported_ubuntu accepts 24.04 and 26.04" {
  check_distro ubuntu 24.04
  [ "$status" -eq 0 ]
  check_distro ubuntu 26.04
  [ "$status" -eq 0 ]
}

@test "require_supported_ubuntu rejects other Ubuntu releases" {
  local v
  for v in 22.04 24.10 25.10 26.10; do
    check_distro ubuntu "${v}"
    [ "$status" -ne 0 ] || { echo "accepted ${v}"; return 1; }
  done
  assert_output --partial "24.04 or 26.04"
}

@test "require_supported_ubuntu rejects Debian" {
  check_distro debian 12
  [ "$status" -ne 0 ]
}

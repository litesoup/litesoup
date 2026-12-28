#!/usr/bin/env bats

load test_helper

setup() {
  source "${REPO_ROOT}/install/lib/common.sh"
  source "${REPO_ROOT}/install/lib/memcached.sh"
  CONF="${BATS_TEST_TMPDIR}/memcached.conf"
  printf '%s\n' '# Default is to listen on localhost' '-m 64' '-l 127.0.0.1' '-l ::1' '-P /var/run/memcached/memcached.pid' > "${CONF}"
}

@test "memcached listens on 127.0.0.1 only, not on the packaged ::1" {
  # memcached exits when it cannot bind ::1, so a box without IPv6 had none.
  run -0 memcached_desired_conf "${CONF}"
  [ "$(grep -c '^-l' <<<"${output}")" -eq 1 ]
  assert_line "-l 127.0.0.1"
  assert_line "-m 64"
  assert_line "-U 0"
}

@test "memcached config does not change on a second run" {
  memcached_desired_conf "${CONF}" > "${CONF}.2"
  memcached_desired_conf "${CONF}.2" > "${CONF}.3"
  cmp "${CONF}.2" "${CONF}.3"
}

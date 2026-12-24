#!/usr/bin/env bats
# webhook_move: a site's webhook follows its domain (#100).

load test_helper

setup() {
  export LITESOUP_WEBHOOK_DIR="${BATS_TEST_TMPDIR}/webhooks"
  export LITESOUP_WEBHOOK_UNIT_DIR="${BATS_TEST_TMPDIR}/units"
  mkdir -p "${LITESOUP_WEBHOOK_DIR}" "${LITESOUP_WEBHOOK_UNIT_DIR}"
  source "${REPO_ROOT}/install/lib/common.sh"
  source "${REPO_ROOT}/site/_webhook.sh"
  trap - ERR
  CALLS="${BATS_TEST_TMPDIR}/calls"
  systemctl() {
    echo "$*" >>"${CALLS}"
    [ "$*" != "${FAIL_ON:-}" ]
  }
}

seed() {
  cat >"${LITESOUP_WEBHOOK_DIR}/old.test.conf" <<'CONF'
# litesoup webhook config for old.test
WEBHOOK_DOMAIN=old.test
WEBHOOK_DOCROOT=/home/u/webapps/old.test
WEBHOOK_USER=u
WEBHOOK_SECRET=s3cret
WEBHOOK_BRANCH=main
WEBHOOK_POST_DEPLOY=make a=b && echo "old.test"
CONF
  webhook_write_units old.test 65299
}

@test "webhook_move keeps port, secret and post-deploy, and removes the old files" {
  seed
  sed -e '1s/old/new/' -e '2s/old/new/' "${LITESOUP_WEBHOOK_DIR}/old.test.conf" >"${BATS_TEST_TMPDIR}/want"
  run -0 webhook_move old.test new.test
  refute_output --partial "s3cret"
  run -0 diff "${BATS_TEST_TMPDIR}/want" "${LITESOUP_WEBHOOK_DIR}/new.test.conf"
  run -0 ls -l "${LITESOUP_WEBHOOK_DIR}/new.test.conf"
  assert_output --regexp '^-rw-------'
  run -0 cat "${LITESOUP_WEBHOOK_UNIT_DIR}/litesoup-webhook@new.test.socket"
  assert_line "ListenStream=65299"
  run -0 cat "${LITESOUP_WEBHOOK_UNIT_DIR}/litesoup-webhook@new.test.service"
  assert_line --regexp '^ExecStart=.* new\.test$'
  run -0 find "${LITESOUP_WEBHOOK_DIR}" "${LITESOUP_WEBHOOK_UNIT_DIR}" -name '*old.test*'
  assert_output ""
}

@test "webhook_move restores the old webhook when the new socket does not start" {
  seed
  FAIL_ON="enable --now litesoup-webhook@new.test.socket" run -1 webhook_move old.test new.test
  assert [ -f "${LITESOUP_WEBHOOK_DIR}/old.test.conf" ]
  assert [ -f "${LITESOUP_WEBHOOK_UNIT_DIR}/litesoup-webhook@old.test.socket" ]
  run -0 find "${LITESOUP_WEBHOOK_DIR}" "${LITESOUP_WEBHOOK_UNIT_DIR}" -name '*new.test*'
  assert_output ""
  run -0 tail -1 "${CALLS}"
  assert_output "enable --now litesoup-webhook@old.test.socket"
}

@test "webhook_move does nothing without a webhook or in a dry run" {
  run -0 webhook_move old.test new.test
  assert_output ""
  seed
  DRY_RUN=1 run -0 webhook_move old.test new.test
  assert_output --partial "[DRYRUN] would move the webhook from old.test to new.test"
  assert [ ! -e "${CALLS}" ]
  assert [ ! -e "${LITESOUP_WEBHOOK_DIR}/new.test.conf" ]
}

@test "webhook_remove stops the socket before the service and removes every file" {
  seed
  run -0 webhook_remove old.test
  run -0 cat "${CALLS}"
  assert_output "disable --now litesoup-webhook@old.test.socket
stop litesoup-webhook@old.test.service
daemon-reload"
  run -0 find "${LITESOUP_WEBHOOK_DIR}" "${LITESOUP_WEBHOOK_UNIT_DIR}" -type f
  assert_output ""
}

@test "webhook_remove does nothing without a webhook and changes nothing in a dry run" {
  run -0 webhook_remove old.test
  assert_output ""
  seed
  DRY_RUN=1 run -0 webhook_remove old.test
  assert_output --partial "[DRYRUN] systemctl disable --now litesoup-webhook@old.test.socket"
  assert [ ! -e "${CALLS}" ]
  assert [ -f "${LITESOUP_WEBHOOK_DIR}/old.test.conf" ]
}

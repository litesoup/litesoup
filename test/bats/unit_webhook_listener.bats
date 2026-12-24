#!/usr/bin/env bats
# The webhook listener embedded in site-set-webhook.sh, driven over real HTTP (#98).

load test_helper

setup() {
  sed -n "/<<'PYEOF'/,/^PYEOF\$/p" "${REPO_ROOT}/site/site-set-webhook.sh" | sed '1d;$d' \
    > "${BATS_TEST_TMPDIR}/listener.py"
  mkdir -p "${BATS_TEST_TMPDIR}/webhooks"
  cat > "${BATS_TEST_TMPDIR}/webhooks/example.test.conf" <<'CONF'
# comment
WEBHOOK_DOMAIN=example.test
WEBHOOK_DOCROOT=/srv/app
WEBHOOK_USER=litesoup
WEBHOOK_SECRET=s3cret=x
WEBHOOK_BRANCH=main
WEBHOOK_POST_DEPLOY=make A=1
CONF
  cat > "${BATS_TEST_TMPDIR}/drive.py" <<'PY'
import hashlib, hmac, http.client, importlib.util, json, socket, sys, threading, urllib.parse
tmp, case = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("listener", tmp + "/listener.py")
L = importlib.util.module_from_spec(spec); spec.loader.exec_module(L)
L.CONFIG_DIR = tmp + "/webhooks"
done = threading.Event()
def fake_deploy(config):
    print("DEPLOY", config["WEBHOOK_DOCROOT"], config["WEBHOOK_POST_DEPLOY"]); done.set()
L.deploy = fake_deploy
sock = socket.create_server(("127.0.0.1", 0))
srv = L.Server(sock, "example.test")
threading.Thread(target=srv.serve_forever, daemon=True).start()

ref = "refs/heads/other" if case == "other-branch" else "refs/heads/main"
body = json.dumps({"ref": ref, "repository": {"full_name": "org/myapp"}}).encode()
headers = {"Content-Type": "application/json", "X-GitHub-Event": "push"}
if case == "form":
    body = urllib.parse.urlencode({"payload": body.decode()}).encode()
    headers["Content-Type"] = "application/x-www-form-urlencoded"
if case == "ping":
    headers["X-GitHub-Event"] = "ping"; body = b'{"zen": "x"}'
if case == "bad-json":
    body = b"not json"
sig = "sha256=" + hmac.new(b"s3cret=x", body, hashlib.sha256).hexdigest()
if case == "gitlab": headers["X-Gitlab-Token"] = "s3cret=x"
elif case == "gitlab-bad": headers["X-Gitlab-Token"] = "nope"
elif case == "plain-secret": headers["X-Hub-Signature-256"] = "sha256=s3cret=x"
elif case == "non-ascii": headers["X-Hub-Signature-256"] = "sha256=\xe9"
elif case == "tampered":
    headers["X-Hub-Signature-256"] = sig; body = body.replace(b"myapp", b"other")
elif case != "unsigned": headers["X-Hub-Signature-256"] = sig
c = http.client.HTTPConnection("127.0.0.1", sock.getsockname()[1], timeout=5)
c.request("POST", "/webhook", body, headers)
print("STATUS", c.getresponse().status)
done.wait(3 if case in ("github", "form", "gitlab") else 0.3)
PY
}

drive() { run -0 python3 "${BATS_TEST_TMPDIR}/drive.py" "${BATS_TEST_TMPDIR}" "$1"; }

@test "webhook: signed GitHub push deploys, whatever the repository is called" {
  drive github
  assert_output --partial "STATUS 202"
  assert_output --partial "DEPLOY /srv/app make A=1"
}

@test "webhook: GitHub form-encoded payload deploys" {
  drive form
  assert_output --partial "STATUS 202"
  assert_output --partial "DEPLOY"
}

@test "webhook: GitLab token deploys" {
  drive gitlab
  assert_output --partial "STATUS 202"
  assert_output --partial "DEPLOY"
}

@test "webhook: unsigned, tampered and wrong-secret requests get 403" {
  local c
  for c in unsigned tampered plain-secret non-ascii gitlab-bad; do
    drive "${c}"
    assert_output --partial "STATUS 403"
    refute_output --partial "DEPLOY"
  done
}

@test "webhook: ping and other branches answer 200 without deploying" {
  local c
  for c in ping other-branch; do
    drive "${c}"
    assert_output --partial "STATUS 200"
    refute_output --partial "DEPLOY"
  done
}

@test "webhook: invalid JSON gets 400" {
  drive bad-json
  assert_output --partial "STATUS 400"
}

@test "webhook: every derived port is valid" {
  run -0 grep -oE '65200 \+ \(hash % [0-9]+' "${REPO_ROOT}/site/site-set-webhook.sh"
  [ "$(( 65200 + ${output##*% } - 1 ))" -le 65535 ]
}

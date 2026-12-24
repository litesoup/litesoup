#!/usr/bin/env bash
# site/site-set-webhook.sh — set up a Git webhook auto-deploy for a site.
#
# Creates a lightweight webhook listener (systemd + Python) that pulls the
# latest code from Git whenever the remote repo sends a push event.
#
# Usage:
#   sudo bash site-set-webhook.sh --domain=DOMAIN [options]
#
# Options:
#   --domain=DOMAIN      Required. Site domain.
#   --user=NAME          System user (auto-detected).
#   --secret=STRING      Webhook secret for request validation (auto-generated).
#   --port=PORT          Listener port (default: 65200 + hash of domain).
#   --branch=BRANCH      Branch to track (default: the repo's current branch or main).
#   --post-deploy=CMD    Optional command to run after git pull (e.g. "make build").
#   --remove             Remove the webhook and disable the service.
#   --dry-run            Preview without executing.
#   --help               Show this help.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# shellcheck source=../install/lib/common.sh
source "${REPO_ROOT}/install/lib/common.sh"
# shellcheck source=./_vhost_render.sh
source "${REPO_ROOT}/site/_vhost_render.sh"
# shellcheck source=./_webhook.sh
source "${REPO_ROOT}/site/_webhook.sh"

DOMAIN=""
SITE_NAME_ARG=""
SITE_USER=""
SECRET=""
PORT=""
BRANCH=""
POST_DEPLOY=""
REMOVE=0

usage() {
  cat <<'EOF'
litesoup site-set-webhook — set up Git webhook auto-deploy for a site

Usage: sudo bash site-set-webhook.sh (--name=APP | --domain=D) [options]

Options:
  --name=APP           Application slug of the site (preferred; docroot resolved).
  --domain=DOMAIN      Domain of the site (backward-compat alias).
  --user=NAME          System user (auto-detected).
  --secret=STRING      Webhook secret (auto-generated if omitted).
  --port=PORT          Listener port (default: auto from domain hash).
  --branch=BRANCH      Branch to track (default: repo's current branch).
  --post-deploy=CMD    Command to run after git pull (e.g. "make build").
  --remove             Remove webhook and disable service.
  --dry-run            Preview without executing.
  --help, -h           Show this help.

Examples:
  sudo bash site-set-webhook.sh --name=myapp
  sudo bash site-set-webhook.sh --name=myapp --secret=mypass
  sudo bash site-set-webhook.sh --name=myapp --post-deploy="npm run build"
  sudo bash site-set-webhook.sh --name=myapp --remove
EOF
}

parse_args() {
  local arg
  for arg in "$@"; do
    case "${arg}" in
      --name=*)       SITE_NAME_ARG="${arg#*=}" ;;
      --domain=*)     DOMAIN="${arg#*=}" ;;
      --user=*)       SITE_USER="${arg#*=}" ;;
      --secret=*)     SECRET="${arg#*=}" ;;
      --port=*)       PORT="${arg#*=}" ;;
      --branch=*)     BRANCH="${arg#*=}" ;;
      --post-deploy=*) POST_DEPLOY="${arg#*=}" ;;
      --remove)       REMOVE=1 ;;
      --dry-run)      DRY_RUN=1 ;;
      --help|-h)      usage; exit 0 ;;
      *) log_error "unknown argument: ${arg}"; usage; exit 64 ;;
    esac
  done
  export DRY_RUN
  if [ -n "${SITE_NAME_ARG}" ] && [ -z "${DOMAIN}" ]; then
    DOMAIN="$(resolve_name_to_domain "${SITE_NAME_ARG}" 2>/dev/null || true)"
    if [ -z "${DOMAIN}" ]; then
      log_error "--name=${SITE_NAME_ARG}: no site with that app name found"; usage; exit 64
    fi
  fi
}

main() {
  parse_args "$@"
  require_root

  if [ -z "${DOMAIN}" ]; then
    log_error "--domain (or --name) is required"; usage; exit 64
  fi

  # 1. Resolve site user
  if [ -z "${SITE_USER}" ]; then
    SITE_USER="$(existing_site_owner "${DOMAIN}" 2>/dev/null || echo "${DEFAULT_SITE_USER}")"
  fi

  # Docroot derives from the app SITE_NAME (stable slug); fall back to metadata
  # or domain for pre --name sites.
  local docroot
  docroot="$(awk -F= -v k=DOCROOT '$1==k {print $2; exit}' "/etc/litesoup/vhost/${DOMAIN}.conf" 2>/dev/null || true)"
  if [ -z "${docroot}" ]; then
    docroot="/home/${SITE_USER}/webapps/${SITE_NAME_ARG:-${DOMAIN}}"
  fi
  local config_file="${LITESOUP_WEBHOOK_DIR}/${DOMAIN}.conf"
  local service_name="litesoup-webhook@${DOMAIN}"

  # ── Remove mode ──────────────────────────────────────────────────────────
  if [ "${REMOVE}" = "1" ]; then
    log_info "site-set-webhook: removing webhook for ${DOMAIN}..."
    webhook_remove "${DOMAIN}"
    log_info "site-set-webhook: removed webhook for ${DOMAIN}"
    return 0
  fi

  # ── Setup mode ───────────────────────────────────────────────────────────
  if [ ! -d "${docroot}/.git" ]; then
    log_error "site-set-webhook: ${docroot} is not a git repository"
    exit 1
  fi

  # 2. Determine defaults
  if [ -z "${SECRET}" ]; then
    SECRET="$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32 || true)"
    log_info "site-set-webhook: generated secret: ${SECRET}"
  fi
  if [ -z "${PORT}" ]; then
    # Derive port from domain hash: 65200 + (crc32 mod 336), at most 65535
    local hash
    hash="$(printf '%s' "${DOMAIN}" | cksum | awk '{print $1}')"
    PORT="$(( 65200 + (hash % 336) ))"
  fi
  if [ -z "${BRANCH}" ]; then
    BRANCH="$(sudo -H -u "${SITE_USER}" git -C "${docroot}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "main")"
  fi

  log_info "site-set-webhook: setting up webhook for ${DOMAIN}"
  log_info "  docroot = ${docroot}"
  log_info "  port    = ${PORT}"
  log_info "  branch  = ${BRANCH}"
  log_info "  secret  = ${SECRET}"

  # 3. Create config directory
  run_or_dryrun mkdir -p "${LITESOUP_WEBHOOK_DIR}"

  # 4. Write config
  if [ "${DRY_RUN}" != "1" ]; then
    cat > "${config_file}" <<HOOKCONF
# litesoup webhook config for ${DOMAIN}
WEBHOOK_DOMAIN=${DOMAIN}
WEBHOOK_DOCROOT=${docroot}
WEBHOOK_USER=${SITE_USER}
WEBHOOK_SECRET=${SECRET}
WEBHOOK_BRANCH=${BRANCH}
WEBHOOK_POST_DEPLOY=${POST_DEPLOY:-}
HOOKCONF
    chmod 0600 "${config_file}"
  fi
  log_info "site-set-webhook: config written to ${config_file}"

  # 5. Install webhook listener Python script
  if [ "${DRY_RUN}" != "1" ]; then
    # Always rewritten, so re-running this script updates an older listener.
    install -d -m 0755 "$(dirname "${WEBHOOK_LISTENER}")"
    cat > "${WEBHOOK_LISTENER}" <<'PYEOF'
#!/usr/bin/env python3
"""litesoup webhook listener — receives Git push events and deploys one site.

Usage (systemd socket activation): webhook-listener.py DOMAIN

Each site has its own port and systemd units, so DOMAIN says which site to
deploy; the repository name does not matter. Reads
/etc/litesoup/webhooks/<DOMAIN>.conf, checks the request against the webhook
secret, answers, and then runs:
  1. git pull --ff-only
  2. git submodule update --init --recursive (if .gitmodules exists)
  3. Optional post-deploy command

Accepted proof of the secret:
  - X-Hub-Signature-256: HMAC-SHA256 of the request body (GitHub, Gitea, Forgejo)
  - X-Gitlab-Token: the secret itself (GitLab)

The answer is sent before the deploy because GitHub gives up after 10 seconds.
Deploy results are in the journal: journalctl -u 'litesoup-webhook@DOMAIN'
"""

import hashlib
import hmac
import json
import os
import socket
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

CONFIG_DIR = "/etc/litesoup/webhooks"
# Anyone can reach this port, so these limits bound the memory that requests
# without a valid signature can use.
MAX_BODY = 10 * 1024 * 1024
MAX_CONNECTIONS = 8
REQUEST_TIMEOUT = 30  # seconds for one whole request, however slowly it arrives
IDLE_EXIT = 60  # seconds without requests; systemd starts us again when needed
COMMAND_TIMEOUT = 900  # composer and npm can be slow

deploy_lock = threading.Lock()


def log(msg):
    print(f"[webhook] {msg}", flush=True)


def load_config(domain):
    config = {}
    with open(os.path.join(CONFIG_DIR, f"{domain}.conf")) as fh:
        for line in fh:
            line = line.strip()
            if "=" in line and not line.startswith("#"):
                k, v = line.split("=", 1)
                config[k] = v
    return config


def is_authentic(secret, headers, body):
    if not secret:
        return False
    signature = headers.get("X-Hub-Signature-256")
    if signature is not None:
        expected = "sha256=" + hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
        given = signature
    else:
        expected = secret
        given = headers.get("X-Gitlab-Token", "")
    # Bytes, because compare_digest rejects non-ASCII strings.
    return hmac.compare_digest(given.encode("utf-8", "replace"), expected.encode())


def deploy(config):
    docroot = config["WEBHOOK_DOCROOT"]
    branch = config.get("WEBHOOK_BRANCH", "main")
    post_deploy = config.get("WEBHOOK_POST_DEPLOY", "")

    def run(*cmd):
        proc = subprocess.run(
            ["sudo", "-H", "-u", config["WEBHOOK_USER"], *cmd],
            cwd=docroot, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace", timeout=COMMAND_TIMEOUT,
        )
        for line in proc.stdout.splitlines():
            log(f"  {line}")
        proc.check_returncode()

    # One deploy at a time: a second push waits for the first to finish.
    with deploy_lock:
        log(f"deploying: {docroot} ({branch})")
        try:
            run("git", "fetch", "origin")
            run("git", "checkout", branch)
            run("git", "pull", "--ff-only", "origin", branch)
            if os.path.exists(os.path.join(docroot, ".gitmodules")):
                run("git", "submodule", "update", "--init", "--recursive")
            if post_deploy:
                log(f"running post-deploy: {post_deploy}")
                run("sh", "-c", post_deploy)
            log("deploy complete")
        except (subprocess.SubprocessError, OSError) as e:
            log(f"deploy FAILED: {e}")


class Handler(BaseHTTPRequestHandler):
    def respond(self, status, text):
        log(f"{status} {text}")
        data = (text + "\n").encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.respond(411, "Content-Length required")
        if not 0 <= length <= MAX_BODY:
            return self.respond(413, "request body too large")
        if "X-Hub-Signature-256" not in self.headers and "X-Gitlab-Token" not in self.headers:
            # Read a small body anyway: closing with unread data resets the
            # connection, and the client would not see the answer.
            self.rfile.read(min(length, 65536))
            return self.respond(403, "invalid or missing signature")
        body = self.rfile.read(length)
        if len(body) < length:
            return log("client left or was too slow")

        config = load_config(self.server.domain)
        if not is_authentic(config.get("WEBHOOK_SECRET", ""), self.headers, body):
            return self.respond(403, "invalid or missing signature")

        if self.headers.get("X-GitHub-Event") == "ping":
            return self.respond(200, "pong")

        try:
            if self.headers.get_content_type() == "application/x-www-form-urlencoded":
                body = parse_qs(body.decode())["payload"][0]
            ref = json.loads(body).get("ref")
        except (ValueError, KeyError, AttributeError):
            return self.respond(400, "invalid payload")

        expected_ref = "refs/heads/" + config.get("WEBHOOK_BRANCH", "main")
        if ref != expected_ref:
            return self.respond(200, f"ignored: {ref} is not {expected_ref}")

        try:
            self.respond(202, "deploy started")
        except OSError as e:
            log(f"client left before the answer: {e}")
        threading.Thread(target=deploy, args=(config,)).start()


class Server(ThreadingHTTPServer):
    timeout = IDLE_EXIT

    def __init__(self, sock, domain):
        super().__init__(sock.getsockname(), Handler, bind_and_activate=False)
        self.socket.close()
        self.socket = sock
        self.domain = domain
        self.idle = False
        self.slots = threading.BoundedSemaphore(MAX_CONNECTIONS)

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            log("too many connections: one refused")
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        def expire():
            try:
                request.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass  # already closed

        timer = threading.Timer(REQUEST_TIMEOUT, expire)
        timer.daemon = True
        try:
            timer.start()
            super().process_request_thread(request, client_address)
        finally:
            timer.cancel()
            self.slots.release()

    def handle_timeout(self):
        self.idle = not deploy_lock.locked()


def main():
    if len(sys.argv) != 2 or os.environ.get("LISTEN_FDS") != "1":
        sys.exit("usage: webhook-listener.py DOMAIN (started by a systemd socket)")
    server = Server(socket.socket(fileno=3), sys.argv[1])
    while not server.idle:
        server.handle_request()


if __name__ == "__main__":
    main()
PYEOF
    chmod 0755 "${WEBHOOK_LISTENER}"
  fi

  # 6. Install systemd units — socket + service
  if [ "${DRY_RUN}" != "1" ]; then
    webhook_write_units "${DOMAIN}" "${PORT}"
    systemctl daemon-reload
    # Stop units from an earlier run first, or they keep the old settings.
    systemctl stop "${service_name}.socket" "${service_name}.service" 2>/dev/null || true
    systemctl enable --now "${service_name}.socket"
    log_info "site-set-webhook: socket enabled on port ${PORT}"
  fi

  # 7. Print webhook URL + secret
  local ip
  ip="$(curl -fsSL ifconfig.me 2>/dev/null || hostname -I | awk '{print $1}' || echo "SERVER_IP")"
  log_info "site-set-webhook: COMPLETE for ${DOMAIN}"
  echo ""
  echo "═══════════════════════════════════════════════════════"
  echo "  Webhook URL:"
  echo "    http://${ip}:${PORT}/webhook"
  echo ""
  echo "  Secret:"
  echo "    ${SECRET}"
  echo ""
  echo "  Configure your Git provider to send push events to"
  echo "  the URL above with the secret as:"
  echo "    - GitHub:   'Secret' in the 'Add webhook' form"
  echo "    - GitLab:   'Secret Token' in webhook settings"
  echo "    - Gitea:    'Secret' in webhook settings"
  echo ""
  echo "  If the firewall is on, open the port: ufw allow ${PORT}/tcp"
  echo "  Deploy log: journalctl -u ${service_name}"
  echo ""
  echo "  Only pushes to branch '${BRANCH}' trigger a deploy."
  echo "═══════════════════════════════════════════════════════"
}

main "$@"

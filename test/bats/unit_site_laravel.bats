#!/usr/bin/env bats
# Laravel/generic sites: Git clone, TLS webroot, site metadata, DB credentials (#98).

load test_helper

setup() {
  export WORK="${BATS_TEST_TMPDIR}"
  export LITESOUP_DB_CREDS_DIR="${WORK}/creds"
  export LITESOUP_VHOST_META_DIR="${WORK}/meta"
  export APP="${WORK}/app"
  mkdir -p "${LITESOUP_VHOST_META_DIR}"
  STUBS_FILE="${WORK}/stubs.sh"
  # `sudo -H -u USER cmd...` runs cmd. The git and composer stand-ins refuse a
  # non-empty target, as the real ones do.
  cat >"${STUBS_FILE}" <<'STUBS'
require_root() { :; }
ensure_user() { :; }
ensure_php_pool_for_user() { :; }
mariadb_root() { cat >> "${WORK}/sql"; }
write_vhost() { echo "VHOST: tls=${TLS_MODE} name=${SITE_NAME:-} docroot=${DOCROOT} public=${VHOST_DOCROOT}"; }
certbot_obtain() { echo "OBTAIN: $*"; }
certbot_self_signed() { :; }
timeout() { shift; "$@"; }
sudo() { shift 3; "$@"; }
install() {
  local a=()
  while [ "$#" -gt 0 ]; do
    case "$1" in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac
  done
  command install "${a[@]}"
}
must_be_empty() {
  [ -z "$(ls -A "$1" 2>/dev/null)" ] || { echo "target not empty: $1"; return 1; }
}
ssh-keygen() { [ -f "${WORK}/known" ]; }
ssh-keyscan() { echo "${!#} ssh-ed25519 KEY"; }
git() {
  echo "GIT: $*"
  [ "$1" = clone ] || return 0
  if [ -f "${WORK}/clone-fails" ]; then
    echo "fatal: cannot read https://TOKEN@git.test/app.git" >&2
    return 128
  fi
  local target="${!#}"
  must_be_empty "${target}" || return 128
  mkdir -p "${target}/.git"
  cp -R "${WORK}/repo/." "${target}/"
}
composer() { php_stub composer "$@"; }
command() {
  case "$*" in
    "-v composer") echo composer ;;
    "-v crontab")  return 1 ;;  # never touch the real crontab
    *)             builtin command "$@" ;;
  esac
}
php_stub() {
  echo "PHP: $*"
  case "$*" in
    *create-project*)
      must_be_empty "${!#}" || return 1
      mkdir -p "${!#}/public"
      touch "${!#}/artisan"
      if [ -f "${WORK}/composer-fails" ]; then rm "${WORK}/composer-fails"; return 1; fi
      mkdir -p "${!#}/vendor"
      touch "${!#}/vendor/autoload.php"
      printf 'APP_KEY=base64:x\nDB_CONNECTION=sqlite\n# DB_HOST=127.0.0.1\n' > "${!#}/.env" ;;
  esac
}
php() { php_stub "$@"; }
php8.4() { php_stub "$@"; }
wp() { echo "WP: $*"; }
STUBS
  mkdir -p "${WORK}/repo/public"
  touch "${WORK}/repo/artisan" "${WORK}/repo/public/index.php"
  printf 'APP_ENV=local\nAPP_KEY=\nAPP_DEBUG=true\nDB_CONNECTION=sqlite\n# DB_HOST=127.0.0.1\n# DB_PASSWORD=\n' \
    > "${WORK}/repo/.env.example"
}

# Run site-create.sh with /home/litesoup/webapps/myapp moved into the temp dir.
create() {
  mkdir -p "${WORK}/site" "${WORK}/install"
  ln -sfn "${REPO_ROOT}/install/lib" "${WORK}/install/lib"
  ln -sfn "${REPO_ROOT}/site/_vhost_render.sh" "${WORK}/site/_vhost_render.sh"
  sed "s|/home/\${SITE_USER}/webapps/\${SITE_NAME}|${APP}|g" \
    "${REPO_ROOT}/site/site-create.sh" | sed "s|/home/\${SITE_USER}/.ssh|${WORK}/ssh|g" \
    > "${WORK}/site/site-create.sh"
  env LITESOUP_ALLOW_TEST_STUBS=1 LITESOUP_TEST_STUBS="${STUBS_FILE}" DRY_RUN=0 \
    bash "${WORK}/site/site-create.sh" --name=myapp --domain=example.test "$@"
}

saved_pw() { sed -n 's/^DB_PASSWORD=//p' "${LITESOUP_DB_CREDS_DIR}"/*.env; }

@test "laravel + --git-repo: clones, writes .env, runs no WordPress step" {
  run -0 create --framework=laravel --git-repo=https://git.test/app.git
  assert_output --partial "GIT: clone"
  assert_output --partial "PHP: composer install"
  assert_output --partial "key:generate"
  refute_output --partial "WP:"
  refute_output --partial "create-project"
  [ -f "${APP}/public/index.php" ]
  [ ! -e "${APP}/.htaccess" ]

  run -0 cat "${APP}/.env"
  assert_line "DB_CONNECTION=mysql"
  assert_line "DB_HOST=localhost"
  assert_line "DB_PASSWORD=$(saved_pw)"
  assert_line "APP_ENV=production"
  assert_line "APP_DEBUG=false"
  refute_line --partial "# DB_"
}

@test "generic + --git-repo: clones only, and creates a missing public/" {
  rm "${WORK}/repo/public/index.php"
  rmdir "${WORK}/repo/public"
  run -0 create --framework=generic --git-repo=https://git.test/app.git
  assert_output --partial "GIT: clone"
  assert_output --partial "no public/"
  refute_output --partial "WP:"
  refute_output --partial "PHP:"
  [ -d "${APP}/public" ]
  [ ! -e "${APP}/.env" ]
}

@test "wordpress + --git-repo still gets the WordPress steps" {
  run -0 create --git-repo=https://git.test/app.git
  assert_output --partial "WP: --path=${APP} config create"
  [ -f "${APP}/.htaccess" ]
}

@test "laravel without --git-repo: create-project gets an empty folder" {
  run -0 create --framework=laravel
  assert_output --partial "create-project"
  assert_output --partial "migrate --force"
  # The key from create-project must survive.
  refute_output --partial "key:generate"
  grep -qx "DB_CONNECTION=mysql" "${APP}/.env"
}

@test "a new Laravel project that stopped half way is finished by a re-run" {
  touch "${WORK}/composer-fails"
  run -1 create --framework=laravel
  assert_output --partial "run the same command again"
  run -0 create --framework=laravel
  assert_output --partial "PHP: composer install"
  assert_output --partial "migrate --force"
  assert_output --partial "key:generate"
  grep -qx "DB_CONNECTION=mysql" "${APP}/.env"
  grep -qx "DB_PASSWORD=$(saved_pw)" "${APP}/.env"
}

@test "a re-run leaves the .env of a finished new project alone" {
  create --framework=laravel
  printf 'APP_KEY=base64:x\nDB_CONNECTION=sqlite\n' > "${APP}/.env"
  touch "${APP}/vendor/autoload.php"
  run -0 create --framework=laravel
  refute_output --partial "PHP: composer install"
  refute_output --partial "migrate --force"
  [ "$(cat "${APP}/.env")" = "$(printf 'APP_KEY=base64:x\nDB_CONNECTION=sqlite')" ]
}

@test "git@ repository: the host key is saved once, for the site user" {
  run -0 create --framework=laravel --git-repo=git@git.test:org/app.git
  [ "$(cat "${WORK}/ssh/known_hosts")" = "git.test ssh-ed25519 KEY" ]
}

@test "git@ repository: a known host is left alone, https needs none" {
  touch "${WORK}/known"
  create --framework=laravel --git-repo=git@git.test:org/app.git
  [ ! -e "${WORK}/ssh" ]
  rm "${WORK}/known"
  create --framework=laravel --git-repo=https://git.test/app.git
  [ ! -e "${WORK}/ssh" ]
}

@test "a failed clone shows git's own error without the token" {
  touch "${WORK}/clone-fails"
  run -1 create --framework=laravel --git-repo=https://TOKEN@git.test/app.git
  assert_output --partial "fatal: cannot read https://***@git.test/app.git"
  refute_output --partial "fatal: cannot read https://TOKEN"
}

@test "laravel + --git-repo stops when the repo is not a Laravel app" {
  rm "${WORK}/repo/artisan"
  run -1 create --framework=laravel --git-repo=https://git.test/app.git
  assert_output --partial "no artisan file"
}

@test "letsencrypt for laravel uses the public/ folder Apache serves" {
  run -0 create --framework=laravel --tls=letsencrypt --email=ops@example.test
  assert_output --partial "OBTAIN: example.test ops@example.test ${APP}/public"
}

@test "DB credentials: root-only file, path printed, password not printed" {
  run -0 create --framework=generic
  local file pw
  file="$(ls "${LITESOUP_DB_CREDS_DIR}"/*.env)"
  pw="$(saved_pw)"
  [ "${#pw}" -eq 24 ]
  [ "$(ls -l "${file}" | cut -c1-10)" = "-rw-------" ]
  assert_output --partial "${file}"
  refute_output --partial "${pw}"
}

@test "re-run keeps the DB password and an existing .env" {
  create --framework=laravel --git-repo=https://git.test/app.git
  local pw
  pw="$(saved_pw)"
  echo "CUSTOM=1" >> "${APP}/.env"
  run -0 create --framework=laravel --git-repo=https://git.test/app.git
  assert_output --partial "pull --ff-only"
  [ "$(saved_pw)" = "${pw}" ]
  grep -qx "CUSTOM=1" "${APP}/.env"
}

@test "re-run follows a password the operator changed in .env" {
  create --framework=laravel --git-repo=https://git.test/app.git
  sed 's/^DB_PASSWORD=.*/DB_PASSWORD="OperatorChosen12345"/' "${APP}/.env" > "${WORK}/env"
  cp "${WORK}/env" "${APP}/.env"
  create --framework=laravel --git-repo=https://git.test/app.git
  [ "$(saved_pw)" = "OperatorChosen12345" ]
}

# --- site metadata kept by every script that calls write_vhost ---------------

existing_laravel_site() {
  cat >>"${STUBS_FILE}" <<'STUBS'
existing_site_owner() { echo "litesoup"; }
existing_site_php() { echo "8.3"; }
existing_site_docroot() { echo "/home/litesoup/webapps/myapp/public"; }
_find_vhost() { [ "$1" = "example.test" ] && echo "/nonexistent/example.test.conf"; }
STUBS
  printf 'SITE_USER=litesoup\nDOCROOT=%s\nSITE_NAME=%s\nDOMAIN=example.test\n' "$1" "$2" \
    > "${LITESOUP_VHOST_META_DIR}/example.test.conf"
}

run_site_script() {
  local script="$1"
  shift
  run -0 env LITESOUP_ALLOW_TEST_STUBS=1 LITESOUP_TEST_STUBS="${STUBS_FILE}" DRY_RUN=1 \
    bash "${REPO_ROOT}/site/${script}" "$@"
}

KEPT="name=myapp docroot=/home/litesoup/webapps/myapp public=/home/litesoup/webapps/myapp/public"

@test "site-set-tls keeps SITE_NAME and the app root" {
  existing_laravel_site /home/litesoup/webapps/myapp myapp
  run_site_script site-set-tls.sh --name=myapp --tls=letsencrypt --email=ops@example.test
  assert_output --partial "OBTAIN: example.test ops@example.test /home/litesoup/webapps/myapp/public"
  assert_output --partial "${KEPT}"
}

@test "site-set-tls repairs metadata an older version overwrote" {
  existing_laravel_site /home/litesoup/webapps/myapp/public example.test
  run_site_script site-set-tls.sh --domain=example.test --tls=none
  assert_output --partial "${KEPT}"
}

@test "site-set-tls repairs a name that is a domain the site no longer has" {
  existing_laravel_site /home/litesoup/webapps/myapp old.test
  run_site_script site-set-tls.sh --domain=example.test --tls=none
  assert_output --partial "${KEPT}"
}

@test "site-set-php keeps SITE_NAME and the app root" {
  existing_laravel_site /home/litesoup/webapps/myapp myapp
  run_site_script site-set-php.sh --name=myapp --php=8.4
  assert_output --partial "${KEPT}"
}

@test "site-set-domain keeps public/ as the web root, by name and by domain" {
  existing_laravel_site /home/litesoup/webapps/myapp myapp
  run_site_script site-set-domain.sh --name=myapp --new-domain=new.test
  assert_output --partial "${KEPT}"
  run_site_script site-set-domain.sh --domain=example.test --new-domain=new.test
  assert_output --partial "${KEPT}"
}

@test "a site without metadata falls back to its vhost" {
  existing_laravel_site x x
  rm "${LITESOUP_VHOST_META_DIR}/example.test.conf"
  run_site_script site-set-tls.sh --domain=example.test --tls=none
  assert_output --partial "${KEPT}"
}

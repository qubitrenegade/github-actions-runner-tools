#!/bin/sh
set -eu

trusted_origin="https://github.com/qubitrenegade/github-actions-runner-tools.git"
origin_url="${RUNNER_TOOLS_ORIGIN:-$trusted_origin}"
case "$origin_url" in
  "$trusted_origin") ;;
  /*)
    [ "${RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN:-}" = "1" ] && [ -d "$origin_url" ] \
      || { printf 'runner-tools bootstrap: local origins require explicit test opt-in\n' >&2; exit 1; }
    ;;
  *)
    printf 'runner-tools bootstrap: origin must be the canonical repository or an opted-in local test path\n' >&2
    exit 1
    ;;
esac
project_root="${RUNNER_TOOLS_PROJECT_ROOT:-$PWD}"
version_file="${RUNNER_TOOLS_VERSION_FILE:-$project_root/.runner-tools-version}"
verified_ref="${RUNNER_TOOLS_VERIFIED_REF:-}"
active_lock=""
session_root=""

fail() {
  printf 'runner-tools bootstrap: %s\n' "$*" >&2
  exit 1
}

release_lock() {
  [ -n "$active_lock" ] || return 0
  exec 9>&-
  active_lock=""
}

cleanup() {
  status=$?
  trap - 0 HUP INT TERM
  if [ -n "$session_root" ] && [ -d "$session_root" ]; then
    rm -rf -- "$session_root"
  fi
  release_lock
  exit "$status"
}

acquire_lock() {
  [ -z "$active_lock" ] || fail "bootstrap attempted to acquire two locks simultaneously"
  lock_file=$(
    safe_python "$python_command" -I -S -c '
import hashlib
import os
import stat
import sys

target = os.path.realpath(sys.argv[1])
lock_root = f"/tmp/runner-tools-bootstrap-{os.getuid()}"
try:
    os.mkdir(lock_root, 0o700)
except FileExistsError:
    pass
root = os.lstat(lock_root)
if not stat.S_ISDIR(root.st_mode) or root.st_uid != os.getuid() or stat.S_IMODE(root.st_mode) != 0o700:
    raise SystemExit("bootstrap lock root is unsafe")
digest = hashlib.sha256(target.encode("utf-8")).hexdigest()
path = os.path.join(lock_root, f"bootstrap-{digest}.lock")
flags = os.O_RDWR | os.O_CREAT | os.O_CLOEXEC
if hasattr(os, "O_NOFOLLOW"):
    flags |= os.O_NOFOLLOW
descriptor = os.open(path, flags, 0o600)
metadata = os.fstat(descriptor)
if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.getuid() or stat.S_IMODE(metadata.st_mode) != 0o600:
    os.close(descriptor)
    raise SystemExit("bootstrap lock file is unsafe")
os.close(descriptor)
print(path)
' "$1"
  )
  # The private mode-0700 parent prevents a checkout from racing this verified
  # path. Read/write opening avoids truncating even if the invariant is broken.
  exec 9<>"$lock_file"
  safe_python "$python_command" -I -S -c '
import fcntl
import time

deadline = time.monotonic() + 30
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.monotonic() >= deadline:
            raise SystemExit("timed out waiting for bootstrap lock")
        time.sleep(0.1)
'
  active_lock="$lock_file"
}

trap cleanup 0 HUP INT TERM

if [ "$(id -u)" -eq 0 ]; then
  fail "POSIX bootstrap must run as an unprivileged user"
fi
if [ -n "$verified_ref" ]; then
  ref="$verified_ref"
else
  [ -f "$version_file" ] || fail "missing version pin: $version_file"
  ref=$(sed -e 's/[[:space:]]//g' "$version_file")
fi
printf '%s\n' "$ref" | grep -Eq '^[0-9a-fA-F]{40}$' \
  || fail "version pin must be a full 40-character hexadecimal commit SHA"
ref=$(printf '%s' "$ref" | tr 'A-F' 'a-f')

command -v git >/dev/null 2>&1 || fail "git is required"
safe_git() {
  env -i \
    PATH="$PATH" \
    LANG="${LANG:-C}" \
    LC_ALL="${LC_ALL:-}" \
    HTTPS_PROXY="${HTTPS_PROXY:-}" \
    HTTP_PROXY="${HTTP_PROXY:-}" \
    ALL_PROXY="${ALL_PROXY:-}" \
    NO_PROXY="${NO_PROXY:-}" \
    https_proxy="${https_proxy:-}" \
    http_proxy="${http_proxy:-}" \
    all_proxy="${all_proxy:-}" \
    no_proxy="${no_proxy:-}" \
    SSL_CERT_FILE="${SSL_CERT_FILE:-}" \
    SSL_CERT_DIR="${SSL_CERT_DIR:-}" \
    GIT_CONFIG_NOSYSTEM=1 \
    GIT_CONFIG_GLOBAL=/dev/null \
    GIT_TERMINAL_PROMPT=0 \
    git "$@"
}
safe_python() {
  env -i \
    PATH="$PATH" \
    LANG="${LANG:-C}" \
    LC_ALL="${LC_ALL:-}" \
    HTTPS_PROXY="${HTTPS_PROXY:-}" \
    HTTP_PROXY="${HTTP_PROXY:-}" \
    ALL_PROXY="${ALL_PROXY:-}" \
    NO_PROXY="${NO_PROXY:-}" \
    https_proxy="${https_proxy:-}" \
    http_proxy="${http_proxy:-}" \
    all_proxy="${all_proxy:-}" \
    no_proxy="${no_proxy:-}" \
    SSL_CERT_FILE="${SSL_CERT_FILE:-}" \
    SSL_CERT_DIR="${SSL_CERT_DIR:-}" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONSAFEPATH=1 \
    PIP_CONFIG_FILE=/dev/null \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_INPUT=1 \
    "$@"
}
runtime_python() {
  env -i \
    PATH="$PATH" \
    HOME="${HOME:-}" \
    LANG="${LANG:-C}" \
    LC_ALL="${LC_ALL:-}" \
    XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-}" \
    XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-}" \
    GH_CONFIG_DIR="${GH_CONFIG_DIR:-}" \
    GH_TOKEN="${GH_TOKEN:-}" \
    GITHUB_TOKEN="${GITHUB_TOKEN:-}" \
    CONTAINER_CONNECTION="${CONTAINER_CONNECTION:-}" \
    CONTAINER_HOST="${CONTAINER_HOST:-}" \
    CONTAINER_SSHKEY="${CONTAINER_SSHKEY:-}" \
    CONTAINER_CERT_PATH="${CONTAINER_CERT_PATH:-}" \
    DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-}" \
    SSH_AUTH_SOCK="${SSH_AUTH_SOCK:-}" \
    RUNNER_TOOLS_PROFILE="${RUNNER_TOOLS_PROFILE:-}" \
    RUNNER_TOOLS_PROJECT_ROOT="$project_root" \
    HTTPS_PROXY="${HTTPS_PROXY:-}" \
    HTTP_PROXY="${HTTP_PROXY:-}" \
    ALL_PROXY="${ALL_PROXY:-}" \
    NO_PROXY="${NO_PROXY:-}" \
    https_proxy="${https_proxy:-}" \
    http_proxy="${http_proxy:-}" \
    all_proxy="${all_proxy:-}" \
    no_proxy="${no_proxy:-}" \
    SSL_CERT_FILE="${SSL_CERT_FILE:-}" \
    SSL_CERT_DIR="${SSL_CERT_DIR:-}" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONSAFEPATH=1 \
    "$@"
}
python_command=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1 \
    && safe_python "$candidate" -I -S -c \
      'import sys; raise SystemExit(sys.version_info < (3, 11))'; then
    python_command="$candidate"
    break
  fi
done
if [ -z "$python_command" ] && command -v mise >/dev/null 2>&1; then
  mise_python=$(mise which python 2>/dev/null || true)
  if [ -x "$mise_python" ] \
    && safe_python "$mise_python" -I -S -c \
      'import sys; raise SystemExit(sys.version_info < (3, 11))'; then
    python_command="$mise_python"
  fi
fi
[ -n "$python_command" ] || fail "Python 3.11 or newer is required"

session_parent="$project_root/.runner-tools/sessions"
mkdir -p "$session_parent"
session_root=$(mktemp -d "$session_parent/bootstrap-XXXXXXXX")
chmod 0700 "$session_root"
acquire_lock "$project_root/.runner-tools/bootstrap"
git_directory="$session_root/repository.git"
safe_git init --bare "$git_directory"
safe_git --git-dir="$git_directory" fetch --depth=1 "$origin_url" "$ref"
resolved=$(safe_git --git-dir="$git_directory" rev-parse FETCH_HEAD)
[ "$resolved" = "$ref" ] || fail "fetched commit does not match the requested pin"
safe_git --git-dir="$git_directory" fsck --strict --no-dangling "$resolved"
source_archive="$session_root/source.tar"
safe_git --git-dir="$git_directory" archive \
  --format=tar \
  --output="$source_archive" \
  "$resolved"
release_lock

source_root="$session_root/source"
environment_root="$session_root/venv"
mkdir -p "$source_root"
tar -xf "$source_archive" -C "$source_root"
rm -f -- "$source_archive"
(cd "$session_root" && safe_python "$python_command" -I -S -m venv "$environment_root")
(cd "$session_root" && safe_python "$environment_root/bin/python" -I -m pip install \
  --disable-pip-version-check \
  --require-hashes \
  --requirement "$source_root/requirements/runtime.txt")
(cd "$session_root" && safe_python "$environment_root/bin/python" -I -m pip install \
  --disable-pip-version-check \
  --no-build-isolation \
  --no-deps \
  "$source_root")
export PYTHONDONTWRITEBYTECODE=1

entrypoint="${RUNNER_TOOLS_ENTRYPOINT:-}"
if [ -n "$entrypoint" ]; then
  [ -f "$entrypoint" ] || fail "consumer CLI entry point does not exist: $entrypoint"
  runtime_python "$environment_root/bin/python" "$entrypoint" "$@"
  exit $?
fi
if [ "$#" -eq 0 ]; then
  set -- runner validate
fi
if [ "$1" != "runner" ]; then
  fail "direct bootstrap requires 'runner' as its first argument; Clickwork root options are not accepted at this trust boundary"
fi
for argument in "$@"; do
  case "$argument" in
    --profile|--profile=*) fail "direct bootstrap owns the consumer profile; remove the --profile override" ;;
  esac
done
shift
runtime_python "$environment_root/bin/python" -I -c \
  'from runner_tools.cli import main; main()' \
  runner --profile "$project_root/runner-tools.yaml" "$@"

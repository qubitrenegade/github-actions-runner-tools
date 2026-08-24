#!/usr/bin/env bash
set -euo pipefail

readonly runner_distribution="/home/runner"
readonly runner_runtime_root="/runner-runtime"
readonly runner_runtime="${runner_runtime_root}/job"
readonly runner_state="/runner-data"
readonly runner_uid="1001"
readonly runner_gid="1001"
readonly trusted_tools="/usr/local/libexec/runner-tools"
readonly privilege_drop="${trusted_tools}/setpriv"

die() {
  echo "runner-tools: $*" >&2
  exit 1
}

require_env() {
  local name="$1"
  [ -n "${!name:-}" ] || die "missing required environment variable ${name}"
}

assert_state_file() {
  local path="$1"
  [ -f "$path" ] && [ ! -L "$path" ] || die "runner state file is missing or unsafe: $path"
  [ "$("${trusted_tools}/stat" -c '%u:%g:%a' "$path")" = "0:0:644" ] \
    || die "runner state file has unsafe ownership or mode: $path"
}

initialize_state_root() {
  "${trusted_tools}/mkdir" -p "$runner_state"
  "${trusted_tools}/chown" root:root "$runner_state"
  "${trusted_tools}/chmod" 0711 "$runner_state"
}

effective_process_id() {
  local field="$1"
  local key real effective saved filesystem
  while read -r key real effective saved filesystem; do
    if [ "$key" = "${field}:" ]; then
      printf '%s\n' "$effective"
      return 0
    fi
  done </proc/self/status
  die "cannot read ${field} from /proc/self/status"
}

assert_effective_identity() {
  local expected_uid="$1"
  local expected_gid="$2"
  [ "$(effective_process_id Uid)" = "$expected_uid" ] \
    || die "entrypoint effective UID is not ${expected_uid}"
  [ "$(effective_process_id Gid)" = "$expected_gid" ] \
    || die "entrypoint effective GID is not ${expected_gid}"
}

supplementary_group_ids() {
  local effective_gid key real effective saved filesystem group groups_line
  effective_gid="$(effective_process_id Gid)"
  while read -r key real effective saved filesystem; do
    if [ "$key" = "Groups:" ]; then
      groups_line="$real $effective $saved $filesystem"
      for group in $groups_line; do
        [ -n "$group" ] && [ "$group" != "$effective_gid" ] && printf '%s\n' "$group"
      done
      return 0
    fi
  done </proc/self/status
  die "cannot read supplementary groups from /proc/self/status"
}

assert_no_supplementary_groups() {
  local groups
  groups="$(supplementary_group_ids)"
  [ -z "$groups" ] || die "entrypoint has unexpected supplementary groups: $groups"
}

has_executable_on_path() {
  local resolved
  resolved="$(command -v "$1")" || return 1
  [ -f "$resolved" ] && [ -x "$resolved" ]
}

read_token() {
  IFS= read -r runner_token || [ -n "${runner_token:-}" ]
  [ -n "${runner_token:-}" ] || die "runner token on standard input is empty"
}

emit_identity() {
  local settings="$runner_state/.runner"
  [ -e "$settings" ] || die "runner identity is not configured"
  assert_state_file "$settings"
  local payload
  payload="$("${trusted_tools}/jq" -c '{
    agent_id: (.agentId // .AgentId),
    agent_name: (.agentName // .AgentName),
    repository_url: (.gitHubUrl // .GitHubUrl),
    work_directory: (.workFolder // .WorkFolder),
    automatic_updates_disabled: (.disableUpdate // .DisableUpdate)
  }' "$settings")"
  [ "$("${trusted_tools}/jq" -r '.agent_id // 0' <<<"$payload")" != "0" ] \
    || die "runner AgentId is missing"
  printf 'RUNNER_TOOLS_RESULT=%s\n' "$payload"
}

persist_configuration() {
  local configured_root="$1"
  local name temporary
  # The identity file is the completion marker. Publish credentials first so
  # an interruption never makes partial registration look complete.
  for name in .credentials .credentials_rsaparams .runner; do
    local source="$configured_root/$name"
    [ -f "$source" ] && [ ! -L "$source" ] \
      || die "runner configuration did not produce required state file $name"
    # The runtime is a one-user, capability-free container. Root-owned 0644
    # state is readable by that numeric job identity but remains immutable to
    # it; the enclosing Podman storage tree is host-user-private.
    temporary="$("${trusted_tools}/mktemp" \
      "${runner_state}/.runner-tools-${name#.}.XXXXXXXX")"
    "${trusted_tools}/install" -o root -g root -m 0644 \
      "$source" "$temporary"
    # The same-filesystem rename is the publication boundary. A crash can
    # leave an ignored temporary file, but never a truncated state marker.
    "${trusted_tools}/mv" -f -- "$temporary" "$runner_state/$name"
  done
}

configure_runner() {
  require_env GITHUB_REPOSITORY
  require_env RUNNER_NAME
  require_env RUNNER_LABELS
  require_env RUNNER_GROUP
  [ ! -e "$runner_state/.runner" ] || die "runner is already configured"
  read_token

  local configure_root
  configure_root="$(mktemp -d /tmp/runner-tools-configure.XXXXXXXX)"
  trap 'rm -rf -- "$configure_root"' EXIT
  cp -a "${runner_distribution}/." "$configure_root/"
  "${trusted_tools}/chown" -R "$runner_uid:$runner_gid" "$configure_root"
  (
    cd "$configure_root"
    ACTIONS_RUNNER_INPUT_TOKEN="$runner_token" "$privilege_drop" \
      --reuid="$runner_uid" --regid="$runner_gid" --clear-groups \
      ./bin/Runner.Listener configure \
      --unattended \
      --url "https://github.com/${GITHUB_REPOSITORY}" \
      --name "$RUNNER_NAME" \
      --labels "$RUNNER_LABELS" \
      --runnergroup "$RUNNER_GROUP" \
      --work "${RUNNER_WORK_DIRECTORY:-_work}" \
      --disableupdate
  )
  runner_token=""
  unset runner_token
  persist_configuration "$configure_root"
  "${trusted_tools}/install" -d -o "$runner_uid" -g "$runner_gid" -m 0700 \
    "$runner_state/${RUNNER_WORK_DIRECTORY:-_work}"
  rm -rf -- "$configure_root"
  trap - EXIT
  emit_identity
}

prepare_runtime() {
  local name
  local work_directory
  [ -d "$runner_runtime_root" ] && [ ! -L "$runner_runtime_root" ] \
    || die "runner runtime tmpfs is missing or unsafe"
  [ -w "$runner_runtime_root" ] || die "runner runtime tmpfs is not writable"
  [ ! -e "$runner_runtime" ] || die "private runner runtime already exists"
  "${trusted_tools}/mkdir" -m 0700 "$runner_runtime"
  [ "$("${trusted_tools}/stat" -c '%u:%g:%a' "$runner_runtime")" = \
    "${runner_uid}:${runner_gid}:700" ] \
    || die "private runner runtime has unsafe ownership or mode"
  "${trusted_tools}/cp" -a "${runner_distribution}/." "$runner_runtime/"
  for name in .runner .credentials .credentials_rsaparams; do
    assert_state_file "$runner_state/$name"
    "${trusted_tools}/install" -m 0400 \
      "$runner_state/$name" "$runner_runtime/$name"
  done
  work_directory="$("${trusted_tools}/jq" -r \
    '.workFolder // .WorkFolder // empty' "$runner_state/.runner")"
  [[ "$work_directory" =~ ^[A-Za-z0-9._-]+$ ]] \
    || die "runner work directory in persisted identity is unsafe"
  [ -d "$runner_state/$work_directory" ] && [ ! -L "$runner_state/$work_directory" ] \
    || die "runner work directory is missing or unsafe"
  "${trusted_tools}/mkdir" -p "$runner_runtime/_diag"
  "${trusted_tools}/chmod" 0700 "$runner_runtime/_diag"
  "${trusted_tools}/rm" -rf -- "$runner_runtime/$work_directory"
  "${trusted_tools}/ln" -s \
    "$runner_state/$work_directory" "$runner_runtime/$work_directory"
}

doctor_image() {
  local requested="${RUNNER_REQUIRED_CAPABILITIES:-}"
  local -a missing=()
  local -a unknown=()
  local -a supplementary_groups=()
  local capability
  local effective_uid effective_gid group
  effective_uid="$(effective_process_id Uid)"
  effective_gid="$(effective_process_id Gid)"
  while IFS= read -r group; do
    [ -n "$group" ] && supplementary_groups+=("$group")
  done < <(supplementary_group_ids)
  IFS=',' read -r -a capabilities <<<"$requested"
  for capability in "${capabilities[@]}"; do
    case "$capability" in
      "") ;;
      git)
        has_executable_on_path git && git --version >/dev/null 2>&1 \
          || missing+=("$capability")
        ;;
      python_3)
        has_executable_on_path python3 && python3 --version 2>&1 | grep -q '^Python 3\.' \
          || missing+=("$capability")
        ;;
      powershell_7)
        has_executable_on_path pwsh && pwsh -NoLogo -NoProfile -Command \
          'if ($PSVersionTable.PSVersion.Major -lt 7) { exit 1 }' \
          || missing+=("$capability")
        ;;
      github_actions_runner)
        [ -x "$runner_distribution/bin/Runner.Listener" ] || missing+=("$capability")
        ;;
      cmake|ninja)
        has_executable_on_path "$capability" \
          || missing+=("$capability")
        ;;
      dotnet_sdk)
        has_executable_on_path dotnet && dotnet --list-sdks | grep -q . \
          || missing+=("$capability")
        ;;
      java_runtime)
        has_executable_on_path java && java -version >/dev/null 2>&1 \
          || missing+=("$capability")
        ;;
      node_package_manager)
        has_executable_on_path node && has_executable_on_path npm \
          || missing+=("$capability")
        ;;
      rust_toolchain)
        has_executable_on_path rustc && has_executable_on_path cargo \
          || missing+=("$capability")
        ;;
      archive_inspector)
        has_executable_on_path peazip || has_executable_on_path 7z \
          || has_executable_on_path unzip || missing+=("$capability")
        ;;
      *) unknown+=("$capability") ;;
    esac
  done
  "${trusted_tools}/jq" -cn \
    --argjson effective_uid "$effective_uid" \
    --argjson effective_gid "$effective_gid" \
    --argjson supplementary_groups "$(printf '%s\n' "${supplementary_groups[@]:-}" | "${trusted_tools}/jq" -Rsc 'split("\n") | map(select(length > 0) | tonumber)')" \
    --argjson missing "$(printf '%s\n' "${missing[@]:-}" | "${trusted_tools}/jq" -Rsc 'split("\n") | map(select(length > 0))')" \
    --argjson unknown "$(printf '%s\n' "${unknown[@]:-}" | "${trusted_tools}/jq" -Rsc 'split("\n") | map(select(length > 0))')" \
    '{schema_version: 1, effective_uid: $effective_uid,
      effective_gid: $effective_gid, supplementary_groups: $supplementary_groups,
      missing: $missing, unknown: $unknown,
      automated_ready: (($missing | length) == 0 and ($unknown | length) == 0 and
        ($supplementary_groups | length) == 0)}'
}

if [ "${RUNNER_TOOLS_TEST_MODE:-}" = "1" ] && [ "${1:-}" = "verify-token-input" ]; then
  read_token
  [ "$runner_token" = "runner-tools-test-token" ] || die "test token input did not round-trip"
  printf 'runner-tools token input accepted\n'
  exit 0
fi

if [ "${RUNNER_TOOLS_TEST_MODE:-}" = "1" ] && \
  [ "${1:-}" = "verify-runtime-preparation" ]; then
  assert_effective_identity "$runner_uid" "$runner_gid"
  prepare_runtime
  [ -x "$runner_runtime/bin/Runner.Listener" ] \
    || die "prepared runtime lacks Runner.Listener"
  printf 'runner-tools runtime preparation accepted\n'
  exit 0
fi

case "${1:-run}" in
  configure)
    assert_effective_identity 0 0
    initialize_state_root
    configure_runner
    ;;
  inspect)
    assert_effective_identity 0 0
    initialize_state_root
    emit_identity
    ;;
  doctor)
    assert_effective_identity "$runner_uid" "$runner_gid"
    doctor_image
    ;;
  run)
    assert_effective_identity "$runner_uid" "$runner_gid"
    assert_no_supplementary_groups
    prepare_runtime
    cd "$runner_runtime"
    exec ./bin/Runner.Listener run
    ;;
  *)
    die "unknown entrypoint action '${1:-}'"
    ;;
esac

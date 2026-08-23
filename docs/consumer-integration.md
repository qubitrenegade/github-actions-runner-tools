# Consumer integration

## Files copied into a consumer

Start from [`examples/consumer`](../examples/consumer) and
[`examples/runner-tools.yaml`](../examples/runner-tools.yaml). A typical product
repository owns only:

```text
.runner-tools-version
runner-tools.yaml
.runner/platforms/linux/container/Containerfile
tools/projectctl
tools/projectctl.ps1
tools/projectctl.py
tools/commands/                 # profile-declared project extensions
```

Replace the all-zero example version with an immutable 40-character commit SHA.
Commit the pin. Do not commit `.runner-tools/`,
registration files, host tokens, or proprietary SDK content.

Set `project.host_id` once to a safe, human-readable identity for the physical
host or VM. Runner names derive from that value rather than the operating
system hostname, so renaming the machine cannot orphan the public lifecycle.
Changing `host_id` is an infrastructure replacement: remove runners with the
old profile before adopting the new value. Removal deliberately preserves
storage, so the replacement profile must also select unused storage identity:
new Linux `container_prefix` and `volume_prefix` values, and a new Windows
`runner_root` with its work directory and tool cache beneath that root. Do not
reuse the retired volume names or Windows root for the new host identity;
archive, migrate, or clean that retained data only through an explicit operator
procedure after proving that no runner still depends on it.

The shims first fetch and verify that exact commit in an isolated bare
repository, then execute only the bootstrap materialized from the verified Git
object. A canonical-path, OS-backed cross-process lock serializes bootstrap
work for one consumer. The bootstrap independently creates another isolated
bare repository with system and global Git configuration disabled, fetches and
verifies the pinned commit, materializes a fresh source archive, and builds a
private ephemeral virtual environment. No writable Git cache, worktree,
readiness marker, or prior virtual environment is trusted or executed. Runtime
and build dependencies install
from the checked-in, cross-platform runtime hash lock before the freshly
materialized source installs without dependency resolution. This is the
cross-platform equivalent of the old tiny Makefile that included a shared
sibling Makefile, while local Clickwork commands provide clean project-specific
extension points.

The fetch origin is fixed to this canonical GitHub repository. The
`RUNNER_TOOLS_ORIGIN` override accepts an absolute local repository only when
`RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN=1`; that path exists solely for isolated,
unelevated tests. Elevated Windows bootstrap always requires the canonical
origin and an explicit reviewed `RUNNER_TOOLS_VERIFIED_REF`; it rejects local
origin and version-file overrides.
Every bootstrap Git command also runs without inherited `GIT_*` configuration,
so URL rewrites and remote helpers cannot redirect the pinned fetch. The shim
passes its already verified commit directly to the second bootstrap stage;
that stage does not reread a mutable pin or inherited version-file override.

Both example shims export the absolute consumer profile path before bootstrap,
so `projectctl` resolves `runner-tools.yaml` from the repository root even when
the caller starts it from another working directory. Bootstrap installation
runs with a minimal package-install environment; the final operational CLI runs
with a separate curated environment that retains the bound profile, GitHub CLI
authentication/configuration, and local rootless Podman runtime settings. Remote
Podman services are rejected because their volume mountpoints do not identify
paths on the CLI host.

## Direct bootstrap

The convenience forms are suitable only for an unprivileged first run when the
commit has been inspected and pinned. The POSIX bootstrap refuses UID 0:

```sh
curl -fsSL \
  "https://raw.githubusercontent.com/qubitrenegade/github-actions-runner-tools/<PIN>/bootstrap/install.sh" \
  | RUNNER_TOOLS_PROJECT_ROOT="$PWD" sh -s -- runner validate
```

```powershell
$env:RUNNER_TOOLS_PROJECT_ROOT = (Get-Location).Path
iwr "https://raw.githubusercontent.com/qubitrenegade/github-actions-runner-tools/<PIN>/bootstrap/install.ps1" |
  iex
```

For an elevated provisioning context, do not pipe network content directly to
a shell and never execute `tools/projectctl.ps1` from a consumer checkout.
That checkout-owned shim refuses Administrator execution before it reads the
consumer pin or any other checkout file. Download the pinned `install.ps1`
release asset and its `SHA256SUMS` into a non-temporary operator-controlled
directory, verify the checksum, inspect the script, and start that verified
copy from an elevated PowerShell session. Bind both the consumer repository
and reviewed toolkit commit explicitly:

```powershell
$env:RUNNER_TOOLS_PROJECT_ROOT = "C:\src\consumer-repository"
$env:RUNNER_TOOLS_VERIFIED_REF = "<40-CHARACTER-PIN>"
Remove-Item Env:RUNNER_TOOLS_ENTRYPOINT -ErrorAction SilentlyContinue
& "C:\OperatorTools\runner-tools\install.ps1" runner status --platform windows
```

For a direct invocation, the verified bootstrap always inserts
`runner --profile <RUNNER_TOOLS_PROJECT_ROOT>\runner-tools.yaml` itself. It
rejects a command-line `--profile` override and does not trust an inherited
`RUNNER_TOOLS_PROFILE`, so the current directory and caller environment cannot
redirect elevated lifecycle work to another consumer profile. `runner` must be
the first argument at this direct-bootstrap trust boundary; Clickwork root
options such as `--yes`, `--env`, and `--dry-run` before `runner` are rejected.
Use the equivalent runner-subcommand option where one exists.
An argument-free `iwr | iex` invocation defaults to the read-only `runner
validate` command.

The bootstrap does not request elevation itself. Keep its verified file and
checksum outside every consumer checkout.

## Lifecycle

Always begin with read-only operations:

```console
./tools/projectctl runner validate
./tools/projectctl runner plan --platform linux
./tools/projectctl runner status --platform linux
./tools/projectctl runner doctor --platform linux
```

Then preview and apply:

```console
./tools/projectctl runner up --platform linux --dry-run
./tools/projectctl runner up --platform linux
./tools/projectctl runner restart --platform linux
./tools/projectctl runner down --platform linux --dry-run
```

Use `projectctl.ps1` only for unprivileged validation, planning, inspection,
and workflow-time commands. Windows status, install, restart, and remove use
the separately verified elevated bootstrap because they trust protected runner
state or manage a service. Interactive Doctor can inventory an unprivileged
host, but only an elevated verified-bootstrap invocation can attest protected
runner state; `doctor --current-runner-job` instead runs under the exact runner
service SID inside a workflow. An elevated bootstrap stages only under an
Administrators-and-SYSTEM protected directory in `ProgramData` and invokes only
the installed shared `runner-tools` command. It never loads the consumer
repository's `projectctl.py` or local extension modules with administrator
authority. Git, PowerShell 7, tar, `gh`, and the Python 3.11+
interpreter used by an elevated bootstrap must be machine-wide installations
under Windows or Program Files with administrator-protected ownership and
ACLs; per-user tool installations are intentionally rejected. Python and pip
run in isolated mode from protected staging with inherited Python and pip
configuration removed. A workflow running on the service must use `doctor
--current-runner-job` when it needs readiness evidence tied to that exact
service identity. That workflow must provide `gh` with a short-lived token
authorized to read the repository runner inventory; the check revalidates the
remote AgentId and does not fall back to caller-supplied environment variables.

Changing desired labels or the Windows tool-cache path is an in-place Install
reconciliation. Changing the pinned Windows runner artifact is deliberately an
explicit Remove/Install replacement. Lowering a Linux runner count causes a
successful Install to remove surplus owned registrations and containers while
retaining detached volumes for explicit operator cleanup; preview and inspect
status first. Linux resource prefixes are immutable infrastructure identity:
remove using the prior profile before changing either prefix. A disabled Linux
or Windows provider still
accepts status and remove so decommissioning remains possible.

## Repository-specific commands

The profile's `extensions.local_commands` object declares one repository-local
directory and the exact enabled command names. Each top-level Python file there
exports a Click command named `cli`. Strict Clickwork discovery must produce
exactly the declared set. Missing, undeclared, broken, or duplicate local
commands fail startup, and a local name that collides case-insensitively with an
installed shared command is rejected rather than shadowing it. This lets a
consumer expose commands such as `prepare-game-sdk` without forking the reusable
lifecycle implementation while keeping the effective command surface visible in
the profile and `runner plan` output. These repository-specific commands are an
unprivileged surface; the separately verified elevated Windows bootstrap exposes
only the shared `runner` command.

The Linux consumer build first creates one immutable canonical archive and
intentionally excludes `.git` and `.runner-tools` directories at any depth.
The same archive bytes drive both the build-input digest and Podman's standard
input. The configured Containerfile must be a regular file reached without a
symbolic-link path component so profile validation and the canonical archive
select the same build file. Keep required build inputs in ordinary committed
project paths; do not make a Containerfile depend on repository metadata or
toolkit runtime state.

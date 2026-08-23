# Architecture

## Provider matrix

| Platform | Mode | Delivery | Status |
| --- | --- | --- | --- |
| Linux | Podman container | One repository-scoped runner per named container and volume | Prototype |
| Windows | Bare metal | One isolated runner distribution and Windows service per repository | Prototype |
| macOS | Bare metal on Apple hardware | One isolated launchd-backed runner per repository | Required for v1; contract only |
| Linux | Bare metal | Separate provider, not an alias for containers | Stretch |
| Windows | Container | Separate provider with Windows-container constraints | Stretch |

The directory and package layout is platform-first. A provider exists only at
`platforms/<platform>/<mode>/` and
`runner_tools.providers.<platform>.<mode>` when that pairing has a real
contract. There is no generic container abstraction that implies macOS can run
in a Linux container.

## Configuration boundary

`runner-tools.yaml` is the only human-edited runner profile. It is parsed as
YAML 1.2 with duplicate-key rejection, validated against the checked-in
Draft 2020-12 JSON Schema, then subjected to semantic path and label checks.
Unknown fields fail closed.

Repository-local Clickwork commands are part of that same contract. The profile
declares the relative command directory and exact enabled names. Production
discovery is strict, the discovered set must equal the declaration, and local
commands may not collide with installed shared commands.

Derived GitHub runner names use the profile's immutable `project.host_id`, not
the machine's mutable hostname, and are capped at GitHub's 64-character limit. Names
that would exceed it retain a readable prefix and receive a deterministic
SHA-256 suffix, so separate inputs remain stable without relying on server-side
or Windows service-name truncation.

The current repository-scoped providers accept only GitHub's `Default` runner
group. Linux selects the configured `linux/amd64` or `linux/arm64` Podman
platform and verifies the matching remote system label. The pinned Windows v1
artifact is x64-only, so Windows arm64 profiles fail validation.

YAML was chosen for the consumer profile because it matches the surrounding
GitHub workflow ecosystem and is comfortable to edit. JSON Schema supplies the
machine-readable strictness that YAML alone does not provide. Internal output
and ownership evidence remain canonical JSON.

## Ownership and identity

Local names are selectors, not authority. Mutating lifecycle operations require
all applicable evidence:

1. exact toolkit namespace, consumer repository, instance, platform, provider,
   resource-kind, and runner-name labels;
2. the root-owned registration state in the persistent runner volume or the
   exact service marker owned by that identity; and
3. the immutable GitHub Actions runner `AgentId` read from the local runner
   registration and matched to GitHub's inventory.

Foreign ownership evidence stops the operation before mutation. Desired-state
hashes are deliberately separate: Linux install recreates an immutably owned
container when its Linux profile or exact consumer build input changes, while
remove remains authorized by stable ownership, local AgentId, volume binding,
and captured container ID. The providers never use replacement registration.
Runner automatic updates are disabled so a reviewed, pinned executable does
not change underneath its service definition.

Windows creates staging and runner roots only beneath an exact protected
administrative parent. Every existing ancestor is reparse-checked and must not
grant delete or delete-child authority to an untrusted SID. The immediate
parent must match the dedicated Administrators/SYSTEM/Network Service ACL
exactly, including Network Service's traversal and ACL-inspection rights; an
existing administrator-only directory is rejected rather than adopted. Any
ownership marker in an ancestor rejects a runner nested beneath another
runner's protected namespace. Elevated diagnostics route every executable
candidate through the same owner, ACL, and reparse-point validation immediately
before execution.

Linux install, restart, and remove acquire POSIX locks for every actual Podman
container, volume, and configured image name plus the GitHub repository/runner
name. A process-wide Podman lifecycle lock also serializes connection aliases
that may resolve to the same daemon. Worktrees that address the same resources
therefore serialize. Container mutations use the inspected immutable 64-hex
Podman container ID. Podman volumes have no equivalent mutation-by-ID
interface, so the toolkit never deletes them. Removal records the volume's
stable inspection fingerprint, rejects attachments other than the exact owned
container ID, removes that container, revalidates the volume and attachment
set, and clears only exact root-owned registration files through an open,
validated mountpoint descriptor. Detached volumes and work data remain for
explicit operator cleanup.

Stable ownership and desired routing state are separate. Each remote runner
has a deterministic toolkit ownership label that survives ordinary custom-label
changes. Install can therefore reconcile routing labels by retained `AgentId`
without losing authority. Remote authorization also requires GitHub's Linux OS
identity, read-only provenance for system labels, and custom provenance for
toolkit ownership and recovery-attempt labels. Linux volumes retain the stable
host identity plus runner and container coordinates, allowing install, status,
and remove to discover surplus owned runners after `count` changes without
adopting state from a replacement `host_id`. A count reduction builds
the desired images successfully before it decommissions the surplus. Disabled
providers still permit read-only status and explicit removal, and do not
require the retired consumer Containerfile to remain present.
Linux resource prefixes are immutable infrastructure identity; an operator must
remove with the prior profile before changing either prefix. Architecture is
desired state: changing it explicitly decommissions the retained AgentId and
registers the new architecture in the same owned volume after identity-bound
registration-state retirement.

The Linux consumer tree is converted once into a canonical tar context through
directory descriptors and no-follow opens. Its normalized archive ownership
and timestamps, complete permission bits, exact file bytes, and explicit
symlink targets are recorded while `.git` and `.runner-tools` trees are
excluded. Every configured Containerfile ancestor must be an archived
directory. The provider hashes those exact immutable
archive bytes once and streams the same archive to Podman, so image tags,
labels, and build content cannot disagree during a concurrent checkout edit.
Every built or reused helper, intermediate, and runtime image is resolved to a
validated immutable image ID. Those IDs, rather than mutable tags, are passed
through later `FROM`, configure, create, and doctor boundaries. Runtime
containers record the selected image ID and are rejected if Podman reports a
different image. The helper build also verifies architecture-specific sizes and
SHA-256 values for the pinned Linux `Runner.Listener` and `Runner.Worker`
entry points before publishing an image.

## Secrets

Registration tokens are requested only when needed. The Linux provider streams
the token directly to a one-shot toolkit-owned helper container over standard
input. It never creates a persistent Podman secret and never gives the token to
the consumer image. The helper supplies the value through the runner's
supported `ACTIONS_RUNNER_INPUT_TOKEN` child-process input; the runner masks it
and removes it from its environment during argument parsing. Windows uses the
same child-only input through `ProcessStartInfo`, with child diagnostics
captured away from the JSON bridge. Neither provider places a token in process
arguments, service configuration, lifecycle markers, or persistent storage.

The Linux provider requires local rootless Podman; lifecycle commands fail closed
before resource access when Podman reports either a rootful or remote service.
This is required because inspected volume mountpoints are host-local paths. The
provider rejects mountpoint aliases, requires a private user-owned storage
ancestor, and binds the directory device/inode across preflight and destructive
cleanup. The Linux volume contains container-root-owned, job-readable but
job-immutable registration files and the writable work tree. Registration uses
the captured immutable helper image ID.
Lifecycle inspection reads `.runner` directly through the validated Podman
mountpoint with owner, mode, type, no-follow, size, and before/after identity
checks; it does not execute a helper selected by a mutable image tag. The
consumer layer is rejected if it declares inherited `ONBUILD` instructions and
is then wrapped by a final toolkit-owned stage containing no build commands.
Runtime and Doctor are launched directly as numeric UID/GID 1001 with
every capability dropped and `no-new-privileges` enabled before any
consumer-provided loader or executable can run. The reviewed entrypoint and
runner distribution are restored for correctness; neither they nor consumer
filesystem content is ever a root execution boundary. The job identity must
have no supplementary groups; Doctor reports the group set and cannot attest
readiness when it is nonempty. Each container start copies the root-owned
runner distribution into a mode-0700 job directory that UID 1001 creates inside
a fresh sticky, `nosuid` tmpfs, so preparation needs no
writable executable in the image. A
workflow can modify that ephemeral runtime tree and its work tree as UID 1001,
but cannot gain container root or forge the root-owned persistent AgentId
evidence used for deletion. Each registration-state file is published through
a same-filesystem atomic rename, and `.runner` is published last as the
registration-completion marker; exact attempt-label or AgentId evidence makes
interrupted credential persistence recoverable.

Windows install, restart, and remove acquire normalized, case-folded global
mutexes for the runner root, Windows service name, and GitHub runner name in a
deterministic order. Operators in different sessions and plans that overlap on
only one resource therefore cannot race. Service ownership includes the exact
runner executable, the persisted non-administrator Network Service account SID,
and the deterministic per-runner Windows service SID. Runner-specific ACLs grant
authority to the service SID rather than the shared account SID, so sibling
repository services cannot read or poison each other's roots. Account or
service-SID drift is rejected before start, restart, readiness, or removal.
Fresh registration deliberately omits the upstream `--runasservice` option, so
the listener publishes local credentials and the remote AgentId without
creating or starting a schedulable service. Generated state is immediately
restricted to exact three-principal ACLs and validated before it is read. The
tool then initializes the manifest-pinned service executable, creates the exact
SCM service natively, configures recovery and delayed start, enables its unique
service SID, publishes a protected `.service` marker, and only then performs
the first start. No runner-tree ACE is ever granted to the shared Network
Service SID. Recovery revalidates the type, canonical path, ownership, exact
rights, and inheritance of generated state before every read and destructive
boundary. Status fails closed on protected-state substitution or ACL drift;
Install repairs ACL-only drift after plain-file and canonical-path validation
and reports that mutation. Missing or ACL-drifted writable roots are likewise
reconciled and reported. The administrative parent grants Network Service only traversal and
ACL/metadata inspection—not listing, data reads, or writes—so workflow-time
Doctor can audit the protected parent from the real service token. Removal lets the
tool stop and uninstall the exact service through native SCM operations and
delete the registration by immutable AgentId through GitHub's REST API; it
never executes retained runner code. Workflow-time readiness checks
revalidate the remote AgentId and require the current process ancestry to
include the manifest-pinned Runner.Worker executable and exact Windows service
process, even when `github_actions_runner` is omitted from the consumer's
requested capability list. The stable bootstrap marker retains the installed
artifact and complete file manifest under a protected ACL, so a pin change
requires an explicit Remove/Install transition while removal remains possible
without trusting the prior binary.
After removal, Install applies the new verified distribution as an idempotent
overlay and publishes the new ownership marker only after every managed file is
in place and protected. Fresh distributions are protected in staging before
their atomic directory move. An interrupted publication is therefore safely
retried while work, cache, environment, and unrelated root data remain intact.
The checkout-owned Windows shim refuses Administrator execution before reading
checkout data. Elevated work starts only from a separately downloaded,
checksum-verified bootstrap in an operator-controlled directory. That bootstrap
accepts executable dependencies only from administrator-protected Windows or
Program Files paths, binds the native provider to that same verified PowerShell
executable, and runs isolated Python from protected staging. Its explicit
verified commit is the immutable input to the bootstrap's fetch.
Service-writable work, cache, and diagnostic paths are rejected if they overlap
any manifest-derived protected distribution scope. Lifecycle-attempt markers
bind to the retained installed artifact, so a desired-pin change cannot strand
an interrupted configure or remove operation.
Install reconciles owned label changes and runner-local tool-cache environment
changes by immutable identity. Desired and successfully applied environment
generations are recorded separately, so a crash between `.env` publication and
service restart remains visible and retryable.

Steamworks and other proprietary SDKs are consumer-owned host inputs with no
ancestor-or-descendant overlap with repository, work, runner, or cache trees.
The toolkit may verify their declared presence but must not download, publish,
cache, or archive them.

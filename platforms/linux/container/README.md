# Linux container provider

The prototype Linux provider runs one repository-scoped GitHub Actions runner
per Podman container. Consumer profiles explicitly own image, container, and
volume prefixes. Consumer-specific packages belong in a platform-specific
Containerfile layered on the pinned base image.

The provider supports local rootless Podman only and rejects rootful or remote
services before lifecycle resource access. This keeps container-root ownership
mapped to the invoking host user rather than host root and ensures inspected
volume mountpoints identify paths on the CLI host.

Mutating commands serialize every actual Podman/GitHub resource name they can
touch, independent of the calling worktree, plus a global lifecycle lock that
cannot be bypassed by naming the same Podman connection differently.
Containers are created, inspected, started, restarted, and removed by captured
immutable Podman ID. Podman exposes no identity-bound named-volume deletion, so
the provider never deletes volumes. It rejects attachments other than the exact
owned container, removes that container, revalidates the volume fingerprint and
empty attachment set, then clears only the three root-owned runner-registration
files through an already-open validated mountpoint handle. Work data and the
detached volume remain for explicit operator cleanup.

Volumes retain stable repository, instance, host, runner, and container coordinates.
Runner names derive from the configured `project.host_id`, never the mutable
operating-system hostname.
This lets a later profile discover surplus owned runners after a count change,
report them in status, and decommission their registration and container during
install or remove, while a replacement `host_id` cannot adopt or retire the old
host's state. Resource prefixes are immutable infrastructure identity; remove
with the prior profile before changing either prefix.
Setting the provider to disabled preserves status/removal capability without
requiring the old consumer Containerfile.

The consumer build context is one canonical tar snapshot traversed through
directory descriptors and no-follow opens. Its normalized headers include
complete permission bits, entry type, symlink target, and exact file bytes;
every configured Containerfile ancestor must be an archived directory. The
toolkit hashes those archive bytes once, uses that value for
the intermediate tag and final labels, and streams the same archive to Podman.
Every `.git` and `.runner-tools` tree is excluded from the snapshot. Ordinary
consumer edits safely recreate owned runtime containers on the next install;
they never prevent removal.

Configured output image names are fully qualified and explicitly tagged,
but names remain selectors rather than execution authority. Builds capture
Podman's immutable image IDs and pass those IDs through consumer `FROM`, final
hardening, configure, container-create, and doctor operations. Container
inspection must match the recorded runtime image ID. The helper build verifies
architecture-specific sizes and SHA-256 values for the pinned listener and
worker entry points. Consumer images with inherited `ONBUILD` instructions are
rejected before the final hardening build. That stage contains no `RUN`
instruction: it restores reviewed runtime files through image copies, selects
numeric UID/GID 1001, and is created with every capability dropped plus
`no-new-privileges`. Consumer-controlled loaders, setuid files, account
changes, and `PATH` content therefore execute—if at all—only after the
container is irreversibly nonprivileged. Doctor uses the
same exact runtime restrictions, audits that job identity, and rejects
supplementary groups. Normal runner startup copies the root-owned distribution
into a private mode-0700 directory
inside a fresh sticky, `nosuid` tmpfs; the image's reviewed executables remain
immutable throughout job execution.

Configuration persists credentials before publishing `.runner` as its local
completion marker. If publication is interrupted, recovery binds a partial
remote registration to the volume's unique attempt label or retained AgentId,
retires that exact registration, clears only the validated registration files,
and safely retries without a stored token.

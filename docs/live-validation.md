# Live validation

Unit tests use boundary fakes and PowerShell test seams; they do not prove that
a real service, container runtime, graphics session, or Steam client works.
Record live smoke evidence before declaring a provider release-ready.

## Linux container

On a disposable repository and Podman host:

1. validate and print the complete plan;
2. build the pinned helper image, consumer input layer, and final hardened
   runtime image; the helper build must execute both the Node 20 and Node 24
   probes rather than trusting tag metadata (CI performs this real immutable
   image build for Linux x64);
3. install a runner with a one-time token;
4. confirm the runtime container metadata contains no token, the persistent
   state files are root-owned and job-immutable, and the job account has no
   capabilities or passwordless sudo;
5. use a consumer layer that redefines `runner`, replaces `setpriv` on `PATH`,
   configures a loader preload, and installs a setuid-root probe; prove runtime
   and Doctor still run as numeric UID/GID 1001 without supplementary groups,
   cannot gain root, and reject the root-only tool;
6. interrupt registration-state publication at each file boundary and prove
   the exact attempt-owned remote is retired and registration succeeds on retry;
7. run a workflow selected by all expected labels;
8. restart and re-run the workflow;
9. retag each configured image name after inspection and prove configure,
   create, and doctor still use the captured immutable IDs;
10. reduce the configured count and prove only the surplus owned runner is
   removed after the desired build succeeds;
11. disable the provider, remove it, and prove the retired consumer
   Containerfile is not required;
12. attach a foreign container to an owned test volume and prove removal fails
   closed without deleting either attachment or volume;
13. remove the runner and prove the exact GitHub `AgentId` and container are
   gone, the detached owned volume remains, and only its registration files
   were cleared while work data was preserved; and
14. prove unrelated Podman resources and GitHub runners remain untouched.

## Windows bare metal

Use a repository-scoped root such as `C:\actions-runners\factory-game`, never
another project's installation. Record:

- plan and doctor JSON;
- exact archive and executable SHA-256 checks;
- installed Windows service name, account, executable path, and work path;
- a fresh installation proving registration remains offline, the exact native
  service is created stopped, recovery and delayed-start behavior are applied,
  and the unique service SID is enabled before the first service start, with no
  Network Service ACE on any runner-tree path;
- a real service-token probe proving the unique service SID can read the
  immutable distribution and environment, write only `_work`, `_tool`, and
  `_diag`, and inspect the administrative parent ACL used by Doctor;
- a workflow executing under that service;
- an all-green current-job readiness result only when process ancestry reaches
  the pinned worker and exact service, including when the profile omits the
  runner capability from its requested list;
- an in-place label and tool-cache-path reconciliation followed by a workflow;
- an explicit Remove/Install transition across a runner artifact pin change,
  with removal performed by exact native SCM and immutable-AgentId REST calls,
  never by retained runner code;
- a deliberate `.env` publication interruption proving Status reports the
  unapplied generation and the next Install reloads it;
- deliberate protected-state ACL drift and reparse substitutions proving Status
  fails closed, followed by exact ACL-only repair with truthful change evidence;
- missing and ACL-drifted `_work`, `_tool`, and `_diag` roots proving Install
  repairs them and reports `writable_directories_changed`;
- a destination-junction injection proving an artifact overlay performs no
  outside write; and
- a restart followed by a second workflow;
- interactive 1920×1080 graphics and Steam checks performed in the signed-in
  desktop session, not falsely attested by a background service; and
- removal by immutable GitHub `AgentId` with unrelated services preserved.

Performance measurements must not run concurrently with another heavy runner
workload on the same host.

## macOS v1

Validate on real supported Apple hardware. The v1 provider must isolate its
runner root, work directory, tool cache, launchd label, keychain exposure, and
GitHub `AgentId`; survive restart; run a selected workflow; and remove only its
owned registration. Linux containers do not substitute for this evidence.

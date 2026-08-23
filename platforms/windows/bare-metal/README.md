# Windows bare-metal provider

The prototype Windows provider installs one isolated repository-scoped runner
distribution and Windows service. Each project owns a distinct installation,
work, and tool-cache tree.

The stable bootstrap marker records the repository, runner name, Network
Service account SID, unique `NT SERVICE\<service-name>` identity SID, and
complete installed artifact manifest. If the toolkit's desired
runner pin changes, Install requires an explicit Remove followed by Install;
Remove never executes retained runner code: it validates the exact service and
immutable GitHub `AgentId`, then uses native SCM and REST deletion. The runner
root, ownership marker, and every manifest-listed distribution path have
protected ACLs that give only that runner's unique service identity
read/execute access but no write authority; only `_work`, `_tool`, and `_diag`
are writable by that identity. A different repository runner that also runs
under Network Service does not carry this service SID and cannot mutate those
trees. Install registers through the pinned listener without
`--runasservice`, protects and validates every generated state file before
reading it, then creates the exact SCM service itself. Recovery behavior,
delayed start, and the unique service SID are configured while the service is
still stopped; the protected `.service` marker is published before the first
start. The shared Network Service SID never receives access to a runner tree.
The runner root's immediate parent must exactly match the protected
administrative-namespace ACL that grants Network Service only traversal and
ACL/metadata inspection for workflow-time Doctor. Administrator-only parents
and paths nested beneath another runner marker are rejected. Every ancestor is
checked for reparse points and untrusted delete authority before staging or
trusting an installed distribution. Mutable
routing-label changes and tool-cache path changes are reconciled in place by
the retained GitHub `AgentId`. Writable roots are rejected if they overlap a
manifest-derived protected distribution scope. An `.env` change restarts the
exact owned service so the new cache path is effective. A separately published applied-generation
marker makes an interrupted update visible and retryable, and Status reports
both file and applied state. Status rejects reparse substitution or ACL drift
in any protected credential, configuration, environment, attempt, or applied-
generation file. Install repairs exact ACL drift and reports
`configuration_protection_changed`; it also recreates or repairs `_work`,
`_tool`, and `_diag` and reports `writable_directories_changed`. Status reports
exact delayed-start and failure-recovery policy drift; Install repairs that
policy and reports `service_configuration_changed`. Install always reports
`service_started` and counts every material repair as `changed`. After removal, distribution replacement is
an idempotent verified overlay: managed files are copied from the newly pinned
archive only after every destination ancestor passes a reparse-point preflight;
the next distribution is ACL-protected before the ownership marker is published
last. Fresh distributions are protected in staging before their atomic move.
Lifecycle-attempt markers bind to the retained installed artifact, so pin
changes cannot strand interrupted recovery. Work, cache, environment, and
unrelated root data are preserved.

`Doctor -CurrentRunnerJob` always treats the exact GitHub runner binding and
service-process lineage as mandatory, even if the profile did not list
`github_actions_runner` as a requested capability. Interactive Doctor output is
diagnostic and never claims automated service readiness.

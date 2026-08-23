# Security policy

Please report vulnerabilities privately through GitHub's security-advisory
interface rather than a public issue.

Runner hosts execute repository workflows with access to persistent machines.
Treat every profile, workflow, container layer, external SDK path, token, and
administrator boundary as security-sensitive. The project does not accept
designs that persist GitHub registration tokens, expose secrets through command
arguments when a safer boundary exists, or run pull-request-controlled code as
an administrator.

The consumer bootstrap accepts only the canonical public repository as a
network origin and scrubs inherited Git configuration before fetching an exact
commit. A consumer-checkout PowerShell shim must never be an elevation boundary
and refuses Administrator execution before reading checkout data. Elevated
Windows operations start only from a separately downloaded, checksum-verified
bootstrap kept in an operator-controlled directory. Its payloads are created
with protected ACLs before download or extraction, and it never loads consumer
Python or local extension modules. Elevated bootstrap also requires the
canonical toolkit origin plus an explicit reviewed commit SHA and rejects all
local-origin and version-file test overrides. External tools must resolve to
administrator-protected Windows or Program Files installations; per-user PATH
entries are not an execution boundary. POSIX bootstrap is unprivileged-only.

Only supported releases receive security fixes. Until the first release, the
default branch is the supported development line.

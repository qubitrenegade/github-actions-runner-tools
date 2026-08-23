# GitHub Actions runner tools

Reusable, project-configurable tooling for self-hosted GitHub Actions runners.

The supported prototype topology is deliberately small:

- Linux runners in local rootless Podman containers; and
- Windows runners installed as isolated services on existing bare-metal hosts.

The v1 architecture also reserves a first-class macOS bare-metal provider.
Linux bare metal and Windows containers are future extensions, not implied
prototype support.

Consumer repositories describe their runners in a strict
`runner-tools.yaml`. The toolkit owns runner lifecycle and collision safety;
the consumer owns repository labels, a stable host ID, explicit instance and
resource prefixes, capability requirements, and project-specific container
layers. Repository-local CLI extensions are also explicit profile data: the
profile declares their directory and exact enabled command names.

## Why not Make?

The command surface is built on
[Clickwork](https://github.com/qubitrenegade/clickwork), which provides the
shared-command plus local-extension model that a recursively included Makefile
was previously approximating. Native POSIX and PowerShell bootstrap shims cover
the first-run case before the Python CLI is available.

## Repository layout

```text
platforms/
  linux/container/       # prototype provider
  windows/bare-metal/    # prototype provider
  macos/bare-metal/      # v1 provider contract
schemas/
  runner-tools.schema.json
src/runner_tools/
examples/
bootstrap/
```

Provider directories are platform-first. An unsupported pairing does not get a
placeholder implementation merely to make the tree symmetrical.

## Configuration

Copy [`examples/runner-tools.yaml`](examples/runner-tools.yaml) to the root of
a consumer repository. Profiles use YAML 1.2, reject duplicate keys and unknown
fields, and are validated against the versioned JSON Schema before any mutation.
Local command discovery is strict: missing, undeclared, broken, duplicate, or
installed-command-colliding extensions fail startup instead of shadowing a
shared command.

Repository-specific dependency policy has three layers:

1. `provision`: explicit operator action for privileged or machine-wide tools;
2. `prepare`: pinned, non-admin project toolchains and persistent caches; and
3. workflow steps: cheap, job-local dependencies.

CI workflows must never invoke privileged host provisioning. Proprietary SDKs
are external host inputs and must not be committed, cached, or uploaded as
workflow artifacts.

## Consumer workflow

A consumer pins one exact 40-character commit SHA in
`.runner-tools-version`. The example [`projectctl`](examples/consumer/tools/projectctl)
and [`projectctl.ps1`](examples/consumer/tools/projectctl.ps1) shims fetch and
verify the exact commit in a new isolated bare repository before materializing
its bootstrap. The verified bootstrap then independently materializes a fresh
source archive and creates a private ephemeral Python environment for every
invocation. System, global, and previously cached Git configuration are never
consulted, and the fetch origin is fixed to this canonical repository except
for an explicit local-only test override. The checkout-owned PowerShell shim
refuses Administrator execution. Elevated Windows operations begin only from a
separately downloaded and checksum-verified bootstrap in an operator-controlled
directory; its payloads use administrator-protected staging and never load
consumer Python or local extension commands. Elevated tool dependencies must be
machine-wide, administrator-protected installations; POSIX bootstrap refuses
root. The consumer's
`projectctl.py` combines the installed shared `runner` command with any local
commands in `tools/commands/`.

```console
./tools/projectctl runner validate
./tools/projectctl runner plan --platform linux
./tools/projectctl runner up --platform linux --dry-run
```

See [consumer integration](docs/consumer-integration.md), [dependency layers](docs/dependencies.md),
and [architecture](docs/architecture.md) before enrolling a real host.

## Status

Initial implementation is tracked in
[#1](https://github.com/qubitrenegade/github-actions-runner-tools/issues/1).

## License

[MIT](LICENSE)

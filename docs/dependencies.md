# Dependency layers

Runner prerequisites belong to one of three deliberately different layers.

## 1. Host provisioning

Machine-wide or privileged software is installed by an operator outside a
pull-request job. Provisioning must be an explicit, separately reviewed action;
the normal runner service account does not receive administrator rights.

For the current Windows game-development host, the intended baseline is:

1. Git and PowerShell 7;
2. the pinned GitHub Actions runner;
3. Visual Studio 2022 Build Tools with MSVC x64 and a Windows SDK;
4. CMake and Ninja;
5. Python 3.11 or newer;
6. .NET SDK availability;
7. a Java runtime;
8. Node.js and a package manager;
9. the Rust toolchain;
10. PeaZip as the preferred archive inspector (7-Zip is not required);
11. current graphics drivers and a 1920×1080 interactive desktop;
12. Steam for manual interactive tests; and
13. the Steamworks SDK in an operator-managed path outside every repository.

The toolkit's `doctor` command audits declared capabilities. It does not
silently install them.

## 2. Project preparation

Large, pinned, non-administrator toolchains that should survive between jobs
belong in the repository-scoped tool cache. Consumer-owned preparation scripts
must be idempotent, validate downloaded artifacts, and be invoked by a trusted
workflow or operator. They must not mutate another project's runner tree.

The initial toolkit defines this boundary but does not invent a universal
package manager. Consumer repositories may add a local Clickwork command under
`tools/commands/` when project-specific preparation needs a stable interface.

## 3. Job-local dependencies

Cheap dependencies belong in ordinary workflow steps and should use the
language ecosystem's lockfile. This is the default answer for most
repository-specific Windows packages. It keeps the reusable host image small
and makes the dependency visible in the workflow that consumes it.

Linux system packages needed by every job belong in the consumer Containerfile
layer. A project Containerfile receives the pinned toolkit image through
`ARG RUNNER_TOOLS_BASE_IMAGE`; it must not copy credentials or proprietary SDKs
into the image. The toolkit then wraps that layer with its hardened runtime
stage. Linux jobs do not receive passwordless sudo; packages that need root
must be installed while building the consumer layer.

The toolkit repository maintains separate fully hashed runtime and development
locks. CI installs `requirements/dev.txt`, installs the local project with
`--no-deps`, and builds packages with `--no-isolation`, so optional dependency
ranges and build-backend ranges cannot resolve differently on a later run.
Clickwork is consumed from its public v1.0.0 GitHub release wheel through a
SHA-256-bearing direct reference because that release is not published on
PyPI. CI performs an exact local-origin clean bootstrap under a disposable,
genuine Windows standard-user token and independently installs and executes
both the built wheel and source archive, including their packaged schemas and
platform-provider assets. The separate Windows service-SID probe retains its
required Administrator context without weakening the checkout-shim boundary.

No workflow triggered by untrusted pull-request content may provision a
reusable host or invoke the checkout-owned consumer shim as Administrator. The
isolated Windows service-SID probe may create only its disposable service and
ACL fixture on a GitHub-hosted ephemeral runner.

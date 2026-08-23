# Contributor instructions

## Scope

This repository manages reusable GitHub Actions self-hosted runner tooling.
Consumer repositories own their project profiles and project-specific build
layers. Never embed credentials, proprietary SDKs, or consumer source code.

## Workflow

1. Start from an issue.
2. Create an issue branch and isolated worktree before editing.
3. Use tests for behavior changes.
4. Run the complete local gate.
5. Commit without agent/co-author/signoff trailers or agent signatures.
6. Run a clean, read-only, fresh-context full-diff review before every push.
7. Open a PR and iterate with Balanced Copilot review until useful feedback
   converges or the latest exact-head review has no comments.
8. Do not merge without explicit authorization.

## Safety invariants

- Never replace a runner, service, container, volume, or directory based only
  on a mutable name.
- Bind destructive operations to immutable remote identity plus exact local
  ownership evidence.
- Do not persist GitHub registration/removal tokens.
- Validate configuration and all collision conditions before mutation.
- Never run consumer-controlled privileged provisioning from a pull-request
  workflow.
- Pin downloaded runner artifacts and executable entry points by size and
  SHA-256; disable automatic runner updates.
- Resolve filesystem aliases before enforcing isolation boundaries.
- Preserve unrelated consumer files and environment settings.

## Code

- Python 3.11 or newer, fully typed public functions.
- Use strict YAML 1.2 parsing and JSON Schema validation.
- Provider code is platform-first under `platforms/<os>/<mode>/` and
  `src/runner_tools/providers/<os>/<mode>.py`.
- Prefer small explicit implementations over speculative cross-provider
  abstractions.

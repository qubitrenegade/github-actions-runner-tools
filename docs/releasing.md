# Releasing

1. Require green CI, a clean fresh-context full-diff review, converged Balanced
   Copilot feedback, and explicit merge/release authorization.
2. Replace development version metadata, update user-facing documentation, and
   regenerate both runtime and development hash locks on supported Python
   versions when dependencies change. For direct release URLs, verify that
   every accepted lock hash equals the digest embedded in the reviewed URL;
   remove any stale alternative hashes emitted by lock tooling. Test
   installation from built wheel and source distributions.
3. Build release artifacts from a clean exact commit.
4. Publish the source archive, wheel, native bootstrap scripts, and a
   `SHA256SUMS` file together.
5. Create the release tag and verify that consumer shims work on Linux and
   Windows when pinned to the release commit's full SHA. Tags are navigation,
   not executable trust pins.
6. Record live provider evidence described in [live validation](live-validation.md).

Commits use the maintainer's normal identity without agent, co-author, signoff,
generated-by, or automated co-signing trailers. Release checksums establish
artifact integrity independently of commit-message attribution.

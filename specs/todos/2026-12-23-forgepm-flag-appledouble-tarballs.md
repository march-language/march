# `[P3]` forgepm: flag or reject tarballs that carry AppleDouble `._*` entries

forge no longer extracts or hashes AppleDouble `._*` entries, and `forge publish` no longer packs
them (`specs/progress/2026-12-23-forge-tree-hash-appledouble.md`). Tarballs already in the
registry still have them: depot 0.9.0 and silo 0.1.0/0.1.1 hold 128 between them
(ForgePM/forgepm#107, #108). They are harmless to a current forge. An older forge on Linux still
extracts them and computes the per-platform hash.

This is work in the forgepm repository, not here:

- Reject, or warn about, an upload whose tarball lists a `._*` entry. A client older than the fix
  on macOS still produces them.
- Decide what to do with the published ones. A tarball cannot be repacked in place: its `checksum`
  is the sha256 of its bytes and lockfiles record it. Options are to leave them (current forge is
  correct with them) or to publish clean patch versions.
- If forgepm shows a tree hash or file list for a release, compute it without the `._*` entries,
  as forge does (`Resolver_cas_package.is_appledouble`).

Not checked here: `forge audit release` (`forge/lib/cmd_audit_release.ml`) extracts release
archives with its own `tar` call and diffs them; on Linux it will still show `._*` files in a
diff of an old release. Give it the same exclude if that turns out to be noise.

# `[P1]` forge's dependency tree hash differed between macOS and Linux (2026-12-23)

Found in ForgePM/forgepm#107 and #108. A registry tarball published from macOS carries an
AppleDouble `._NAME` entry next to each file that has extended attributes (depot 0.9.0 and silo
0.1.0/0.1.1 have 128 between them). bsdtar on macOS folds those back into the files' metadata, so
they are never files there. GNU tar on Linux extracted them as regular files. forge's tree hash
(`forge/lib/resolver_cas_package.ml`) covers every file's path and contents, so the same tarball
hashed differently:

| package | Linux, as extracted | macOS |
|---|---|---|
| depot 0.9.0 | `sha256:42ba353c…` | `sha256:dce770ad…` |
| silo 0.1.0 | `sha256:9b483e70…` | `sha256:de2a4299…` |

A `forge.lock` written on one platform did not verify on the other, and `forge deps` rewrote it
per platform.

## Fix

The macOS value is now the value everywhere. Lockfiles written on macOS keep verifying.

- **Hash.** `Resolver_cas_package.collect_files` skips every `._*` name
  (`is_appledouble`). A cache an older forge filled on Linux still has the files on disk; it
  now hashes to the macOS value without a re-fetch.
- **Extract.** `Offline_deps.extract` (the one registry extract: `forge deps`, the offline
  restore, the online re-fetch, `forge outdated`) passes `--exclude='._*'`, so the files are not
  written. GNU tar 1.35 and bsdtar 3.7.2 both accept the form and match it at the start of any
  path component (`a._b` is kept); the test runs every tar it finds.
- **Compile.** `._x.march` never reached the compiler: `Resolver.collect_lib_files` skips all
  dotfiles. forge's own `find_march_files` now skips `._*` too. So a file the hash ignores is
  also a file nothing compiles.
- **Publish.** The registry client runs `env COPYFILE_DISABLE=1 tar czf … --exclude=._*`.
  `COPYFILE_DISABLE=1` is what stops macOS tar writing the entries; the exclude drops a `._*`
  that is a real file. A new client action, `FORGE_ACTION=pack`, builds the tarball without
  uploading, so a test can look at it. **The macOS behaviour was not observed** (no macOS
  machine): the test checks the variable and the argument reach `tar`, and that real `._*`
  files are left out on Linux.

## A lockfile written on Linux by an older forge

It records the hash with the `._*` files counted, and no longer verifies. Builds do not rewrite
lockfiles, so the build stops with a message that says what happened and what to run:

> forge.lock records the hash an older forge computed on Linux, which counted the macOS
> AppleDouble `._*` files in the published tarball. … Nothing was tampered with: run
> `forge deps` (online) to rewrite forge.lock with the new hash, and commit it.

forge recognises the case by recomputing the old hash (`hash_directory ~appledouble:true`) from
the cached tree, or from a fresh extract of the cached tarball that keeps the files
(`Offline_deps.appledouble_lock_note`). It works online and with `--offline`. On macOS the old
hash cannot be recomputed (bsdtar never writes the files), so there the general "does not match
forge.lock … run `forge deps`" message is shown. `forge deps` re-extracts and records the new
hash, as it always has.

The registry's tarball `checksum` is not affected: it is the sha256 of the tarball bytes
(`Tarball_cache.sha256_file`), and the lockfile's `checksum` field keeps its value.

## Tests

- `forge/test/test_cas_package.ml`: a tree with `._*` files hashes like the tree without; only a
  `._` prefix counts; the legacy hash differs.
- `forge/test/test_offline.ml` group `appledouble`: a tarball with AppleDouble entries extracts
  and hashes like a clean one (tar, bsdtar and gtar where present); a macOS lock verifies against
  an old Linux cache and a binary `lib/._gadget.march` is not compiled; an old Linux lock gives
  the message above, online and offline, and the lockfile is left alone.
- `forge/test/test_registry_fetch.ml` group `publish tarball`.

Each new test fails with the skip and the exclude turned off.

On macOS the `appledouble` fixtures cannot be plain `._x` files packed by name: bsdtar reads an
`._x` entry that precedes `x` as x's metadata and hands it to copyfile(3), which rejects a
hand-made blob (`Failed to restore metadata: File exists`, exit 1; seen in CI on the first push).
There the fixture sets an extended attribute on each file and lets tar write real AppleDouble
entries. The publish test passes on macOS as is.

Follow-up for the registry side: `specs/todos/2026-12-23-forgepm-flag-appledouble-tarballs.md`.

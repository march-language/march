# forge in March: what a build hands the compiler

The first third of `forge/lib/cmd_build.ml` is ported to
`forge/march/build_paths.march` (`ForgeBuildPaths`), with an MD5 in
`forge/march/md5.march` (`ForgeMd5`). No command runs it yet: `forge build`,
`check`, `run` and `test` are still OCaml. Every one of them starts here, so
this goes first.

## What is ported

| OCaml (`Cmd_build`) | March |
|---|---|
| `is_test_file`, `find_march_files`, `collect_lib_dirs` | the same names |
| `dep_to_lib_paths`, `dep_lib_root`, `installed_dep_root` | the same names |
| `collect_transitive_deps` (level by level, nearest wins) | the same name; also returns the manifests it read |
| `build_scope`, `lib_paths` | the same names |
| `nested_grant_lines`, `dep_grants_text` | `dep_grants_text` (an `Err` where OCaml raises `Grant_error`) |
| `dep_grants_file`, `dep_grants_env`, `dep_grants_file_of_env` | the same names |
| `lib_path_env`, `Toolchain.path_prefix` | `lib_path_env`, `path_prefix` |
| `Digest.to_hex (Digest.string s)` | `ForgeMd5.hex(s)` |

The March functions take what OCaml reads from the process: `$HOME`
(`world.home`), the toolchain directory, the working directory.

## Differences

- **Knowing a directory.** A walk stops at a directory already on its own
  path. OCaml compares device and inode (`March_fswalk`); March has no such
  call, so the port compares real paths (`File.real_path`). They agree
  unless one directory has two names that are not links.
- **The temporary grants file** is named with the process id, not a random
  name.
- **Warnings.** OCaml prints a manifest's unknown-key warnings when it loads
  it. The March functions print nothing and return the path and warnings of
  each manifest they read (`FbLoaded`), for the command to print.

## A bug found in OCaml forge

`find_march_files` and `collect_lib_dirs` called `Sys.is_directory` on every
entry, and that raises for a link whose target is gone. One dangling link
under `lib/` ended `forge build` with an uncaught `Sys_error`. The March port
passed such a link over, and the comparison showed the difference. The OCaml
code now does the same (`is_dir`).

## What the test compares

`forge/test/test_forge_march.ml`, in the transcript: 20 projects on disk and
one directory with none, a dev and a release build of each. Per build: the
library path, the dependencies level by level, the grants text or the reason
for refusing (against the build's own path and against the other build's),
the shell prefix with the contents of the grants file it names, and the
prefix without grants. Per project, the `.march` files under lib/. Also 13
texts through MD5 against `Digest`, 12 names through `is_test_file`, and 9
prefixes through `dep_grants_file_of_env`.

The test also requires content: paths that follow a link into another
library, no path that goes round a loop, grants files written, grants
refused, grants refused for a root off the path, nested grants, prefixes
with and without a toolchain, and with a `[refine]` limit.

## Filed

- A function named with a keyword (`within`) gives the bare parse error:
  added to `specs/todos/2026-12-25-keyword-as-record-field-bare-parse-error.md`.

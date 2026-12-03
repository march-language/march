# Directory walks stop at symbolic-link cycles (2026-12-03)

## Symptom

`march --check` (and compile) hung forever when a directory on the module
search path (`MARCH_LIB_PATH`, a forge project's `lib/`) held two symbolic
links back to itself (`sub -> .`, `again -> .`). Found while landing the
path-scope symlink fixes (PR #1396): that PR's test fixture first put such
links in the test's cwd, and a leftover cyclic directory in `$TMPDIR` then made
every `--check` of a file there hang.

## Cause

`March_resolver.Resolver.collect_lib_files` descends into every entry
`Sys.is_directory` accepts, which follows links. A link back to a directory on
the current path is a cycle. With one such link the walk stopped when the path
got too long (macOS: `ELOOP` after 32 levels, swallowed as an unreadable
entry). With two in one directory it doubled at every level, about 2^32 paths,
and never returned. forge's walks (`Cmd_build.find_march_files`,
`collect_lib_dirs`, `Cmd_test.find_test_files`, `find_helper_files`) had the
same descent without the error tolerance, so `forge build` / `forge test` died
on the uncaught `Sys_error ... Too many levels of symbolic links` instead.

## Fix

New library `lib/fswalk` (`March_fswalk.Fswalk`): an `ancestry` of the
(device, inode) of each directory on the walk's path, and `enter` that refuses
a directory already on it. Every recursive directory walk in the compiler,
forge and the LSP threads it:

- compiler: `Resolver.collect_lib_files`; `bin/main.ml` `march_files_in`
  (the `march fmt DIR` walk, a hand copy of `collect_lib_files`, now IS it, in
  the same sorted order) and `find_all_under`; `Refactor.discover_march_files`;
  `lib/ctxesc/scan_templates.ml` `walk`
- forge: `Cmd_build.find_march_files`, `collect_lib_dirs`, `lib_dir_sources`,
  `find_files_with_ext`; `Cmd_test.find_test_files`, `find_helper_files`,
  `project_sources`; `Cmd_lint` / `Cmd_format.collect_march_files`;
  `Cmd_fix.march_files_under`; `Cmd_audit.march_files_under`;
  `Cmd_search.collect_dirs`; `Topology.find_march_files`;
  `Archive_store.walk_dirs`; `Resolver_api_surface.march_files_under`;
  `Resolver_cas_package.collect_files`
- LSP: `Workspace.walk_dir` (bounded by depth and file count before, so it
  ended, but listed a file once per path through the links: 64k entries for
  one file under two self-links, until the 5000-file cap cut the index short)

A link to a directory off the current path is still entered, so the set of
files any walk finds is unchanged except for the ones it would have found
forever. A directory that cannot be stat'd (and js_of_ocaml, which has no
`Unix.stat`) is entered unrecorded, as before. The browser builds link neither
the resolver nor `march_refactor`, so they do not link `march_fswalk`.

Coordinated with the 0.9.0 release-blocker session before touching forge: its
`forge fix` agent edits other hunks of `cmd_fix.ml`, `bin/main.ml` and
`forge/test/test_build_check.ml`, none of the walk functions.

## Red step

The tests use `Unix.alarm 10` where a hang is possible, so a hang is a failure,
not a stuck suite.

- `test/test_compiler.ml` "collect_lib_files stops at symlink cycles" (the
  resolver and `Refactor.discover_march_files`): against origin/main's
  `resolver.ml`, and separately against origin/main's `refactor.ml`,
  `[failure] walk did not return in 10s`. Green after (each file once per
  acyclic path; `a/b_link -> ../b` still walked).
- `forge/test/test_build_check.ml` "directory walks stop at symlink cycles"
  (all fifteen forge walks): run with each of the eleven forge files reverted
  to origin/main ONE AT A TIME, every run fails. Most fail with
  `Sys_error(".../again/again/.../again: Too many levels of symbolic links")`,
  the tolerant ones with a cyclic path in the result. Green after.
- `lsp/test/test_lsp_features.ml` "workspace walk stops at symlink cycles":
  fails against origin/main's `workspace.ml` (the file listed thousands of
  times). Green after.
- CLI: a lib dir with `sub -> .` and `sub2 -> .`, `MARCH_LIB_PATH=<dir> march
  --check main.march`: killed after 30 s before; 3.5 s after (most of it the
  stdlib check).

No unit test: `scan_templates` (a developer-only report executable) and
`bin/main.ml` `find_all_under` (depth-bounded; not reachable as a unit). Both
use the same `enter` call as the tested walks.

## Cost

One `stat` per directory entered, plus a list scan over the path's depth.
Nothing on the per-file path.

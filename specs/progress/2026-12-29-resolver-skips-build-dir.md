# Library discovery does not enter a nested `_build`

`collect_lib_files` (`lib/resolver/resolver.ml`) lists every `.march` file under
a directory. It skipped dot entries but walked into `_build`. The other walkers
(`lsp/lib/workspace.ml`, `lib/refactor/refactor.ml`, forge's package archive)
already skipped it.

Two effects:

- A module that existed only under `_build`, such as the staged copy of a file
  that has been deleted, was found by `import` and compiled.
- The walk could be huge. `scripts/types-oracle.sh` makes one directory per
  fixture, each with symbolic links to `specs/`, `test/` and `stdlib/`, and
  `scripts/oracle-base.sh` puts them in `_build/oracle-check`. With 200 of them
  the walk lists about 557,800 files. A plain set of extra files under `_build`
  does not show it; the links do.

Measured with the LSP test "organize imports" and those 200 directories: 2,949 MB
before, 193 MB after. In a checkout with real oracle leftovers the whole LSP
suite was killed at 11.7 GB; it needs 0.9 GB in a clean one.

The rule is on entries, not on the directory the walk starts from: the staged
stdlib is `_build/default/stdlib`, and the test suites run inside `_build`.

`march_files_in` in `bin/main.ml` (`march fmt DIR`) uses the
same function, so it no longer reports or rewrites files under `_build`. forge's check-cache key
(`lib_dir_sources` in `forge/lib/cmd_build.ml`, and `forge/march/check.march`)
still hashes files under `_build`: an extra file there costs a cache miss, never
a stale hit.

Test: "collect_lib_files does not enter a nested _build" (`test/test_compiler.ml`).

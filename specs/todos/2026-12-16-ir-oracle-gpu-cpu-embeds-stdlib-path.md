# `[P3]` `scripts/oracle-base.sh ir` always reports `native_gpu_cpu` as changed (2026-12-16)

Found running `scripts/oracle-base.sh ir` on a branch that does not touch the GPU code: 568 of
569 programs identical, `native_gpu_cpu` different. The two `.ll` files differ in one string
constant and its length:

    c"-- TEST FAILURE -- <base export dir>/_build/default/bin/../../../stdlib/gpu.march\0A\0AThis `>=` comparison is false. [assert_failed] ...
    c"-- TEST FAILURE -- <this checkout>/_build/default/bin/../stdlib/gpu.march\0A\0AThis `>=` comparison is false. [assert_failed] ...

`stdlib/gpu.march` has an `assert` (line 34), and a compiled `assert` embeds its rendered
failure report, which starts with the source file's path as the compiler resolved it: the
stdlib path relative to the compiler executable. `oracle-base.sh` builds the base compiler in a
`git archive` export under `~/.cache/march-oracle-base/`, so the base and the checked tree
never agree on that path, and the hash differs on every run, whatever the branch changed.
Checked by building `origin/main` (`e591fe34`) in a second directory and diffing the two
`--emit-llvm` outputs of `test/native/gpu_cpu.march`: only that constant differs.

Options: print a stdlib file's path in an assert report relative to the stdlib root (also
better for a user reading the report, and keeps the IR independent of where the compiler is
installed, which `scripts/determinism-oracle.sh` cares about too); or have the ir oracle
normalise the stdlib root before hashing.

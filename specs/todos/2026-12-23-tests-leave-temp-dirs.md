# `[P3]` The OCaml test suites leave their temp directories behind

Many tests call `Filename.temp_dir` and never delete the result: `run_handle_fixture` in
`test/test_helpers.ml` and the grant, doctest and JIT cases in `test/test_eval.ml` and
`test/test_jit.ml` are examples. One part-finished run of the errors, eval, compiler, codegen and
refinement suites left 372 entries in `TMPDIR`.

It adds up on a machine that runs the suites often. One had 8,043 `/tmp/march_*` directories
taking 30 GB after about three days, and later builds failed for lack of space. Some directories
are large because the test uses one as a private `HOME`, so a compile cache lands in it.

Possible fix: one helper in `test/test_helpers.ml` that makes the directory and removes it when
the test passes (keep it on failure, for debugging), used by every suite. A cheaper step is for
`scripts/run-tests.sh` to set `TMPDIR` to a fresh directory and remove that when the run passes.

# `[P3]` `forge check` run from inside lib/ misses its own cache

With z3 on `PATH`, `march check` keeps its proof cache under the working
directory, `<cwd>/.march/cas/vc/`. `forge check` run from a directory under
`lib/` therefore leaves `.march/` there. The library path is `lib/` and every
directory under it (`Cmd_build.collect_lib_dirs`, which does not pass over
dot directories), so the next check has more directories on `MARCH_LIB_PATH`,
its cache key is different, and it runs the compiler again. Each run adds
directories (`vc/8c`, `vc/56`, ...), so the path keeps growing and the check
cache is of little use from there.

```
$ mkdir -p s/lib/sub && cd s
$ printf '[package]\nname = "s"\ntype = "lib"\n' > forge.toml
$ printf 'mod S do\n  fn one() : Int do 1 end\nend\n' > lib/s.march
$ printf 'mod Q do\n  fn one() : Int do 1 end\nend\n' > lib/sub/q.march
$ cd lib/sub && forge check && forge check
  10.75s
checked 2 file(s) in .../s/lib
  5.41s                              <- not a cache hit
checked 2 file(s) in .../s/lib
$ ls -a
.  ..  .march  q.march
$ ls ../../.forge/check-cache | wc -l
2
```

From the project root the second check is a hit (0.09s), because `.march/`
is then beside `lib/`, not under it. Without z3 nothing is written and the
second check is a hit from anywhere.

The OCaml code and the March port (`forge/march/build_paths.march`) behave
the same. Found when CI, which has z3, ran the compiler twice for the
"run from a subdirectory" tree of `forge/test/test_forge_march.ml`, where a
machine without z3 ran it once.

Ways to fix it: pass over dot directories in `collect_lib_dirs` (the
compiler's own walk of a library directory already skips dot entries), in
both implementations; or run the compiler from the project root.

## Fixed (2026-12-31)

`Cmd_build.collect_lib_dirs` and its port in `forge/march/build_paths.march` skip
directories whose name starts with a dot, as the compiler's own walk does.

Tests: a `.march/cas` directory in the symlink-cycle test of
`forge/test/test_build_check.ml`, and the tree "a dot directory under lib/" in
`forge/test/test_forge_march.ml`.

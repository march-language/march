# `[P3]` `march FILE` reads every `.march` file under the entry file's directory

The entry file's directory is a search path, so the compiler walks it recursively
(`collect_lib_files` in `lib/resolver/resolver.ml`). Two steps then read every file found,
whether or not the program names it:

- the source-level cache key (`walk_hash` in `bin/main.ml`) puts the text of all of them in one
  buffer before hashing it;
- `resolve_imports` parses them to learn which modules they declare.

For a file in a project that is the right set. For a scratch file in a directory that holds other
work, it is not. Measured on a three-line program with no imports (`march --check`):

| Directory | Time | Peak memory |
|---|---|---|
| empty, warm caches | 1.3 s | 320 MB |
| `/tmp` with about 12,000 `.march` files below it | 13 to 17 s | 1.25 GB |

This also makes tests fail. `test_refinecheck` writes its programs straight into the temp
directory. While other jobs kept copies of the source tree under `/tmp`, five of its compiler runs
grew to about 9 GB and the kernel killed them (`Received: 137` in `report-sites`,
`wrapper-contracts` and `builtin-contract`). With an empty `TMPDIR` the same groups pass in 2 to
10 s. The 9 GB itself was not reproduced afterwards, so the walk is the likely cause of it, not a
proven one.

Possible fixes:

- hash each file as it is read, instead of joining all the texts first;
- find the files that can declare a module the program names before parsing the rest;
- have `write_march_fixture` in `test/test_refinecheck.ml` make a private directory per program.

Until then, run the suite with `TMPDIR` set to an empty directory.

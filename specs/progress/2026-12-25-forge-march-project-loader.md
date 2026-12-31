# forge in March: the whole project loader

After the constraints and the lockfile
(`2026-12-25-forge-march-constraints-lockfile-toolchain.md`).
`forge/march/project.march` was "what `tree` and `licenses` need from a
forge.toml". It is now a port of all of `forge/lib/project.ml`.

## What changed

- `FpDep` is the OCaml `dep`: `FpRegistry(version)`, `FpGitTag(url, tag)`,
  `FpGitBranch(url, branch)`, `FpGitRev(url, rev)`, `FpPath(path)`. It was
  "a path, or installed".
- `FpProject` has every field: the project type, description, author, the two
  entry points, the `march` requirement, repository, homepage, `pin_main`;
  `deps`, `dev_deps`, `dev_only_deps`, `test_deps`, `archive_deps`,
  `patches`; archive tasks, preprocessors, `[ffi]` tables, `[ffi.rust]`
  crates, `js_deps`, `[hot-reload]` with its environments, the refine
  rlimit, `contracts_no_alloc`; and `dep_entries`, every dependency with its
  grant and the line of it.
- `grant_of` and `grant_conflict` (two declarations of one dependency with
  different grants).
- `entry`: the entry file, for a native or a JS build.
- `dep_coords` (the coordinate forge.lock gives each dependency) and
  `cache_dir` with coordinates and `strict_locked`: the lockfile's place
  first, then a flat install, then a lone version; offline only the first.
  `dep_dir` is `dep_dir_locked` with no lockfile, as `tree` and `licenses`
  use it.

No command changes: the four that read a project use the same fields as
before. This is the module the build commands need.

## Checks (`forge/test/test_forge_march.ml`)

- The project in the transcript is 17 lines where it was one, on 509
  manifests (12 new ones: every package key; ten forms of a dependency
  table; the four dependency sections, inline and dotted; grants, with a
  conflict between an inline and a dotted declaration and one between "no
  grant" and `[]`; patches, archive tasks, preprocessors, `js_deps`,
  `contracts`; `[[ffi]]` and `[[ffi.rust]]`; `[hot-reload]` with
  environments, alone and without).
- Each of the 197 lockfile texts also gives its coordinates.
- A cache and nine small projects are built on disk for the run: 96 lookups
  of a dependency's directory, and the entry file of each project twice.
- The transcript case requires, among others, at least 8 projects with a git
  dependency, 10 with a grant, 3 with a grant conflict, 8 with hot-reload,
  30 cache lookups that find a directory and 30 that find none.

36 deliberate breaks of the new code. 34 failed the test at once. One found
a gap: no lockfile named one package twice, so "the later entry wins" was
not tested; a lockfile was added and the break fails. One break was written
badly (it made "no grant" equal to `[]` in one direction only, and the
conflict is found from the other); written both ways, it fails.

## Filed

`specs/progress/2026-12-25-keyword-as-record-field-bare-parse-error.md`:
`strategy` is a keyword, and a record field of that name gives a parse error
that does not say so. The hot-reload fields are named `hr_...`.

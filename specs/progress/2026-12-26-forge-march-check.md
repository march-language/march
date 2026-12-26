# `forge check` runs in March

`forge check` is the first command of the build group to run in the March
program, `forge-march`. It is half moved: the dependency preflight stays in
OCaml, and everything after it is March (`forge/march/check.march`,
`ForgeCheck`, on top of `build_paths.march`).

## The split

| Step | Where |
|---|---|
| Load the project, find its files and entry, refuse an empty project | OCaml (`Cmd_check.prepare`), and again in March |
| Dependency preflight (`Cmd_build.deps_preflight`) | OCaml |
| Library path, grants file, shell prefix | March (`ForgeBuildPaths.lib_path_env`) |
| The compiler's identity, the cache key, the cache lookup | March |
| One `march check` over all files, stderr kept and shown | March |
| Count errors and warnings, store a passing result, summary line | March |

`forge/bin/main.ml` runs `Cmd_check.prepare` and then
`March_program.run_or ["check"]`. With no program, or
`FORGE_MARCH_BIN=off`, `Cmd_check.check` does everything as before.
`Cmd_check.check` is now `prepare` followed by the rest, with no change in
what it does.

## The same cache

The key is an MD5 over the same bytes in both (the files by path and digest,
the prefix, every source under each library directory, the grants file, the
compiler's identity, the library flag), so both name an entry the same and a
check passed by one is a hit for the other. A first version of this work
wrote its own MD5 in March; the compiler already has an `md5` builtin, and
that is what is used.

## Differences

- Whether stderr is a terminal: OCaml calls `Unix.isatty`; the program runs
  `test -t 2` in a child that shares its stderr. Only the not-a-terminal
  branch is compared by the test.
- The summary's time is rounded from whole milliseconds.
- Temporary names use the process id.

## What the test compares

`forge/test/test_forge_march.ml`, case 10 and more lines in the transcript;
see `forge/march/README.md`, "What the test covers".

## Found on the way

`ForgeMd5` (`forge/march/md5.march`), added one commit earlier, is removed:
the `md5` builtin does the same.

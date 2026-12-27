# `[P1]` What the stdlib lacks before forge's build commands can move to March

forge's commands are moving to March one by one (`forge/march/README.md`).
The ones done so far read and write files and run git or rm. The next group
(`check`, `build`, `run`, `test`, `compile`, `format`, `lint`, `interactive`)
runs the compiler and walks library directories, and for that the stdlib is
missing four things. None has a workaround that keeps the behaviour the same.
They are listed here in one place because they are one decision: three of
them touch the capability system, so how they are exposed is a design choice,
not a port.

## 1. Run a child that writes to the parent's stdout and stderr

OCaml forge runs `march` with `Sys.command`: the child inherits forge's
terminal. `Process.run` captures both streams and returns them when the child
has ended. For a compiler that means:

- nothing is shown until the build is over (a long build looks hung, a
  `forge run` server prints nothing at all);
- the child does not see a terminal, so diagnostics lose their colours and
  their width;
- the order in which the child wrote to the two streams is lost;
- a child that reads stdin (`forge interactive`, the REPL) cannot work.

`forge/march/run.march` (`ForgeRun.status`) uses the capturing form for git
and rm, where this does not show.

Wanted: `Process.run_inherit(command, args) : Result(Result(Int, String), CapError)`
(the exit status; `IO.Process`), all three streams inherited.

## 2. The real path of a file, or its identity

`Cmd_build.find_march_files` and `collect_lib_dirs` walk directories with
`March_fswalk.Fswalk.enter`, which stops at a directory already on the
current path (a link back to an ancestor) by comparing device and inode
(`Unix.stat`). `File.stat` gives size, kind and two times, no identity.
The grants code (`Cmd_build.within`, `real`) and `forge check`
(`Unix.realpath` to tell whether the entry file is already under lib/) need
the real path itself.

The runtime has `cap_realpath`, but it is internal to `Authority`
(`stdlib_only`), where it decides what a path scope admits.

Wanted: `File.real_path(path) : Result(Result(String, FileError), CapError)`
(`IO.FileRead`). The question for the owner: what should it return, or
refuse, for a path whose real location is outside the scope the caller was
granted? It answers "where does this link go", which a scoped reader may not
be meant to learn.

## 3. Read and make a symbolic link

Filed separately: `2026-12-25-no-readlink-in-stdlib.md`. forge keeps the
active toolchain as a link. Reading it is worked around with the `readlink`
program; making it (`forge toolchain use`) is not ported.

## 4. Write to stderr without a line break

Filed separately: `2026-12-24-io-no-stderr-write-without-newline.md`. This one
needs no builtin: `print_stderr` exists and is internal; an `IO.write_err`
next to `IO.write` is enough.

## Also needed, and can be written in March today

- MD5 as hex (`Digest.string` names the grants file,
  `.forge/dep-grants-<digest>`): a pure function, about 80 lines.

## What is ready on the forge side

The project loader with every field, the lockfile, constraints, the toolchain
pin and the cache lookup are ported and held equal to OCaml
(`forge/march/project.march`, `lockfile.march`, `constraint.march`,
`toolchain.march`). `Cmd_build.lib_paths` and `lib_path_env` are the next
port, and they stop at item 2.

## Done (2026-12-26)

All four exist: `Process.run_inherit`, `File.real_path`, `File.read_link` /
`File.symlink`, `IO.write_err`
(`specs/progress/2026-12-25-stdlib-run-inherit-links-real-path-write-err.md`).
On the question in section 2: under a path scope `File.real_path` is refused
wherever a read of the path is, so it never names a place outside the scope.

forge uses them: `ForgeRun.status` is `Process.run_inherit`, the toolchain
link is read with `File.read_link`, and the directory walks of
`forge/march/build_paths.march` know a directory by `File.real_path`. MD5,
which this file listed as a fifth need, was there all along: the `md5`
builtin.

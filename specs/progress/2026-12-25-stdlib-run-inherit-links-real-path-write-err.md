# Stdlib: a child with inherited output, symbolic links, real paths, raw stderr

Five functions the March side of forge needs before its build commands can
move (`forge/march/README.md`). Until now a March program could not run a
compiler and show its output as it came, could not tell where a link points
or resolve a path, and could not pass text to stderr unchanged.

## What was added

| Function | Builtin | Capability |
|---|---|---|
| `Process.run_inherit(command, args)` | `process_spawn_inherit` | `IO.Process` on the command |
| `File.symlink(target, path)` | `file_symlink` | `IO.FileWrite` on `path` |
| `File.read_link(path)` | `file_read_link` | `IO.FileRead` on `path` |
| `File.real_path(path)` | `file_real_path` | `IO.FileRead` on `path` |
| `IO.write_err(s)` | (`print_stderr`, which existed) | `IO.Console` on stderr |

- **`Process.run_inherit`**: the child gets this program's stdin, stdout and
  stderr. Its output appears as it is written, it can read the terminal, and
  it sees a terminal when the parent does. The result is the exit code, or
  128 + n for a child that signal n ended, the number a shell reports. The
  parent's buffered output is written out before the child starts, so the
  order on a pipe is the order of the program.
- **`File.symlink`** takes the target first, as `ln -s` does. The target is
  text: it is not opened and not checked.
- **`File.read_link`** gives the target as written. It never follows the
  link.
- **`File.real_path`** is `realpath(3)`.

## The capability rules, and why

All three file functions go the way every path builtin goes: the stdlib
wrapper asks `Authority.check`, and the compiled runtime resolves the path
again at the system call through the pin hook (`mfp_open`), so a link swapped
in between the two cannot take the operation out of a path scope.

The one new question was `File.real_path`: it answers "where does this path
really lead", and a scoped reader should not learn about places outside its
scope that way. It cannot. `Authority.check("IO.FileRead", path)` already
resolves links and refuses a path whose real location is outside the scope,
and the runtime's pin hook does the same at the call. So under a scope
`real_path` answers only when the answer is itself inside the scope; anything
else is refused exactly as a read of that path is. No new rule was needed.

The same holds for `File.read_link`: under a scope, a link that leads outside
cannot be read (the check is on where it leads). And a link made inside a
scope with `File.symlink` and a target outside is of no use to its maker:
reading through it is refused.

Checked by hand in both modes with `IO.FileRead` and `IO.FileWrite` scoped to
one directory: a link to a subdirectory resolves; a link out of the scope is
refused by `real_path` and `read_link`; a path through it is refused; a link
is made inside, refused outside and refused through an escaping directory; a
new link to `/etc` is made and a read through it is refused. The interpreter
and a compiled program print the same ten lines.

## Sites (the `compiler-builtin` checklist)

`typecheck_builtins.ml` (types and capabilities), `eval_builtins.ml`,
`runtime/march_runtime.c` and `.h`, `llvm_builtins.ml` (rows and preamble),
`defun.ml`, `borrow.ml`, `purity.ml`, `caps/cap_ops.ml` (which also makes the
raw names stdlib-only), `caps/path_ops.ml`, `caps/mock_target.ml`,
`caps/cap_symbols.ml`, `refinecheck/cap_infer.ml`; the pinned preamble in
`test/test_codegen.ml` and the list in `test/test_stdlib_only.ml`; a denial
lemma for each new entry point in `stdlib/denial_laws.march`.

`file_symlink` is the first path builtin whose path is not argument 0:
`Path_ops` says `(1, w)` and `Mock_target` says `Arg 1` for it. A first
version put the path first in the builtin and the target first in
`File.symlink`; the static scope check then took the target for the path
("this reads `x`, which is outside the scope"), because it applies the
builtin's argument index to the entry point's arguments.

No JS mapping: `--target js` rejects a program that uses them, as it does
`Process.run`.

## Tests

`test/stdlib/test_file.march` (4 tests: make, read back and resolve a link;
a link over something that exists and in a missing directory; `read_link` of
a directory and of nothing; a dangling link) and
`test/stdlib/test_process.march` (4 tests: the exit code; 128 + signal;
nothing is captured; a program that cannot run). Both files pass interpreted
and compiled.

The interpreter first reported a killed child as 121 where the compiled
program said 137: OCaml numbers the signals it knows itself. The interpreter
now converts the ones that have the same number on Linux and macOS.

## Closes

`specs/todos/2026-12-24-io-no-stderr-write-without-newline.md` (both halves:
the raw stderr write and the child that writes straight to the parent's
streams). forge's March code still uses its workarounds
(`forge/march/run.march`, the `readlink` program); moving it to these
functions is a separate change.

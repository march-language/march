# A nested module's path-scoped `needs IO.FileRead(...)` is not enforced at run time (2026-11-12)

Found in review of ocap phase 2b, Task 10. The path scope is checked only where a program
calls a file builtin DIRECTLY with a literal path (`path_arg_builtins` /
`literal_path_uses`, lib/typecheck/typecheck_caps.ml). The stdlib entry points user code
calls (`File.open`, `File.read`, `File.write`, `File.open_dir`, `Csv.read_all`, ...) pass the
path to the builtin as a variable, and `Authority.check` applies no scope at run time yet, so
neither a compile-time nor a run-time scope check reaches them:

```march
mod Scoped do
  needs IO.Console
  needs IO.FileRead("/srv/data")
  fn main(_c : Cap(IO.Console), _r : Cap(IO.FileRead)) : () do
    match Authority.must(File.read("/etc/hosts")) do
      Ok(s) -> Authority.ignore(println("read " ++ int_to_string(String.byte_size(s)) ++ " bytes"))
      Err(_) -> Authority.ignore(println("err"))
    end
  end
end
```

`march --check` exits 0, and running it prints `read 263 bytes`. Task 10 made the raw open
builtins (`file_open`, `csv_open`, `dir_open`, ...) stdlib-only, so the literal check no longer
fires on any user program for them; the path conveniences (`file_read`, ...) are still callable
directly until ocap phase 1's gate (`2026-11-10-ocap-p1-gate-raw-capability-builtins.md`) lands,
after which the literal check is dead for user code entirely.

What to do: check a literal path argument at the wrapper entry points (map each `File.*` /
`Csv.*` / `File.open_dir*` entry to its path argument, as `path_arg_builtins` does for the
builtins), and/or check the path against the module's scope in `Authority.check` at run time
(phase 4). Add the repro above as a reject fixture.

## Update (2026-11-17, ocap phase 4 Task 8)

The compile-time half is done: `path_arg_entries` (lib/typecheck/typecheck_caps.ml)
maps each path builtin's stdlib entry points (`File.read`, `File.open`,
`File.open_dir`, `Csv.read_all`, `Dir.list`, ...) to it, so the repro above is now
a `cap_scope_violation` at `"/etc/hosts"`. Still open here: whether the run-time
`Authority.check` judges the path against the module's scope, and the reject
fixture.

## Update (2026-11-22, re-checked on `40f901bab`)

What is left is one case. Closed since the last update:

- The reject fixture exists: `test/test_cap_mode_parity.ml` runs `path_scope` through
  `File.read` and expects `cap_scope_violation`.
- The entry module's scope is enforced at run time. The repro with a computed path
  (`"/etc/" ++ "hosts"`) passes `--check` and is refused when run:
  `IO.FileRead("/etc/hosts") refused by the launch grant (IO.Console, IO.FileRead("/srv/data"))`.

Still open: a scoped `needs` on a module that is not the entry module is not judged at run
time. A nested `Lib` with `needs IO.FileRead("/srv/data")` under an unscoped parent, called as
`Lib.rd("/etc/" ++ "hosts")`, passes `--check` and reads the file. The design (§4) says a
module's scoped `needs` is checked at run time where the target is computed;
`specs/lang/capabilities.md` documents the gap. The literal-path case in a nested module is
`2026-11-10-nested-path-scope-unchecked.md`.

## Done (2026-12-02): the module's own scope, judged at the call site

The remaining case: a scoped `needs` on a module that is not the entry module was never
judged at run time. Design §4 says a module's `needs` limits the module's own operations
(those it performs through the stdlib included), checked at run time where the target is
computed, and that a module line needs no frame. So it is a check at the call site, not a
frame: `lib/desugar/desugar_mod_scope.ml` rewrites, in a module whose own `needs` scopes a
filesystem capability with no unscoped declaration covering it, each call of a path entry
point (`March_caps.Path_ops.entries`, the table the literal check now shares) whose path
argument is not a literal into

```
do
  let $mp0 = <arg 0> ... (every argument, in order)
  match Authority.check_module("<Mod>", "<its needs>", "<kind>", $mp<i>) do
  Err($me) -> Err($me)
  Ok(_) -> File.read($mp0, ...)
  end
end
```

(one check per computed path argument; `File.copy` reads its source and writes its
destination). Every path entry point returns `Result(_, CapError)`, so a refusal is the
operation's own `Err`, `ByModNeeds("<Mod>")`. `Authority.check_module` parses the module's
needs text and runs `check_layers` on that one layer (in a native program both are the C
runtime's). Being a source rewrite before type checking, it is the same in the interpreter,
the JIT, compiled code and JS. Not rewritten: the module whose line IS the launch request
(the module declaring the entry `main` when `main` has no `needs` clause, or the top module
with no `main`), and every module with no scoped path declaration, which is left physically
unchanged.

Red on main: `Lib.rd("/etc/" ++ "hosts")` under a nested `needs IO.FileRead("/srv/data")`
read the file (interpreted and compiled: `read 263`). JS has no file builtins, so the hole
does not exist there (the fixture is in `js_unsupported`). Now:
`test/cap_conformance/mod_scope_computed_refused` (interpreter, JIT, compiled, REPL):

```
IO.FileRead("/etc/hosts") refused by module Lib's needs (...)
allowed (no such file)
IO.FileRead("/nonexistent-march-scope/../etc/hosts") refused by module Lib's needs (...)
...
```

**Red step, on `origin/main` 7bb13f328** (this branch's tests, main's compiler, runtime and
stdlib): `mod_scope_computed_refused` printed `read` / `allowed (no such file)` /
`allowed (no such file)` / `allowed` ... in the interpreter, JIT, compiled code and the
REPL: every computed path outside `Lib`'s scope was performed.

**Cost** (compiled `--opt 2`, macOS arm64, 200k computed-path `File.exists` calls in a
module scoped to `/tmp/`, best of 3): 1.4 µs before (unchecked: the hole) and 9.9 µs after;
the check is a C parse of the module's needs text plus the target's `lstat` walk (see
`2026-11-17-ocap-path-scope-realpath.md`). Only modules with a scoped path line and a
computed path pay it; every other module is left physically unchanged.

Not covered (documented in `specs/lang/capabilities.md`): a path reached through a function
written in another module or through a function value is that module's (or that value's)
operation, by §4's charging rule. Host scopes on a module line have no such gap: a computed
host there is already refused at compile time (`cap_host_unproven`), and computed names under a
module's name scope likewise.

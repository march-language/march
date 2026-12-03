# ocap: run-time path scopes are lexical (no realpath / O_NOFOLLOW)

Logged 2026-11-17 by ocap phase 4 (specs/plans/2026-11-15-ocap-p4-runtime-plan.md, decision 7).

A path scope (`needs IO.FileRead("/srv/")` on `main` or a function, or a `MARCH_GRANT` path)
is checked at run time by comparing whole segments lexically: a relative target is resolved
against the current directory, then `.` and `..` are folded (`stdlib/authority.march`
`normalize` / `path_within`, `runtime/march_authority.c`). A symlink inside `/srv/` that
points at `/etc/passwd` is therefore admitted by `IO.FileRead("/srv/")`, and a rename between
the check and the open (TOCTOU) is not seen.

What to do: resolve the target (`realpath` of its existing prefix) before matching, or open
with `O_NOFOLLOW` / `openat2(RESOLVE_BENEATH)` relative to the scope's directory where the
platform has it (see `specs/todos/2026-11-13-macos-dir-symlinks-refused.md` for how
`File.Dir` already does this). Keep the interpreter, JS and C policies identical
(`test/test_authority_differential.ml`).

## Done (2026-12-02): resolved, not lexical

Took the todo's first option, the target resolved before matching, in every runtime, and
split the race (a link swapped between the check and the open) into
`specs/todos/2026-12-02-ocap-path-scope-toctou.md`: closing it needs the check to hand the
open its scope (`openat2(RESOLVE_BENEATH)` / `O_NOFOLLOW_ANY`), a change to every `File.*`
wrapper and open builtin in three runtimes.

**Red step, on `origin/main` 111f583da.** `test/test_authority_differential.ml`
"symbolic links and .. are resolved before matching" builds, in each mode's cwd,
`scope/inside.txt`, `outside.txt`, `scope/esc -> ../outside.txt`, a dangling
`scope/dangling -> newfile`, `scope/sub -> .`, `scope/dirlink -> <cwd>`, a loop
`scope/loop1 <-> loop2` and `link_to_scope -> scope`, and checks `IO.FileRead` under a
frame scoped to `<cwd>/scope`. Main's verdicts (lexical), every runtime:
`ok ok ok ok ok ok ok ok refused ok` / `refused ok`: the link out (`esc`), the dangling link
(a write would create the file outside), `dirlink/outside.txt`, the loop and
`dirlink/../outside.txt` (lexically `scope/outside.txt`, really the cwd's parent) were all
admitted, and a scope written through a link admitted nothing under its target.

**Fix.** A path target (after resolving a relative one against the cwd) and each scope path
are canonicalised by one walk, `canon`, before the whole-segment comparison: from the root,
`.` dropped, `..` drops the last RESOLVED component, a symbolic link is replaced by its
target (an absolute one restarts at the root), and from the first component that does not
exist the rest is folded lexically; more than 40 links gives "" (refused).

- C policy (native, JIT): `canon` in `runtime/march_authority.c`, used by `arg_admits`
  (`Paths` / `PathsAt`).
- March policy (interpreter, JS): `Authority.arg_admits` calls the new builtin
  `cap_realpath` on the target and on each scope path (`real_paths`); its implementations
  are `march_cap_realpath` (C, the same `canon`), `Eval_builtins` (`Unix.lstat` /
  `Unix.readlink`) and `runtime/march_runtime.mjs` (`fs.lstatSync` / `readlinkSync`; with
  no filesystem the walk is lexical). The builtin is stdlib-only.
- The CapError's target stays the path as written.
- Compile-time literal checks, `subset` (a grant within a request) and the declaration
  checks stay lexical: they judge text, not a filesystem.

Verdicts after, every runtime (interpreter, JIT, compiled, JS): `ok refused refused ok
refused ok refused refused ok refused` / `ok refused`.

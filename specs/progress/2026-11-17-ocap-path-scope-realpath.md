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

**Red step, on `origin/main` 7bb13f328** (this branch's tests, main's compiler, runtime and
stdlib). `test/test_authority_differential.ml` "symbolic links and .. are resolved before
matching" builds, under each mode's cwd in `.fs` (the resolver walks the cwd and follows
directory links, so the loops must sit in a dot directory it skips; see Follow-up),
`scope/inside.txt`, `outside.txt`, `scope/esc -> outside.txt`, a dangling
`scope/dangling -> newfile`, `scope/sub -> .`, `scope/dirlink -> .fs`, a loop
`scope/loop1 <-> loop2` and `link_to_scope -> scope`, plus `in_rel -> .fs/scope/inside.txt`
in the cwd, and checks `IO.FileRead` under a frame scoped to `.fs/scope`. Main's verdicts
(lexical): `ok ok ok ok ok ok ok refused refused ok` / `refused refused`: the link out
(`esc`), the dangling link (a write would create the file outside), `dirlink/outside.txt`,
the loop and `dirlink/../outside.txt` (lexically `scope/outside.txt`, really outside) were
all admitted, and a relative link into the scope (`in_rel`) and a scope written through a
link admitted nothing under their targets.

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
refused ok refused ok ok refused` / `ok refused`.

**Cost** (compiled `--opt 2`, macOS arm64, 200k `File.exists("/tmp/…")` each, best of 3;
`/tmp` is itself a link to `/private/tmp`, so this target is a 4-component walk with one
link). Syscalls here are slow (`lstat` 1.9 µs, `readlink` 3 µs, the operation's own `stat`
4.3 µs, measured in C; `realpath(3)` is 15 µs, which is why the walk is our own):

| check | before | after |
|---|---|---|
| unscoped grant (fast path, no walk) | 1.3 µs | 1.4 µs (unchanged) |
| `MARCH_GRANT` scoped to `/tmp/` | 2.0 µs | 8.2 µs |

The added cost is the target's walk alone: the C policy remembers each scope path's
canonical form per thread (`canon_scope`, 16 entries; first measured without it at 30 µs, as
every check walked the scope too). A target is never remembered, since that would be a
time-of-check hole. Binary +17 KB (`canon`, `march_cap_realpath`, `check_module`'s parse).
The interpreter and JS walk the scope on every check (not cached; they agree with the C
policy unless a scope's own link is replaced while the program runs).

**Follow-up (not fixed here).** The resolver's `collect_lib_files`
(`lib/resolver/resolver.ml`) follows directory links with no cycle guard, so a `sub -> .`
link anywhere under a compiled file's directory hangs the compile (an earlier version of this
test left one in `$TMPDIR`, and every `--check` of a file there hung).

# ocap: a path scope's check and the operation are separate calls (TOCTOU) (2026-12-02)

> **2026-12-13: compiled code done** (native and `--jit`):
> `specs/progress/2026-12-13-ocap-path-scope-toctou-compiled.md`. Under a path scope each C path
> builtin re-checks the real path and reaches it by a walk from `/` that follows no symbolic link
> (`runtime/march_pin_walk.h`), not with `openat2`/`O_NOFOLLOW_ANY` as suggested below: the walk
> works on every platform and kernel, and the real path has no link in it, so refusing all of
> them refuses nothing admitted. **Still open: the interpreter (`lib/eval`) and `--target js`
> (`runtime/march_runtime.mjs`).** The interpreter can include `runtime/march_pin_walk.h` from
> its C stubs, as `eval_beneath_stubs.c` includes `march_file_beneath.c`; it needs the same
> two-mode rule (follow the last component for read/write/open/stat; act on the entry for
> delete/rename/rmdir/rm_rf). Pin it with a five-mode conformance case, or extend
> `test/test_path_scope_race.c`'s scenario to the interpreter.

Split from `specs/progress/2026-11-17-ocap-path-scope-realpath.md`, which made a run-time
path scope compare the paths the filesystem reaches (symbolic links in the existing part of
the target and of each scope resolved, `cap_realpath` / `canon` in
`runtime/march_authority.c`). That closes a link that is already in place. It does not
close a race: `Authority.check(kind, path)` resolves the path, and the stdlib wrapper then
opens it by name in a second system call, so a link created or swapped between the two
(by another process, or another green thread of the same program) is followed.

What to do: open beneath the scope's directory so the kernel refuses an escape, where the
platform can: `openat2(dirfd, rel, RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS)` on Linux 5.6+,
`O_NOFOLLOW_ANY` (macOS 11+) on a path already resolved by the check. This means the check
has to hand the open the scope it matched (or the resolved path), so the check and the open
stop being independent calls: the `File.*` wrappers and the raw open builtins change
together, in all three runtimes. `File.Dir` already opens beneath a held directory
(`specs/todos/2026-11-13-macos-dir-symlinks-refused.md`); reuse its machinery.

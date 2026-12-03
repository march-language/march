# ocap: a path scope's check and the operation are separate calls (TOCTOU) (2026-12-02)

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

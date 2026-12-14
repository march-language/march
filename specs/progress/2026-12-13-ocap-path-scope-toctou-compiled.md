# ocap: a path scope holds at the system call in compiled code (2026-12-13)

Phase 1 of `specs/todos/2026-12-02-ocap-path-scope-toctou.md` (which stays open for the
interpreter and `--target js`).

## The bug

`File.read(p)` under `needs IO.FileRead("/srv")` ran `Authority.check("IO.FileRead", p)`, which
resolves `p` through its symbolic links and admits it, and then the raw builtin `file_read(p)`,
which opened `p` by name in a second system call. A link swapped between the two (by another
process, or another green thread of the same program) was followed, so the open read outside
`/srv`. Every raw path builtin behind the `File`, `Dir`, `Csv` and `Seq` wrappers had the same
gap: `file_read`, `file_exists`, `dir_exists`, `file_stat`, `file_open`, `file_open_write`,
`dir_list`, `dir_open`, `dir_open_write`, `file_write`, `file_append`, `file_append_sync`,
`file_copy`, `dir_mkdir`, `dir_mkdir_p`, `file_delete`, `file_rename`, `dir_rmdir`, `dir_rm_rf`,
`csv_open`.

## The fix

The builtins ask the authority before touching the path (`march_auth_pin_hook`, installed by a
constructor in `runtime/march_authority.c`; `pin_path` there):

- **No layer in force limits the kind to paths** (no `needs` path scope, no grant or `restrict`
  with one), or a mock layer is in force: the builtin acts on the path as given, exactly as
  before. Unscoped programs change in nothing.
- **Otherwise** it gets the real path: absolute, normalised, with no link in it, re-checked
  against every layer in force. The builtin reaches its parent directory by a walk from `/` with
  `O_NOFOLLOW` on every component (`runtime/march_pin_walk.h`) and acts with `*at` calls and
  `O_NOFOLLOW` / `AT_SYMLINK_NOFOLLOW` on the last one. A link swapped in after the check makes
  the walk fail with `ELOOP`, reported as `PermissionDenied`; a re-check that no longer admits
  the real path is `PermissionDenied` too.

Two modes, because operations differ in what they act on:

- read, write, append, open, stat, exists, list, open_dir, copy, csv_open, mkdir_p follow the
  last component, as `open(2)` does: the real path is the target's.
- delete, rename (both ends), mkdir, rmdir and rm_rf act on the directory entry: the real path is
  the real directory plus the last component as written, so deleting a link removes the link,
  as it does unscoped. The entry must be inside the scope; that is stricter than
  `Authority.check`, which follows the last link (deleting `/outside/l`, a link to
  `/srv/x`, passed the check and is now refused).

`rm_rf` now reaches children through the directory's fd (`fstatat`/`unlinkat` relative to it)
instead of re-walking `path/child` strings, scoped or not; it never followed a link before and
still does not.

Why a walk and not `openat2(RESOLVE_BENEATH)` / `O_NOFOLLOW_ANY` as the todo suggested: the walk
is the same code on every platform and kernel, the real path has no link in it so refusing all
links refuses nothing admitted, and it needs no "which scope matched" plumbing through the
layers (a program can be under several path-scoped layers at once). Cost: one `openat` per path
component, only while a path scope is in force.

`march_pin_walk.h` is static functions in a header so `march_runtime.c` gains no link
dependency (eleven C harnesses link it alone); the interpreter's stubs can include it for
phase 2.

## Tests

- `test/test_path_scope_race.c` (dune `runtest`): installs the launch layer of a program needing
  `IO.FileRead`/`IO.FileWrite` on a scope written through a link, points `<scope>/l` inside,
  retargets it outside (the race, played deterministically), and calls the raw builtins through
  it (all but `file_append_sync` and `csv_open`, which share `file_append`'s and `file_read`'s
  open). Before the fix all 17 of its checks failed; after, none does. Controls: with no layer
  the link is still followed; under the scope a link that stays inside, a plain write,
  `mkdir_p` and a rename inside still work.
- End to end, compiled, `--jit` and interpreted, a program under a scope written through a link
  reads through an in-scope link, writes, appends, `mkdir_p`s, renames, deletes a link (the link
  goes, its target stays), lists and `rm_rf`s with identical output in all three modes.

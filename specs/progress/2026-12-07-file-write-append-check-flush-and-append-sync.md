# file_write / file_append report flush failures; durable `File.append_sync`

**Landed:** 2026-12-07

## Problem

`march_file_write` / `march_file_append` (`runtime/march_runtime.c`) were
`fopen` + `fwrite` + `fclose`, comparing only `fwrite`'s count. That count is
bytes *buffered*: a write the kernel refused at flush time (ENOSPC, EIO,
EFBIG) surfaced at `fclose`, whose result was ignored, so the builtin returned
`Ok` with the data gone. The interpreter (`lib/eval/eval_builtins.ml`) had the
same hole: `output_string` into an `out_channel`, closed with
`close_out_noerr`. Nothing ever fsynced, so there was no way to make an
append durable.

Found through forgepm's hash-chained security audit log (one JSON line per
event via `File.append`), whose publish/retire paths are meant to fail closed
when the audit line cannot be written.

## Fix

- **C runtime:** one helper, `march_file_put`, does `open(O_WRONLY|O_CREAT|
  O_CLOEXEC|mode)` + a `write(2)` loop (continues only after a short write or
  EINTR, so the whole payload normally goes in ONE write and `O_APPEND`
  writers cannot interleave within a line) + optional durability + a checked
  `close(2)`. Every failure maps errno through `mk_err_errno_file_rw`. close is
  not retried on EINTR (the fd is already gone on Linux/macOS).
- **Interpreter:** `file_put` mirrors it with `Unix.openfile` /
  `single_write_substring` / `Unix.fsync` / `Unix.close`, mapping through
  `file_error_of_unix`, which is the same table as `mk_err_errno_file_rw`, so
  both backends print the same `IoError("<path>: <reason>")`.
- **New builtin `file_append_sync`, stdlib `File.append_sync`** (same
  `IO.FileWrite` check): append, then force to stable storage before `Ok`.
  On Apple platforms `fcntl(F_FULLFSYNC)`, because plain fsync stops at the
  drive's volatile cache; falls back to fsync where the filesystem rejects it
  (SQLite's approach). The interpreter uses `Unix.fsync`.
  Wired through every builtin table: typecheck bindings + cap table,
  `Cap_ops`, `Cap_symbols`, `Path_ops`, `Cap_infer`, LSP's cap table,
  `llvm_builtins` (row + `PDeclare`), defun, borrow, purity, the codegen
  preamble golden and `test_stdlib_only`.
- **Purity:** `file_append` was missing from `impure_builtins`
  (`lib/tir/purity.ml`); added with `file_append_sync`.

## Why a separate variant

Measured on this Mac (APFS, 2000 open/append/close cycles of an 80-byte line):
no sync 29 us/append, `fsync` 50 us, `F_FULLFSYNC` 4.3 ms. On Linux ext4/xfs
fsync is typically milliseconds. Making plain `append` pay a device flush on
every call (log lines, test output) is a 100x slowdown for callers who don't
need durability, so durability is opt-in.

## Tests

- `test_compiled_file_write_errors_surface` (`test/test_stdlib_suite.ml`,
  Slow): one program calls `file_write`, `file_append`, `file_append_sync`;
  interpreted and compiled, (1) a normal run prints `ok` x3 and the bytes land
  in order, (2) under `ulimit -f 0` with SIGXFSZ ignored (EFBIG on any write
  to a regular file, a portable stand-in for a full disk) all three are
  `IoError(... File too large)`, (3) on Linux, against `/dev/full`, all three
  are `IoError(... No space left on device)`. Under the old stdio code case (2)
  returns `Ok`: `fwrite` reports 2 of 2 bytes, `fclose` returns -1, unchecked.
- `test/stdlib/test_file.march`: `File.append_sync` appends/creates, and a
  missing parent directory is `Err`.

## Parent-directory sync on create

When a durable call *creates* the file, the new directory entry lives in the
parent directory, so `march_file_put` syncs that too (after closing the file),
through `march_fsync_parent_dir` (same F_FULLFSYNC-then-fsync helper). To know
whether the call creates the file it opens with `O_CREAT|O_EXCL` first, then
the existing file on EEXIST; a file that vanished in between, or a dangling
symlink (which O_EXCL refuses), falls back to a plain `O_CREAT` open and syncs
the directory anyway. EINVAL/ENOTSUP from the directory sync (filesystems that
cannot sync a directory) are not errors. The interpreter mirrors it
(`fsync_parent_dir` in `lib/eval/eval_builtins.ml`; OCaml's Unix has no
ENOTSUP constructor, so on macOS only EINVAL/EOPNOTSUPP are tolerated there).
Plain `append`/`write` are unchanged: no syncs at all.

Verified on macOS by interposing `fcntl`/`fsync` (DYLD_INSERT_LIBRARIES) in a
compiled binary: appending to a new `sub/new2.log` issued F_FULLFSYNC on the
file and then on `sub`; appending to an existing file issued it on the file
only. Functional cases (new file, existing file, bare relative path, dangling
symlink, missing directory) agree between interpreter and compiled output;
`test/stdlib/test_file.march` covers creating a file in a fresh directory.

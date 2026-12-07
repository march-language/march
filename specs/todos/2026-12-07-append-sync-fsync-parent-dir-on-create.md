# `File.append_sync` should fsync the parent directory when it creates the file

**Logged:** 2026-12-07

`march_file_append_sync` (`runtime/march_runtime.c`, via `march_file_put`)
fsyncs the file's data before returning `Ok`, but when the call *creates* the
file, the new directory entry lives in the parent directory, which is not
synced. After a crash the file (and the line in it) can be missing even though
the call returned `Ok`. Only the first append to a new log is exposed.

Fix sketch: try `open(O_CREAT|O_EXCL)` first to learn whether the call created
the file; if it did, `open(dirname, O_RDONLY)` + fsync (F_FULLFSYNC on Apple)
after the data sync. Mirror in the interpreter's `file_put`
(`lib/eval/eval_builtins.ml`). Context:
`specs/progress/2026-12-07-file-write-append-check-flush-and-append-sync.md`.

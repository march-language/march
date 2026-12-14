`[P3]` No way to get a spawned child process's OS PID.

From a downstream report (v0.9.0 work): "There's no way to get a spawned
process's PID, so we use a shell wrapper." `Process.pid()` returns the current
process's PID. A `Process` from `Process.spawn_async` already stores the
child's PID as its handle's aux word (`handle_new(9, slot, pid)`, read back
by `with_live` via `handle_aux`), but nothing public returns it.

Done when: a `Process.os_pid(p)` (needs the handle's capability, like
`read_line`) returns `Ok(pid)` for a live process and `Err(Closed)` after
`wait_proc`, interpreted and compiled, with a test.

## Done 2026-12-13

`Process.os_pid(p) : Result(Int, ProcessError)` in stdlib/process.march: it
enters the handle like every other `Process` operation (`with_live`) and
returns the pid the `LiveProcess` carries. No new builtin; the same code
serves the interpreter and compiled programs. Test: `test/test_codegen.ml`
"Process.os_pid is the child's pid; read_line returns a 10000-byte line
whole" (the child's shell prints `$$`, which must equal `os_pid`; after
`wait_proc`, `Err(Closed)`).

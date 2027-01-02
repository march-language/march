# `--export`: a March program as a C library

2027-01-01. Needed by the March parser inside the compiler
(`specs/2026-12-31-march-parser-in-process.md`), which used a script that edited
emitted IR. User guide: `docs/ffi.md`, "Building a C library".

- `bin/c_exports.ml` checks the flag and the exported types and decides the symbols.
  Exported functions are roots for lazy lowering and for dead code removal.
- `lib/tir/llvm_shared.ml` (`c_library_entries`) emits one C entry per export in place of
  `main`. It adds a reference to an argument March takes over, from the borrow map, so the
  caller always keeps its own.
- `march_export_call` (`runtime/march_runtime.c`) runs the body and turns a panic into a
  message. Libraries get cleanup pads by default (`Unwind.library`): without them each
  caught panic leaked what its frames held (about 140 bytes in the test).
- The link keeps every other symbol private, so several libraries, and a host with its own
  March runtime, do not meet.

Test: `test/export_lib/` (a C host, release and dev builds: every type, ownership, 60000
rounds without growth, four threads, a fork, and each refusal).

Not done: preconditions on an exported function's parameters are not checked for C callers.
Lists, tuples, records and options do not cross. A call into an actor panics, as no
scheduler runs.

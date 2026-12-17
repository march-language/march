# `[P1]` `RingBuf.pop` / `get` / `peek_*` crash for Float, Option, Unit and some ADT elements (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass. Compiled only.

- `Float` elements: matching the popped value panics "no pattern of this `match` matched".
- `Option(Int)` elements: push `None`, pop, print: SIGSEGV at 0x8. Interpreted: `Some(None)`.
- `type Shape = Dot | Circle(Int)` elements: SIGSEGV at 0x8.

Int, Bool, String, List, tuple, record, Result and all-nullary types work.

Cause: the runtime (`ring_buf_pop`, `ring_buf_get` and the two peeks in `runtime/march_runtime.c`)
always returns the null-pointer Option encoding. For payloads that encoding cannot hold, compiled
code expects a boxed Option. `Vault` had the same bug and fixed it with `emit_vault_opt_reencode`
(`lib/tir/llvm_emit.ml`); the ring buffer functions return the Option inside an
`(Option(a), RingBuf(a))` pair and were not covered.

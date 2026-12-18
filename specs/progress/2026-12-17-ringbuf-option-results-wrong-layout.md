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

## Fixed (2026-12-17)

Confirmed before the change, from `--emit-llvm` of `test/native/ringbuf_elements.march`: a pushed
`None` (an `Option(Int)` element) and a pushed `Dot` (`Shape = Dot | Circle(Int)`) both reach
`ring_buf_push` as `inttoptr i64 0` and are stored as a null slot; `()` passed through a generic
`a` arrives as the tagged word 1. So the runtime's niche answer cannot tell `(None, rb)` (empty)
from `(Some(None), rb)` or `(Some(Dot), rb)`, and re-encoding it alone (Vault's
`emit_vault_opt_reencode`) would have turned every stored `None`/`Dot` into `None`.

The fix asks the runtime for presence. A new C function, `ring_buf_has(rb, i)`
(`runtime/march_runtime.c`), answers whether logical index `i` is occupied; pop and both peeks
hold an answer exactly when index 0 is. In `lib/tir/llvm_emit.ml`, a call of one of the four
readers whose `Option(a)` answer decodes as a boxed cell (`opt_boxed_at_call_site`, the predicate
Vault's re-encode already used, now shared) goes to `emit_ring_buf_read`: it calls `ring_buf_has`
before the reader, calls the reader, and builds the boxed `None`/`Some(v)` from the presence bit
(`emit_boxed_option`, the boxing half of Vault's re-encode, now shared), writing it back into
field 0 of the fresh pair. `ring_buf_has` is declared into the preamble on first use only. Every
other reader call (Int, String, List, `Option(Float)`, ...) still takes the generic builtin path,
so its IR is unchanged. Ownership is unchanged: the payload pop moved out, or get/peek incref'd,
moves into the `Some` cell.

Verified:
- `test/native/ringbuf_elements.march` (compiled and interpreted against one `.expected`; no JS
  rules, RingBuf has no JS implementation): Int, Float, `Option(Int)`, `Option(Float)`, Unit,
  `Shape`, String and `List(Int)` elements, two pushes each including `None`, `()` and `Dot`, then
  `peek_oldest`, `peek_newest`, `get(0)`, `get(9)`, three pops and a peek of the empty buffer,
  each matched. Before: the compiled run died with SIGSEGV in the Float section. After: both modes
  match the `.expected`.
- `MARCH_SANITIZE=1` build of the fixture (private HOME): clean, same output. `--rc-trace` +
  `scripts/gc-trace-report.py`: 0 objects live at end.
- `scripts/oracle-base.sh --base b63216221 ir`: only the three new fixtures and `native_gpu_cpu`
  (embeds the compiler's absolute path) changed.

# `[P2]` `RingBuf.make` with a huge capacity corrupts memory (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass.

`RingBuf.make(2305843009213693952)` (2^61) followed by a push: compiled gives "RC underflow ...
aborting" or a SIGSEGV. Interpreted dies on an uncaught OCaml `Invalid_argument("Array.make")`.

Cause: `ring_buf_make` (`runtime/march_runtime.c`) computes `sizeof(march_ring) + (size_t)cap * 8`
without an overflow check, so `calloc` returns a tiny block that is then used as `cap` slots.
Smaller impossible sizes (2^59, 2^60) were reported to give a clean "out of memory".

## Fixed (2026-12-17)

`ring_buf_make` (`runtime/march_runtime.c`) now refuses a capacity whose store,
`sizeof(march_ring) + cap * 8` bytes, does not fit in `size_t` (`cap > (SIZE_MAX - 24) / 8`,
i.e. 2^61 - 4), printing `march: ring_buf_make: capacity too large (allocation overflow), got N`
and exiting 1, worded like NativeArray's "array too large (allocation overflow)" guard. The
interpreter's `ring_buf_make` (`lib/eval/eval_builtins.ml`) refuses the same caps with the same
message, and turns the OCaml `Invalid_argument`/`Out_of_memory` from `Array.make` for a smaller
cap that still cannot be allocated into `ring_buf_make: out of memory, capacity N`, which is also
what the compiled calloc failure now prints (it was a bare "out of memory").

Verified: `test/native/ringbuf_make_huge.march` (2^61) and `test/native/ringbuf_make_max.march`
(`int_max_value()`), each making a buffer and pushing into it, are run compiled and interpreted
by one `test/dune` rule that requires exit 1, the message with the exact capacity, and that the
line after the push never prints. Before (the installed 0.9.0 compiler): compiled printed the
unreachable line and then died with SIGSEGV or an abort; interpreted died on the uncaught
exception (exit 2). The rule's check reports FAIL against that old binary. 2^60 gives the
out-of-memory message in both modes.

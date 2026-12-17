# `[P2]` `RingBuf.make` with a huge capacity corrupts memory (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass.

`RingBuf.make(2305843009213693952)` (2^61) followed by a push: compiled gives "RC underflow ...
aborting" or a SIGSEGV. Interpreted dies on an uncaught OCaml `Invalid_argument("Array.make")`.

Cause: `ring_buf_make` (`runtime/march_runtime.c`) computes `sizeof(march_ring) + (size_t)cap * 8`
without an overflow check, so `calloc` returns a tiny block that is then used as `cap` slots.
Smaller impossible sizes (2^59, 2^60) were reported to give a clean "out of memory".

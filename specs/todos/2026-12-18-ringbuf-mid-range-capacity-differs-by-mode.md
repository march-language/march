# `[P3]` `RingBuf.make` with a capacity between ~2^35 and the overflow limit may differ by mode (2026-12-18)

Found by the final review of the 2026-12-17 stdlib-fuzz fix PR (RingBuf capacity guard). Not
reproduced; filed so the gap is on record.

Both modes refuse a capacity above `(2^64 - 1 - 24) / 8` with the same message
(`ring_buf_make: capacity too large (allocation overflow)`), and both refuse `cap <= 0`. Below that
limit they diverge in how they fail, if they fail at all:

- Interpreted (`ring_buf_make` in `lib/eval/eval_builtins.ml`): the store is an OCaml array, so
  any cap above `Sys.max_array_length` (2^54 - 1 on 64-bit) raises `Invalid_argument`, reported as
  `ring_buf_make: out of memory, capacity N`, and a large cap below it can raise `Out_of_memory`
  or simply take that much heap.
- Compiled (`ring_buf_make` in `runtime/march_runtime.c`): `calloc(1, 24 + cap * 8)`. On macOS
  and Linux with overcommit, calloc of tens or hundreds of GB can succeed lazily (zero pages are
  mapped on first touch), so `RingBuf.make(2^36)` may return a buffer that works for a few pushes
  where the interpreter says "out of memory", or the reverse.

What to decide: whether the two modes should agree on a fixed upper cap (e.g. the interpreter's
`Sys.max_array_length`, or a documented maximum both enforce), and pin it with a test that does not
need the allocation to actually happen. Write the test so it does not touch the pages (no pushes
beyond a handful) and does not run under `MARCH_SANITIZE=1`, whose allocator behaves differently.

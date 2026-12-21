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

## Checked 2026-12-20 (Linux, 15 GB RAM, `vm.overcommit_memory = 0`)

`RingBuf.make(cap)` then one push, for cap 2^32, 2^34, 2^36 and 2^40: the
interpreter and the compiled binary both stop with `ring_buf_make: out of
memory, capacity N` (exit 1). The kernel's heuristic overcommit refuses a
`calloc` that size, so the modes agree here. The divergence above needs
`vm.overcommit_memory = 1` or macOS, neither available in this sweep.

Still open because it needs the decision above (a fixed maximum capacity both
modes enforce, and its value). Once chosen, the test is one line per mode
just past the maximum, which allocates nothing.

## Decision 2026-12-20: a fixed maximum, 2^32 elements, enforced by every mode

## Fixed (2026-12-20)

`ring_buf_make` refuses `cap > 2^32` before any allocation, with one message:
`ring_buf_make: capacity N exceeds the maximum 4294967296`.

- Interpreter (`lib/eval/eval_builtins.ml`): compared as Int64 so the
  js_of_ocaml browser build (32-bit OCaml int) gets the same bound. This
  replaces the `capacity too large (allocation overflow)` guard, which the new
  bound subsumes.
- Compiled, REPL and JIT (`runtime/march_runtime.c`, `MARCH_RING_MAX_CAP`):
  same check and message. On a 64-bit `size_t` a static assert proves the
  store size cannot wrap for any cap up to the maximum; on a 32-bit `size_t`
  a cap whose store does not fit is reported as out of memory instead of
  wrapping.
- A cap at or below the maximum that cannot be allocated still reports
  `ring_buf_make: out of memory, capacity N` in both modes; whether that
  happens depends on the machine, which is now the only allocator-dependent
  outcome left.

Documented in `stdlib/ring_buf.march` (module header and `make`).

Test: `test/native/ringbuf_make_over_max.march` (2^32 + 1) joins
`ringbuf_make_huge` (2^61) and `ringbuf_make_max` (largest Int) in the one
`test/dune` rule, which now requires exit 1, the new message with the exact
capacity, and no line after the push, compiled and interpreted. Nothing is
allocated, so it does not depend on overcommit or `MARCH_SANITIZE`. Checked
before the fix (all six runs FAIL with the old messages) and after (all
pass), plus `--jit` and the REPL by hand.

`--target js`: not applicable. RingBuf has no JS mapping (`ring_buf_make`
fails the JS build with "would throw ReferenceError"), so there is nothing to
align there.

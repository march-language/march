# runtime: `main` gets a 256 MiB stack

Done 2026-12-26.

Every green thread had the same stack limit, 1 MiB (`MARCH_STACK_MAX`). A
compiled program that recursed over its input died at a few thousand
levels: the frontend written in March overflowed on a list literal of
between 1000 and 5000 elements, where the OCaml parser reads 20000.

Now the compiled `main` green thread gets its own reservation of
`MARCH_MAIN_STACK_MAX` (256 MiB; `MARCH_MAIN_STACK_MB` in the environment
overrides it, 1 to 65536). Only address space is reserved, and pages are
committed as the stack grows, as before. Every other proc keeps 1 MiB.

## How

`runtime/march_scheduler.c`:

- `stack_alloc_sized(max, ...)` is the old `stack_alloc_lazy` with the size
  as a parameter; `stack_alloc_lazy` calls it with `MARCH_STACK_MAX`.
- `sched_spawn_common` gives `main` (`follow_current == 3`) a reservation
  of `main_stack_max()` and never a recycled one. If the mapping fails it
  falls through to an ordinary stack.
- The free-list, the warm list and the host cache all assume one uniform
  reservation size. A reservation of another size is never put on them:
  `reap_dead_proc` unmaps it (`stack_is_uniform`).
- The growth handler, the idle trim and the fault report already worked
  from `p->stack_alloc`, so they needed no change.

## Tests

- `test/native/main_deep_recursion.march`: 200,000 levels of non-tail
  recursion on `main`. With `MARCH_MAIN_STACK_MB=1` it ends in "fault in
  its stack guard page", at `-O0` and at `--opt 2`.
- The `deep` inputs of `selfhost/test/test_selfhost.ml`; with
  `MARCH_MAIN_STACK_MB=1` the groups go red.

## Not changed

Tasks and actors still have 1 MiB. Raising that for everyone would reserve
that much address space per proc.

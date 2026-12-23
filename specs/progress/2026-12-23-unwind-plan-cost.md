# `Unwind.plan` walks only the functions that can get a cleanup pad (2026-12-23)

Package R1 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`: the `cas-hash` stage
regression.

## What was slow

A forgepm benchmark on 2026-12-23 (`scripts/compile-time-bench.sh --corpus forgepm --opt default`)
showed the `--timings` stamp `cas-hash` at about 3.0 s on every compile, where March `3d2ea5ac` had
it at about 1.1 s.

The hashing did not change. `Unwind.plan` (cleanup pads,
`specs/plans/2026-12-22-handler-unwind-plan.md`) runs in `Contract_pipeline` right after the
`alloc-contract` stamp and had no stamp of its own, so its time showed up in the next one,
`cas-hash`. Commit `f5ed1b28` turned the pass on by default (`MARCH_UNWIND=stop`). Its parent
`8332ab5a` has the stage at 0.97 s on forgepm's `forge build` compile; `f5ed1b28` has it at 2.16 s.
`MARCH_UNWIND=off` on the newer compiler gives the old number back.

Two things in the pass cost the time:

1. `settle_callees` found, for every function, what the function does with each parameter it owns.
   It walked every function of the program, then walked them all again, until a whole round changed
   nothing. On forgepm that is 4,729 functions and several rounds: 1.6 s.
2. `plan` then walked every function once more to collect what each call owes: 0.4 s.

forgepm has no call that can be jumped over in `stop` mode (nothing reaches `receive()`), so all of
this produced zero pads.

## The change

- `reaching_a_jump` keeps the functions that hold a call that can be jumped over, plus every
  function those reach by a direct call. Only the first kind can get a pad. The walk of a function
  reads the callee table only at the functions it calls, so the kept set needs nothing from the
  rest. On forgepm the kept set is empty.
- `settle_callees` walks a function again only after the table entry of a function it calls
  changed. It keeps the sweep order of the old loop. A walk that is skipped would have returned
  what it returned the last time, so the table comes out the same. This matters because the walk is
  not monotone (two releases of a parameter give `None`, one gives `Some`), so a different order
  could settle on a different table.
- `settle_callees` returns each function's last walk, and `plan` uses it in place of one more walk.
- The pass has its own `--timings` stamp, `unwind`, so its cost no longer hides in `cas-hash`.

No emitted IR and no cache key changes.

## Evidence

- Old loop against new, inside the compiler. `MARCH_UNWIND_CHECK=1` makes `plan` also run the old
  loop (`settle_plain`) over all functions and compare, per function, the settled parameter modes
  and the list of calls with what each owes (call nodes by physical equality). It exits 3 on a
  difference. Run over `test/native`, `test/snapshots/src` and `bench` (664 programs; 203 have a
  trap and reach the pass) and `test/stdlib` with `--test` (139 files; 32 reach it):

  | run | reach the pass | have pads | need a second walk | differ |
  |---|---|---|---|---|
  | default level | 203 | 17 | 7 | 0 |
  | `--opt 2` | 203 | 17 | 7 | 0 |
  | `--opt 2`, `MARCH_UNWIND=all` | 203 | 203 | 170 | 0 |
  | `test/stdlib`, `--test` | 32 | 0 | 0 | 0 |

  The check can fail. With a changed entry no longer marking its callers for another walk, 22 of 40
  programs under `MARCH_UNWIND=all` differ. With the callees of a kept function not kept, 2 of the
  17 default-mode programs with pads differ (`kill_shapes`, `actor_on_stop_deadline`).
- The test `the pad analysis agrees with the plain fixpoint loop` (`test/test_codegen.ml`) runs the
  check on `test/native/kill_shapes.march` and `handler_unwind.march` in `stop` and `all` mode.
  With the first fault both fixtures exit 3 in every mode.
- `scripts/oracle-base.sh ir` against merge-base `b3464979e7`: identical across 656 programs. This
  oracle alone is weak evidence here: it stayed identical with the first fault put in, because the
  default `stop` mode puts pads in few corpus programs and the fault moved none of them.
- `scripts/determinism-oracle.sh`, `test_cas` and the `codegen` and `compiler` suites pass.
- Timing, forgepm `8b3ca15`, one edit per run (a new literal in `reserved_names()`), the compiler
  command and environment `forge` uses, stopped at the `cas-hash` stamp. `cas-hash` minus
  `alloc-contract`, interleaved, 3 runs each:

  | compile | before (`b3464979`) | after | parent of `f5ed1b28` (`8332ab5a`) |
  |---|---|---|---|
  | `forge build` (`--hot-reload`) | 1.83, 1.79, 1.75 s | 0.54, 0.54, 0.53 s | 0.97, 0.96, 0.99 s |
  | `forge test` (`--compile --test`) | 2.31, 2.64, 2.24 s | 1.06, 1.05, 1.03 s | 0.79, 0.79, 0.97 s |

  The `8332ab5a` column is lower than "after" on the test compile by about 0.2 s. That is not this
  pass: with the fix it takes 0.05 s there (0.025 s to find the calls that can be jumped over,
  0.024 s to find that no function holds one). March `3d2ea5ac` itself does not build forgepm
  `main`.

## Left open

A program that does have pads (an actor whose handler reaches `receive()`, or any actor program
under `MARCH_UNWIND=all`) still pays one walk per kept function, plus re-walks. The walk costs about
0.1 ms per function on forgepm-sized functions.

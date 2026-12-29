`[P3]` Borrow inference is 0.7 to 0.9 s of a forgepm dev build (2026-12-28)

Profile: `specs/plans/audits/2026-12-28-tir-dev-build-profile.md`. It is the largest single TIR pass
after `Opt.run`'s first round: 6,888 functions, iterated over the whole module until no parameter's
mode changes.

The plan (§4.1) defers making it a worklist, because a missed revisit is a use-after-free. Two things
can be tried without that risk:

- `perf` puts about 40% of it in string hashing and comparison (`caml_hash`, `compare_val`,
  `Hashtbl.find_opt`). The tables are keyed on names; numbering the functions once per call would
  remove most of it at the same iteration.
- `loop_carried_flips` walks every body for its calls (`iter_calls`) in every iteration. The calls a
  body makes do not change during inference, so they can be listed once.

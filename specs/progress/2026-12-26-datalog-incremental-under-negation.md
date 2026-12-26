# Datalog: add and retract are incremental under negation and lattices

**Landed:** 2026-12-26.

`Datalog.add` and `Datalog.retract` evaluated a program with negation or a
lattice again from nothing on every change. `maintain`
(`stdlib/datalog.march`) now walks the rules bottom-up and does as little as
is right for each part:

- a part that reads nothing that changed is skipped;
- a part that reads only additions, in positive atoms, and has no lattice
  head continues its fixpoint from the new rows;
- any other part is emptied and evaluated again, and the difference is
  passed on.

A part is a group of relations that depend on each other (`groups`), which is
finer than a stratum. A lattice relation that moved counts as a removal for
the parts above it, because its old value is gone.

Rows are never removed from the store, only marked dead, so an update falls
back to a full evaluation when dead rows dominate (`mostly_dead`).

## Numbers

A program with recursion, `not` over it and two lattices; a chain of 60
nodes; built with `--opt 2`. Time for one update, against the engine before
this change in the same run (the machine was busy, so read the ratios):

| Update | Before | After |
|---|---|---|
| A fact one small relation reads | 145 ms | 0.2 ms |
| A lattice value two relations depend on | 163 ms | 0.7 ms |
| An edge under the recursion and the negation | 146 ms | 27 ms |

## Tests

`test/test_dl_check.ml`, "add and retract equal a fresh run": 60 random
sequences of 40 updates. After each one every relation equals a fresh run's,
the reported change is the difference, and every fact has a proof. Five
deliberate breaks (a negated addition ignored, a positive removal ignored,
given facts not restored, a removal not passed on, groups in the wrong order)
each make it fail. The recorded transcript
(`forge/test/test_datalog_golden.ml`) is unchanged.

## What remains

A group that has to be evaluated again is evaluated whole. Carrying row-level
additions and removals through a negation is
`specs/todos/2026-12-26-datalog-row-level-deltas.md`.

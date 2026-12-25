# Facts: refinement obligations, lemmas, and actors

**Logged:** 2026-12-25. Follows `specs/progress/2026-12-25-march-facts.md`.

`march facts` (schema 1) covers functions, references and capabilities.
Two more sources are planned and not built.

## Obligations and lemmas

`obligation(Id, F, Kind, Verdict, Line)` from the refinement ledger
(`lib/refinecheck/obligation.ml`: `Proved | Violated | Trusted | Skipped`,
kinds `Precondition | Postcondition | Division | Termination | Overflow |
Assertion`), and `lemma(F)`.

The question it answers: which public functions reach an unproved
obligation or a `Trusted` one.

Open points:
- `march facts` runs as `march caps` does, which skips the refinement passes.
  Emitting obligations means running them (z3), so it should be a flag.
- The check: totals per verdict equal `--refine-report`.

## Actors

Message types per actor, `sends(F, Actor, Message)`, `spawns(F, Actor)`.
Today a spawn shows only as `refs F Mod.Actor` and the handlers as
`refs Mod.Actor Mod.Actor_Message`. What the typechecker keeps about sends
has not been read.

## Also open

- `at` lines for impl methods and actor handlers.
- A comparison of `refs` with the `forge search --callers` index.

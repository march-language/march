# Project rules in `forge check`

**Landed:** 2026-12-26.

A `rules.dl` at the project root holds Datalog rules over the facts of
`forge facts`. Every relation named `violation`, or `violation_...`, must have
no answers. `forge check` runs the rules after the typecheck, prints each
answer with its proof, and fails if there is one.

## Decisions

- **A file, not a `forge.toml` key.** There is one place to look and nothing
  to configure. The goal is found by its name, so the file needs no list.
- **Rules that did not run are a failure.** If `forge-march` is missing,
  `forge check` fails and says so. The same goes for a file with no
  `violation` relation.
- **`unknown` functions are named in a note, not refused.** A rule that proves
  an absence cannot see through a value of unknown origin. Failing on it would
  make the feature unusable in a program with a record of functions.
- **Checked against the facts schema.** A relation nothing defines and a facts
  relation with the wrong number of fields are both errors before the rules
  run. The engine alone finds a wrong width only when the project has a fact
  of that relation, so a wrong rule could look satisfied.

- **A capability with parts gets a note.** `cap` holds the exact capability,
  so `cap(G, "IO.Network")` misses `Socket.connect`, which needs
  `IO.NetConnect`. The first version of the documented example had this
  mistake and reported that the rules hold.

## Where

`violations` and `run_check` in `forge/march/cmd_facts.march`
(`forge-march facts-check FACTS RULES`), `Cmd_facts.check_rules`, called from
`forge/lib/cmd_check.ml`. `forge/test/test_facts.ml` compares a layering rule
with a plain walk on generated projects, and covers each refusal.

## Still open

The two uses this unblocks: the narrowing plan's "what the program reaches in
each dependency package", and `scripts/affected.sh` as rules. Neither needs
more from the engine.

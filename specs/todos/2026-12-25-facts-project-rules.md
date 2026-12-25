# Facts: project rules in `forge check`, and rules checked at compile time

**Logged:** 2026-12-25. Follows `specs/progress/2026-12-25-march-facts.md`.

## Project rules

A project keeps a rules file with goals that must have no answers, for
example "nothing in `Billing` reaches `IO.Network`":

```
reaches(F, G) :- refs(F, G).
reaches(F, H) :- refs(F, G), reaches(G, H).
violation(F, G) :- fn(F, user, "Billing"), reaches(F, G), cap(G, "IO.Network").
```

`forge check` would run them and print each answer with its proof
(`forge facts --rules FILE GOAL --explain` does this by hand today).

To decide: where the file lives and how goals are named (`forge.toml`?),
and how `unknown` functions are treated (a rule that proves an absence is
unsound past one).

## Rules checked at compile time

`forge facts --rules` refuses a rule that reads a relation neither a rule
nor the schema defines. That check runs in the March program. The same
check, plus field counts and safety, could run in the compiler on a
`Datalog.of_string` literal, so that a broken rule is a compile error.

## Uses waiting on this

- Step 2 of the capability-narrowing plan: what the program reaches in each
  dependency package is `reached(F), fn(F, user, M), module_pkg(M, P),
  cap(F, C)`, for granted and ungranted packages alike.
- `scripts/affected.sh` as rules.

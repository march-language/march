# Facts: project rules in `forge check`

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

Done for rule literals in a program: `specs/progress/2026-12-25-checked-datalog-rules.md`
(`~dl"..."` and `derive Relation`).

Still open here: a project rules file is not a literal, so `forge check`
would check it against the facts schema (`ForgeFacts` in
`forge/march/facts.march`) the way `forge facts --rules` does at run time.
The compiler's checker (`lib/dlcheck`) takes any schema, so the facts
relations could be declared to it as record types.

## Uses waiting on this

- Step 2 of the capability-narrowing plan: what the program reaches in each
  dependency package is `reached(F), fn(F, user, M), module_pkg(M, P),
  cap(F, C)`, for granted and ungranted packages alike.
- `scripts/affected.sh` as rules.

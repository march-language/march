# forge: move the dependency-graph queries to the March Datalog engine

The goal is a forge written largely in March. The Datalog engine now exists in
March (`stdlib/datalog.march`), but forge still links the OCaml one through
`forge/lib/depgraph.ml` (`forge why --explain`, `forge tree --cycles`).

Steps:

1. Write `Depgraph` in March on top of `Datalog`: the three rules, `why`,
   `cyclic`, `explain`. Test it against `forge/lib/depgraph.ml` the way the
   engine is tested against the OCaml engine.
2. Decide how OCaml forge calls March code. Today it can only run a March
   program as a process (as `forge notebook` does). That costs a compile or an
   interpreter start per query, which is too slow for `forge why`. The options
   are a compiled March helper binary shipped with forge, or porting the
   command that owns the query (`forge why`, `forge tree`) to March whole.
3. Once no OCaml code calls `lib/datalog`, delete it and move
   `theory.march` next to the March engine. Until then
   `forge/test/test_datalog_port.ml` keeps the two engines equal.

Blocked on speed for large graphs: see
`2026-12-24-datalog-march-engine-speed.md`.

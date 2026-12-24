# Datalog: put `Depgraph` behind a forge command

`forge/lib/depgraph.ml` is tested against `Deptree.why` but nothing a user
runs calls it. `forge why` still walks the graph by hand.

Open question, to settle before wiring anything: which command gains the
most. Candidates are `forge why` (same output, plus `--explain` for one proof
tree), a cycle report in `forge tree`, and a capability question for
`forge audit` ("which dependency brings in this capability, by which path"),
which needs `needs/2` facts from the capability baseline as well as
`depends/2`.

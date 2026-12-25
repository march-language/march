# forge in March: the first two modules (`forge/march/`)

forge is OCaml. The goal is a forge written largely in March. This is the
first step after the Datalog engine itself: the two pure modules behind
`forge tree` and `forge why`.

- `forge/march/deptree.march` (`ForgeDeptree`): `render_tree`, `why`. Ports
  `forge/lib/deptree.ml`.
- `forge/march/depgraph.march` (`ForgeDepgraph`): `facts`, `solve`,
  `reachable`, `cyclic`, `why`, `explain`, on `stdlib/datalog.march`. Ports
  `forge/lib/depgraph.ml`.
- `forge/march/README.md`: how a module moves, and what comes next.

## How the two are held equal

`forge/test/test_forge_march.ml` builds 43 dependency graphs (three fixed, 40
from a fixed seed: cycles, self loops, diamonds, packages that are not
installed), asks the OCaml modules for the tree, the reachable set, the cyclic
set and, per target, the walk, the Datalog paths and whether there is a proof.
A March program compiled by the test asks the March modules the same, and the
two transcripts (1,102 lines) must be equal.

Six deliberate breaks of the March modules each fail the test.

Not compared: which proof `explain` prints when several exist. The two Datalog
engines scan rows in different orders. The March side checks that the proof
it printed is a proof of the fact asked for.

## What did not change

forge still calls the OCaml modules. No command's behaviour changed. The next
steps are in `specs/todos/2026-12-24-forge-depgraph-in-march.md`.

# Datalog: the engine ported to March (`stdlib/datalog.march`)

The Datalog engine was OCaml only (`lib/datalog/datalog.ml`), so forge could
link it and no March program could use it. `stdlib/datalog.march` is the same
engine in March: module `Datalog`, loaded like any other stdlib module.

## What it has

Everything the OCaml engine has, with the same text syntax and the same error
messages:

- `parse`, `compile`, `of_string`: arity, safety, lattice and stratification
  checks, including the monotone-use rule for a lattice value that is still
  changing.
- `run`, `run_with(prog, facts, provenance, max_rounds)`: semi-naive
  evaluation, stratum by stratum; `DlDiverged` after `max_rounds`.
- `add`, `retract`: incremental (continue the fixpoint; delete-and-re-derive)
  for a program without negation or lattices, re-evaluation otherwise.
- `facts`, `mem`, `query`, `dump`.
- `derivations`, `explain`, `proof_to_string` under `DlFirst` or `DlAll`.
- `demand`: the magic-sets rewrite.

## Where it differs from the OCaml engine

- **A database is a value.** `add` and `retract` return `(db, change)`. The
  OCaml engine mutates its database. The old database stays usable.
- **Types are prefixed** (`DlConst`, `DlAtom`, `DlFact`, ...), because March
  has one global type namespace.
- **Rows are scanned in a different order**, so `explain` may pick a different
  first proof. The set of derivations under `DlAll` is the same.
- **`run` takes no optional arguments.** `run` is `DlFirst` with one million
  rounds; `run_with` takes both.

## How the two are held equal

`forge/test/test_datalog_port.ml` builds scenarios from a fixed seed (36
programs that are accepted or rejected, 24 add/retract sequences over three
programs, 35 demand queries over five programs), runs them through the OCaml
engine, compiles and runs a March program that does the same through
`Datalog`, and compares the two transcripts line by line: 1,681 lines.
Compared: printed rules, errors, all facts, every derivation, query answers,
each change set, the rewritten rules of `demand` and what they derive.

Six deliberate breaks of the March engine each turned it red: negation
ignored, a lattice keeping its first value, demand rules dropped, `add` not
continuing the fixpoint, `retract` marking only the given fact, `retract`
never putting a fact back. The last one passed at first: the generated
retracts rarely hit a fact with a second derivation. The generator now
retracts an edge that is given at that point, in denser graphs.

`test/stdlib/test_datalog.march` has 30 unit tests that a reader can check by
hand. They run interpreted (`stdlib_march`), typechecked (`march test`) and
compiled.

## Lemmas about the code itself

`theory.march` proves laws about a model. The March engine can prove some of
them about the function it runs. `join` on two integers now goes through
`int_join`, and 11 lemmas about `int_join` and 4 about `order` sit next to
them, proved by z3: idempotent, commutative, associative, a lower or upper
bound, kept by `+ k`, `- k` and `* 2`, swapped by negation; `<` and `>=`
are complements. The port test runs `march --check` on the file and fails on
an unproved lemma or a missing z3.

What stays unproved about the code: the symbol order (`<=` on `String` is not
reflected by the checker) and every law about whole relations, which are maps
keyed by strings. Those remain laws of the model.

## Found on the way

- `derive`, `state` and `show` cannot be function names (two keywords and a
  Prelude name). The first gives a "`mod` has no matching `end`" error that
  points at the module's first line.
- A targeted `dune build bin/main.exe` does not restage `stdlib/`, so a new
  module is "Unknown module" until `MARCH_STDLIB` points at the source tree or
  a full build runs.

## Speed

Compiled with `--opt 2`, transitive closure of a 500-node chain (125,250
facts): 4.6 s at the time of the port, against 0.25 s for the OCaml engine.
Since brought within 2x: `specs/progress/2026-12-24-datalog-march-engine-speed.md`.

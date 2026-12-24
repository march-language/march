# `MARCH_UNITS=provenance`: units by where code came from (2026-12-24)

Package B4 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`, on top
of B3 and B3p (`specs/progress/2026-12-23-march-units-split.md`,
`specs/progress/2026-12-23-march-units-parallel-clang.md`). Experimental; the
default (`MARCH_UNITS` unset) is one unit and emits the IR it emitted before.

## What B3 left

B3 has two partitions (`Llvm_units.partition`):

- `MARCH_UNITS=<n>` cuts `tm_fns` at positions chosen by cumulative TIR size.
  One new function shifts the cuts, so functions after it change unit.
- `MARCH_UNITS=module` groups by the source file of
  `Provenance.effective_span`, with the module prefix of the name as a
  fall-back. So part of B4 was there: a function with a span already went to
  its file's unit. What was missing:
  - Glue has no span and no host, so it had no file. On `examples/topology_app`
    that is 1 088 of 3 274 emitted TIR functions: 1 022 written by `Drop`
    (`__drop$<ty>`, `__dropd$<ty>`, `$clodrop$<clo>`, `$actordrop$<A>`) and 66
    written by actor lowering (`<Actor>_dispatch`, `_spawn`, `_inspect`, the
    handlers). All of them went to the first unit, whichever file that was.
  - The first unit, and the number of every other unit, is the order in which
    files first appear in `tm_fns`.
  - A stdlib generic specialised at a program type has a stdlib span, so it
    went to the stdlib file's unit: a program edit could add a function to a
    stdlib unit.
  - On topology_app it makes 49 units, the first with 1 127 functions.

`module` is unchanged by this package (it is B7's starting point).

## The partition

`MARCH_UNITS=provenance` makes two units, in this order:

1. **the program's unit**, which is also the shared unit (`main`, slot tables,
   atom table, capability markers);
2. **the stdlib's unit**.

A program with no function for one of them is one unit.

### The rule

Each function has a set of **origins**: the source files its code depends on
(`Provenance.origin_resolver`). A function is in the stdlib's unit when it has
at least one origin and every origin is a stdlib file
(`Typecheck_builtins.span_is_stdlib`: under the stdlib root the compiler
loaded). Everything else is in the program's unit
(`Llvm_units.unit_of_origins`).

A function's origins are:

| what | origins |
|---|---|
| its own span | that file |
| no span | its host's origins; with no host, those of the function its first derivation names; with neither, the program (no file) |
| a host (a lambda's or join point's enclosing function) | plus the host's origins |
| `mono(g, types)` | plus the declaring file of every named type in `types` |
| `hof_spec(g, f)`, `fusion(f, g)` | plus the origins of both functions |
| `clone(f, owned)` (Perceus owned clone) | plus the program: the clone exists when some call site hands an argument over, which `f`'s source does not decide |
| actor glue (handlers, `_dispatch`, `_spawn`, `_inspect`, `$actordrop$<A>`) | the file of the `actor` declaration |
| `$clodrop$<clo>` | the origins of the closure's apply function |
| `__drop$<ty>`, `__dropd$<ty>` | the declaring file of every named type in `<ty>` |

This is the classifier the prototype measured
(`specs/plans/backend-object-cache-prototype/split_ll.py`, baseline-4 §2 and
§5), read from the compiler's tables instead of their dump, plus the glue the
prototype classified by name.

Consequences worth knowing:

- A stdlib generic specialised at a program type (`List.map` at `Shape`), for a
  program lambda (`List.map$…$hspec$…lam0_main…`), or fused with a program
  function is the program's.
- A stdlib generic specialised at builtin or stdlib types only is the
  stdlib's, whoever asked for it. So a program edit that asks for a new one
  adds a function to the stdlib's unit. This is baseline-4's "new stdlib
  specialisation" edit; it is a different unit text (a cache miss in B5),
  never a wrong one.
- A dependency's code (anything on `MARCH_LIB_PATH`) is the program's.

### Helpers with no single origin

| helper | rule |
|---|---|
| a type declared with no location (the types the desugarer writes for a protocol or a topology: `Echo_Msg.Echo_Message`, `Count_Counter.Parked_Counter`) | the program's |
| the drop of a type that names no declared type (`__drop$List_Int`, an anonymous record `__drop$R3_age$Int_…`) | the program's unit. It exists because some code uses that shape; putting it with the stdlib would let a new record shape in the program add a function there |
| a type name declared in two files (a bare `TCon` name can stand for either) | both files are origins, so a program type named like a stdlib type pulls that type's drops into the program's unit |
| a function no pass recorded and lowering gave no span | the program's |
| `$clo_wrap`, `__march_eq_*`, `__march_ifdispatch$*` | not partitioned: `linkonce_odr` in every unit that asks for one (B3) |
| a mutual-TCO group (`__mutco_…`) | emitted whole in the unit of its first member (B3) |

The rule reads only the function's own derivation. It does not read the
number of functions, their order, or any other function's existence, so
adding, removing or editing another function cannot move it.

### Where the origins are recorded

`Provenance` gained a second, separate table (`glue`, `type_spans`), written
by `Drop.finish_drop_fn`, the closure-drop loop in `Drop`,
`Lower.note_actor_provenance` and `Lower_decls.lower_type_def`.
`effective_span` does not read it. A glue function still has no span, so the
function table, panic sites and `--dump-provenance` print what they printed;
that is what keeps the default build's IR identical.

## Hot reload

Nothing about node or patch identity depends on the partition:

- A `--hot-reload` server build splits. Slot ids, impl and ABI hashes and the
  name table are computed from the TIR before emission and published from the
  shared unit (B3), which is the program's unit here.
- A `--compile-so` patch stays one unit (`effective_units`), and emits the IR
  it emits with the switch unset.
- The slot manifest (`.hcr_manifest`) of a provenance build is the one-unit
  build's, line for line, except `# cas_hash` (the artifact key carries
  `units=provenance`). A patch's manifest is the same with and without the
  switch. So a patch that loads into a one-unit server loads into a split one.

## Tests

`test/test_units.ml` (suite `compiler`, group `units`):

- `provenance` joined `modes`, so every behavioural case of B3 (same output
  and status, panic report across units, test runner, capability markers,
  hot-reload slot publishes and names) runs under it too; the four fall-backs
  (`--opt 2`, `--rc-trace`, `--debug-info`, `--compile-so`) emit the unset IR
  under it.
- Placement: two units; a library function, an entry-file function, a library
  lambda, a library generic's instance, `List.map` specialised for a lambda of
  `main`, the drop of a program type and the drop of an anonymous record are
  in the program's unit and not in the stdlib's; no function in the stdlib's
  unit names anything of the program; `println` and a stdlib lambda are in the
  stdlib's unit.
- Actor glue: a program actor's dispatch and the rest of its glue are in the
  program's unit, none of it in the stdlib's; the build runs.
- **Membership stability**: three edits of the library module (a body edit, a
  new string, a new function called from an existing one). After each: no
  function is defined in another unit than before; the stdlib unit's function
  list is the same; for the first two the program unit's list is the same,
  for the third it gains `Helper.widen`.
- The contrast, so the case above cannot pass for another reason: the same
  comparison under `MARCH_UNITS=3` after the new-function edit must find
  functions that moved.
- Hot reload: the manifest comparison above, server and patch.

`scripts/units-oracle.sh --stability`: for every program of the corpus, emit
it as it is and with one new function holding one new string added to the
entry file, and compare. `--stability-units 3` runs the same check on the
count partition (it must fail: that is the red proof).

### M2: the units' IR text

M2 (`test/test_unit_stability.ml`) and B2b merged while this was in review,
so acceptance is M2's: it gained two cases that emit `examples/topology_app`
under `MARCH_UNITS=provenance`, as written and after its three edits, and
count the unit texts that differ from the base build's.

| build | edit | units changed | functions changed |
|---|---|---|---|
| dev | body | 1 of 2 | 87 |
| dev | string | 1 of 2 | 82 |
| dev | fn | 1 of 2 | 4 |
| `--hot-reload` | body | 1 of 2 | 29 |
| `--hot-reload` | string | 1 of 2 | 60 |
| `--hot-reload` | fn | 1 of 2 | 62 |

One unit changes in every case: the program's. The stdlib's unit is byte for
byte the base build's, which is the object B5 reuses. The functions that
change are all in the program's unit, more of them than under `module` (9
and 4 in the dev build) because string constants number per unit and this
unit holds the whole program. M2's `module` pins are unchanged by this
package.

## Measured on forgepm

forgepm `3775d56`, 4-core Linux (x86-64, clang 18.1.3, z3 4.8.12), dev build
(`--opt default`), `scripts/compile-time-bench.sh --corpus forgepm --runs 1
--scenarios cold,edit_body`, three rounds, the three settings interleaved
within each round, nothing else running. Medians of 3, seconds. Rows:
`bench/results/2026-12-24-compile-time-x86_64-forgepm-units-provenance.tsv`.
`forge build` compiles under `--hot-reload` and runs `march check` beside the
compile; `forge test` does neither. "clang" is the unit compiles; with one
unit it is the single compile-and-link command.

| scenario | driver | `MARCH_UNITS` | forge wall | llvm-emit | clang | link | compiler CPU |
|---|---|---|---|---|---|---|---|
| edit_body | forge build | unset | 41.9 | 6.5 | 11.3 | (in clang) | 41.6 |
| edit_body | forge build | 4 | 37.5 | 7.0 | 3.0 | 0.6 | 44.7 |
| edit_body | forge build | provenance | 40.7 | 6.9 | 8.4 | 0.6 | 42.3 |
| edit_body | forge test | unset | 44.3 | 4.8 | 13.5 | (in clang) | 44.0 |
| edit_body | forge test | 4 | 38.2 | 5.6 | 3.5 | 0.2 | 48.2 |
| edit_body | forge test | provenance | 43.3 | 5.6 | 10.8 | 0.2 | 44.9 |
| cold | forge build | unset | 59.9 | 6.4 | 16.9 | (in clang) | 71.6 |
| cold | forge build | 4 | 54.9 | 7.0 | 9.7 | 0.6 | 75.1 |
| cold | forge build | provenance | 58.8 | 7.2 | 14.4 | 0.6 | 73.0 |
| cold | forge test | unset | 65.5 | 4.7 | 20.1 | (in clang) | 78.1 |
| cold | forge test | 4 | 61.8 | 5.4 | 12.1 | 0.2 | 87.3 |
| cold | forge test | provenance | 68.9 | 6.2 | 18.2 | 0.2 | 86.9 |

The first round ran 10 to 30% slower than the other two in every setting; the
medians are of all three. The clang ranges of the three settings do not
overlap on a body edit (`forge build`: 10.8 to 11.5 s unset, 2.9 to 3.5 s
with 4, 7.8 to 8.6 s with provenance).

### Unit sizes, and what they mean for parallel clang

forgepm's server build (`--hot-reload Forgepm`), `--emit-llvm`:

| `MARCH_UNITS` | unit | functions defined | IR text |
|---|---|---|---|
| provenance | program (shared) | 5 031 | 42.6 MB (83%) |
| provenance | stdlib | 1 294 | 9.0 MB (17%) |
| 4 | shared | 1 270 | 18.7 MB |
| 4 | 1 | 1 287 | 11.7 MB |
| 4 | 2 | 1 371 | 12.5 MB |
| 4 | 3 | 2 429 | 9.3 MB |

The provenance partition is unbalanced on purpose: it is two units so the
object store (B5) can be proved, not a schedule for parallel clang. The
program's unit is 83% of the IR, so its `clang -c` is the clang step: 8.4 s
against 11.3 s with one unit (about a quarter off), where four balanced units
take 3.0 s. On a body edit that is 1.2 s off `forge build`'s wall time, not
the 4.4 s the count partition gives.

What is in the program's unit, by IR bytes: forgepm's own functions with
their lambdas and specialisations 47%; the dependencies' (conduit, bastion,
depot, march_doc, beacon, silo) 36%; stdlib generics specialised for a
program or dependency type or lambda 5%; drop glue 6%; the rest join points,
actor glue and shims. The dependencies do not change on an edit either, so
one unit per package would cut the largest unit to about half and give B5
more to reuse; one unit per module (B7) is the plan's answer to both.

The stdlib's share is smaller here than baseline-4 §12 reported (30%, with
"15% generics specialised"): that table counted every function with a stdlib
span, while the rule above gives a stdlib generic specialised for the program
to the program.

What B5 can expect from two units on forgepm: the stdlib unit is 17% of the
IR and about a quarter of serial clang time, so reusing its object saves
about 3 s of an 11 s clang step, in line with the plan's "at most 30% of
clang".

## Validation runs (2026-12-24, 4-core Linux x86-64, clang 18.1.3, z3 4.8.12)

With the switch **unset**:

- `scripts/oracle-base.sh ir` against the merge-base with `main`
  (`cb9d617d`): identical across 656 programs. Proven red first: with actor
  glue given a real span (`Provenance.note_span` in
  `Lower.note_actor_provenance`, the obvious way to record its origin), 284
  manifest lines differ, every actor fixture among them. That is why the
  origins live in a side table.

With **`MARCH_UNITS=provenance`**:

- `test/test_units.ml`: every case passes (list above).
- `test/test_unit_stability.ml`: the table above; its `module` cases pass
  with their pins as they were.
- `scripts/units-oracle.sh --units provenance --stability` over the 629
  programs of `bench/` and `test/native/`: 543 builds with the same stdout
  and exit status, 19 compared on status only, 17 linked but not compared
  (the run passed the time limit), 50 programs the one-unit build cannot
  build alone, 0 different. Stability: 589 programs keep every function in
  its unit and the stdlib unit's function list after the new function, 6
  where the edit does not build or adds no function, 34 that `--emit-llvm`
  cannot build alone, 0 different. Proven red first on the count partition
  (`--stability-units 3`, 15 bench programs): 5 programs have functions that
  change unit.

Three things the runs of the stability check found in the check itself:
a probe function nobody calls is removed before emission, so the edit
changed nothing and the count partition passed; and a probe that calls
`println` on a String makes the compiler instantiate `println$String` where
the program had not, which adds a function to the stdlib's unit (the
"new stdlib specialisation" limit below, not a move). The probe is now
called from `main` and uses builtins only, and a run where it was inlined
away counts as "edit not buildable", not as stable. Third, the first whole
run reported 19 programs, all with an `extern`: the internal range-check shim
of an extern (`<c name>..march_i63`) is emitted in every unit (B3), so it
looked like a function in two units. The check now leaves those out, as it
does `linkonce_odr` helpers; the 19 pass.

## Known limits

- Two units only. The program's unit holds the dependencies too, so it is
  most of a large application (83% of forgepm) and is rebuilt on every edit.
- Not run here: the two-node hot-deploy scenarios with every node built
  under `MARCH_UNITS=provenance` (B3 ran them under `MARCH_UNITS=2`), and the
  determinism oracle. Hot reload is covered by the slot-publish and manifest
  tests above, not by a live deploy.
- Three kinds of program edit still change the stdlib unit's function list:
  a call that needs a stdlib generic at a new builtin or stdlib type (a new
  member); an edit that changes whether a stdlib function is inlined away
  (baseline-4 §5, `Single_use_inline`); a program type named like a stdlib
  type (the collision rule above). Each is a different unit, never a wrong
  one.
- `module` still numbers its units by first appearance and puts origin-less
  glue in the first one; it now has the origins to do better (B7).
- The decision graph (`deciduous`) is not installed in the cloud container
  this was written in, so no nodes were logged for this work.

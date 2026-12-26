# `march facts` / `forge facts`: the program as facts, Datalog rules over them

**Logged:** 2026-12-25. **Status:** done (phases 0 to 2 of the plan below).

## What it is

- `march facts FILE...` prints what the typechecker knows about a program,
  one fact per line (`lib/typecheck/typecheck_facts.ml`).
- `forge facts` runs it on the files `forge check` checks and adds the
  packages (`forge/lib/cmd_facts.ml`).
- `forge facts --rules FILE GOAL` and `forge facts --why-cap CAP` run Datalog
  rules over the facts in the forge-march program
  (`forge/march/facts.march`, `cmd_facts.march`, on `stdlib/datalog.march`).

User documentation: `docs/tooling.md`, "Program facts".

## Decisions

- **Nothing is analysed anew.** Every relation is a table the capability
  checks already fill (`fn_refs`, `own_cap_closures`, `body_cap_closures`,
  `fn_row_bodies`, `module_caps`, `stdlib_fns`), read with the resolver those
  checks use (`Cap_rows.resolve_ref`). A fact and a compiler verdict cannot
  disagree about what a name refers to.
- **Source-level names.** `march query callers` answers on the final IR, whose
  names are mangled by monomorphization and closure conversion. Facts use the
  typechecker's keys.
- **Unknown is a fact.** `unknown F` marks a function that calls a value of
  untraceable origin (`Cap_rows.seed_of_bodies`'s `sd_unknown`). `--why-cap`
  prints the reached ones, so "nothing needs it" is never claimed past one.
- **Tab-separated lines, sorted, `schema 1` first.** The format
  `forge audit --why` already used. The March reader refuses another schema,
  an unknown relation and a wrong field count.
- **The stdlib only as far as user code reaches it.** A program of three
  functions prints about 190 lines, not the whole stdlib.
- **Three origins.** `stdlib` is exactly `stdlib_fns` (declared in a stdlib
  file). Code the compiler writes for a stdlib module (a derived `eq`, actor
  handlers) has no stdlib span, and so do the prelude's bare keys and the
  dispatch nodes of prelude interfaces: those are `synthetic`. Without the
  split a three-function program printed 3,791 lines, because every derived
  `eq` in the stdlib counted as the user's and pulled its module in.
- **`cap` is the function's own.** For a user function `own_cap_closures`
  (what `march caps` reads); for a stdlib function `body_cap_closures`.
- **A rule that reads an undefined relation is an error.** The schema's
  relations and the rule heads are the defined set. This is the first step of
  compiler-checked rules, done at run time in the March program.
- **`forge query` was taken** (`march query` for the project), so the rules
  are flags of `forge facts`.

## Measured (phase 0)

`forge/march/forge.march` with its modules: 2,266 fact lines, `march facts`
in 0.8 s warm, `--why-cap` in 0.02 s. The plan's risk was that a mid-size
program would load slowly; it does not at this size. Nothing larger was
measured.

## Tests

`forge/test/test_facts.ml` (alias `@forge/test/runtest`), on 10 projects it
generates from a model (half with a path dependency, some of those inside
the app's own directory), with the real march,
forge and forge-march:

1. the user's part of every relation equals the model, `cap_parent` equals
   `Cap_lattice.hierarchy`, `println` is `stdlib` and `show`'s dispatch node
   is `synthetic`;
2. `march facts` by itself prints sorted lines, the same on a second run, and
   `forge facts` carries exactly those lines plus its own;
3. the `cap` facts, summed as `march caps` sums them (own, plus what the
   directly referenced stdlib functions reach through the stdlib), equal
   `march caps` on the same files;
4. `--why-cap`, for six capabilities, two start functions and with and
   without `--all`: every line equals a breadth-first reference, and each
   chain is a real chain of references of the shortest length;
5. `--rules`: dead functions, reached functions of another package and the
   whole closure equal a plain closure; 15 refusals.

23 deliberate breaks, one at a time, each fail the test: 9 of the emitter
(unresolved references, capabilities read from the wrong table, `unknown`
dropped, every function `user`, unsorted output, a line off by one, stdlib
`module_needs` kept, the stdlib not followed, `synthetic` counted as `stdlib`),
2 of `cmd_facts.ml` (a module given to the shortest matching package root, no
`depends` lines) and 12 of the March code (references followed backwards,
wider and part swapped, the stdlib always listed, a reversed chain, an
unchecked goal relation, unchecked body relations, any schema accepted, field
counts unchecked, `blind` never reported, the place dropped, a wrong hidden
count, parts counted as exact). Three were not caught at first (sort order,
`synthetic`, the package root); the test gained case 2, the origin checks and
the nested dependency for them.

## Not verified

- `at` is printed only for plain functions. Impl methods and actor handlers
  have no `at` line.
- No comparison with `forge search --callers` (the plan proposed one). That
  index is built by another walk and was not read.
- `fn_refs` records a reference to a function passed as a value; the test
  covers that through a helper with a capability-polymorphic parameter. It
  does not cover closures that capture a function, interface dispatch in user
  code, or actors (checked by hand once: a dispatch node refers to each impl,
  a spawn refers to the actor, the actor to its handlers).
- Programs larger than forge-march itself.

## Plan, remaining phases

3. Obligations and lemmas as facts (`specs/progress/2026-12-26-facts-obligations.md`).
4. Actors: message types, sends, spawns (same todo).
5. Project rules run by `forge check`
   (`specs/progress/2026-12-26-facts-project-rules.md`).
6. Rules checked against the schema at compile time (same todo).

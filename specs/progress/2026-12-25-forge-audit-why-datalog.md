# `forge audit --why CAPABILITY`: which dependency holds a capability, and by which path

Logged 2026-12-24 as a todo, done 2026-12-25.

## The plan

`forge audit` compares each dependency's capability set with a baseline. It
could say that a dependency changed, but not how the project reaches that
dependency, and not which dependencies hold a given capability. Both are
questions about what follows from facts, so they are Datalog queries.

Three phases. Phase 1 is this entry.

1. **A query command.** `forge audit --why CAP [--explain] [--inferred]`.
   Changes nothing about the baseline check.
2. **The baseline diff as rules.** `added(P, C) :- needs(P, C), not base(P, C)`
   and so on, held equal to `Cmd_audit.diff_grants`. Blocked on grant scopes:
   whether one grant entry covers another is decided by the compiler's scope
   code (`Capture_set.scope_covers`), which has no March version a rule could
   call. `specs/todos/2026-12-25-forge-audit-diff-as-rules.md`.
3. **Collection in March.** Reading `needs` out of a dependency's source takes
   the compiler's parser. `specs/todos/2026-12-25-forge-audit-collect-in-march.md`.

## What was built

The work is split where the parser is.

- **OCaml forge** (`Cmd_audit.why` in `forge/lib/cmd_audit.ml`) checks the
  capability name against the compiler's lattice, collects each dependency's
  set with the code `forge audit` already had (declared or `--inferred`), and
  writes a facts file: the capability asked about, the lattice as
  `parent(child, parent)` lines from `Cap_lattice.hierarchy`, each installed
  dependency, what it needs (the string as audited, and its kind without the
  scope), and the project's grant for it. After the program has answered it
  prints the dependencies whose set is unknown (not installed, not
  analyzable) and the scope note.
- **`forge-march audit-why [--explain] FACTS_FILE`** (`forge/march/cmd_audit.march`,
  `ForgeCmdAudit`) reads the facts file, reads the dependency graph from the
  installed manifests as `forge tree` does, and prints the answer.
- **The rules** (`forge/march/capgraph.march`, `ForgeCapgraph`):

  ```
  [direct]     reaches(X, Y) :- depends(X, Y).
  [transitive] reaches(X, Z) :- depends(X, Y), reaches(Y, Z).
  [parent]     under(K, P) :- parent(K, P).
  [ancestor]   under(K, A) :- parent(K, P), under(P, A).
  [exact]      exact(P, C) :- root(R), reaches(R, P), needs(P, C, K), asked(K).
  [wider]      wider(P, C) :- root(R), reaches(R, P), needs(P, C, K), asked(Q), under(Q, K).
  [part]       part(P, C)  :- root(R), reaches(R, P), needs(P, C, K), asked(Q), under(K, Q).
  ```

  The paths under each answer come from `ForgeDepgraph.why`. `--explain` runs
  the same rules with one recorded derivation per fact and prints
  `Datalog.explain` for each answer.

The lattice goes over as facts, not as a copy in March, so there is one
source for it: `lib/caps/cap_lattice.ml`.

## Decisions

- **A flag, not a new command.** The question is about the audit's data, and
  `--inferred` applies to it unchanged.
- **Exit 0 whatever the answer.** It is a query, not a gate.
- **Unknown is never "holds nothing".** A dependency that is not installed or
  not analyzable is listed after the answer.
- **No scope in the question.** `--why 'IO.Network(x)'` is refused. Whether a
  scoped capability covers another is the compiler's scope code; the rules
  work on kinds, and each answer shows the scope the dependency declares.
- **No OCaml fallback.** The only Datalog engine is the March one. Without
  `forge-march` the flag reports that the program is missing, like
  `forge tree --cycles`.
- **The existing audit output is unchanged**, so a released forge, which does
  not ship `forge-march` yet, behaves as before.
- **The program checks the two walks agree.** forge names the dependencies it
  read; the program refuses to answer if its own graph lacks one of them.

## Test

`forge/test/test_audit_why.ml`, four cases, on projects it writes to disk and
the real `forge` and `forge-march`:

1. 31 projects (one by hand, 30 generated: cycles, cycles through the project
   itself, missing dependencies, grants, scoped needs, an FFI root), every
   capability asked of the first and five of each other. The whole of stdout must equal a reference worked out the plain
   way: a closure over the generated edges, `Cap_lattice.cap_subsumes`, and
   `Deptree.why` for the paths. The test requires that enough questions have
   an answer, a part, a wider need and more than one path.
2. `--explain` on 8 projects: the same answers, each proof starts with the
   fact asked for, and its `depends` steps are real edges that lead from the
   project to the package.
3. The facts file: escapes, the kind of a scoped capability, a dependency
   that is not installed is left out, and one `parent` line per lattice edge.
4. What is refused, by forge (unknown capability, a scope, bad flag
   combinations, no `forge-march`) and by the program (a line it does not
   understand, no capability, two capabilities, a package its graph lacks, an
   unreadable file); and that an escaped field is printed unescaped.

Deliberate breaks of the rules, the renderer and the OCaml side each fail the
test; the list is in the commit message.

## Not verified

- `--inferred` is not in the test (it needs a `march` toolchain on `PATH` and
  takes seconds per dependency). It was run by hand on one project, with an
  empty and a non-empty answer. It takes the same path after collection, and
  collection is the code `forge audit --inferred` already runs.
- The full `@forge/test/runtest` alias was not run through dune; the test
  binaries it runs for forge were run directly.

## Deliberate breaks

Each fails the test. Rules: no `[ancestor]`, no `[transitive]`, `wider` with
`under` reversed, `exact` without the reach premises (caught by the proof
check), `part` with an extra premise, the answers without `wider`. Renderer:
the wider wording, the grant, the order of a package's needs, parts not
separated, the singular, the `\t` escape, the check that the graph has every
package, paths for the first package only, a second `asked` accepted. OCaml
side: the kind of a scoped capability, a lattice without its lower edges, the
missing dependencies not reported, a dependency that is not installed listed
as known, no grants, an unknown capability accepted, no scope note.

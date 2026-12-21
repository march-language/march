# Incremental compiler: a one-line edit should compile in under a second

**Filed:** 2026-12-02. Plan: `specs/plans/incremental-compiler-plan.md`. Numbers:
`specs/plans/incremental-codegen-cas-baseline-4.md` §12–§15.

**Goal.** A body-only edit to one function in a forgepm-sized app (about 80 000 lines with its
dependencies) compiles in under 1 s, from saving the file to a linked binary or the first test
running, with a warm resident compiler at `--opt 0`. Today, with March #1390 and the package
renames, `forge build` after a one-line edit on forgepm takes about 38 s.

**Why it's one item.** Every stage but the link scales with the program, not the edit, so no single
fix gets there. The plan's phases are the work; each lands on its own and is filed as its own todo
when it starts. This file stays open until the target is met or dropped.

## Next actions, in order

**Schedule (2026-12-21):** `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` orders the
work below into parallel lanes and work packages. It supersedes this list's order, not its content.

1. **Phase 0, the cheap fixes** (already filed):
   - `specs/todos/2026-12-02-forge-check-cache-needs-zero-warnings.md`
   - `specs/todos/2026-12-02-forge-build-typechecks-twice.md`
   - `specs/todos/2026-12-02-refinement-fixed-cost-per-compile.md`
   - `specs/todos/2026-12-02-stdlib-shadowing-disables-typecheck-cache.md`
   - `specs/todos/2026-12-02-atom-table-reference-scan.md`
   - `specs/todos/2026-12-02-stdlib-env-cache-key-hashes-whole-ast.md`
   - a forgepm corpus in `scripts/compile-time-bench.sh`, with the plan's edit kinds (body-only,
     signature, type layout), measured for `forge build` and `forge test`.
2. **Three audits, one session each, before committing to Phases 4–6** (plan §8). They turn the
   plan's low-confidence estimates into numbers:
   - **Typecheck:** time each whole-program sub-pass on forgepm (pass 1, pass 2, the capability
     fixpoint, capture analysis, nominal computation, grant checks); list every mutable field of
     `Typecheck.env` and every module-level table in `lib/typecheck` with how it would be scoped.
   - **Order dependence:** check modules in dependency order behind a scratch switch; run the test
     corpus, forgepm and its dependencies; classify every program whose result changes.
   - **TIR:** time each pass on forgepm; mark it per-function, per-call-group or whole-program, with
     what it reads beyond the function.
3. **Phase 1, per-module objects on disk**, can start alongside the audits: the emitter split,
   per-unit numbering of locals, labels and globals, and the object store keyed on each unit's IR
   text.

## Open decisions (plan §9)

- Whether dev builds may restrict cross-function inlining (recommended), at some run-time cost.
- Dependency-ordered typechecking changes what some programs infer; a language decision once the
  audit shows which.
- Whether a package's public functions should need type annotations. 96% of depot's and 91% of
  forgepm's have none today.
- One resident process for builds and the LSP, or two.

## Known blocker for measuring

Current `main` rejects forgepm, conduit 0.2.0 and bastion 0.7.0 under ocap phase 8c-2 (#1388,
"dependency code gets the same signature errors, no warning period"). Until those packages are
migrated, forgepm timings need a compiler from before that change.

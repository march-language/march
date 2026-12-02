# ocap phase 8c-2: a bare arrow in a public signature captures nothing (2026-12-01)

Plan: `specs/plans/2026-11-29-ocap-p8c-public-signatures-plan.md`, section "8c-2: the breaking
half" (approved 2026-12-01). Design: `specs/2026-11-11-ocap-capture-checking-design.md` §8.1,
§11. The non-breaking half is `specs/progress/2026-11-30-ocap-p8c1-written-signatures.md`.

## What it does

- **Bare means `()`.** In a public `fn`'s *written* parameter and result types, an arrow, or a
  data type that holds function values, written without `needs` is the set `()`. A written
  type variable stays parametric; an unannotated parameter or result stays inferred; private
  functions are unchanged. A set at the end of a chain of arrows covers the chain
  (`a -> b -> c needs c1`), and a bare position nested under a written set takes that set
  (`List(a -> b) needs c`); an arrow's argument side does not inherit. `needs IO` covers
  everything, including an untracked reach.
- **Rule 2 at a bare parameter** (`capture_into_pure`, new): passing a function that captures
  something. The message names the parameter and callee, says what the argument captures and
  why, and prints the callee's declaration.
- **Rule 3 at a bare result** (`capture_exceeds_signature`): returning a value that captures
  through a bare result type.
- **Rule 4** (`capture_unlisted_call`, new): a public function whose body runs a parameter's
  capture variable must list it in its clause (`... needs c do`).
- **Machine fixes.** Each finding carries a fix that `forge fix` applies: a capture variable
  on the parameter (`c`, `c2`, …, skipping names the header uses) and in the clause where the
  body runs it, as one edit per callee so the fix verifier sees a consistent result; a result
  written as `(T needs S)` with the inferred set (several elements parenthesised, parameter
  variables by name). A fix is offered only in the diagnostic's own file; a call into another
  file's function gets help text. `render_fix_block` shows two edits on one line as one
  before/after pair.
- **Dependency code warns** for one release: in a file that belongs to a granted package
  (`Dep_grants.package_of_file`) or whose nearest `forge.toml` differs from the entry file's,
  and at a call site held to such a package's signature, the three rules are warnings with the
  same message and fix.
- **Generated code is exempt**: a function whose name's span is a `<...>` file (`<none>`,
  `<control>`, `<work-entry>`, `<topology>`, ...: protocol step functions, derived impls,
  topology wiring, work-entry adapters) has no written signature to check.
- **The stdlib is migrated** (53 files) by `scripts/capture-migrate.py`, which runs the
  pass in migrate mode (`MARCH_CAPTURES=all MARCH_CAPTURE_MIGRATE=1`, printing each fix as a
  `[capture-fix]` NDJSON line) and applies the fixes until none is left. It works on a project
  too (`--stdlib DIR`).
- **Refinement checking reads through capture sets.** `Refine_abstract.erase_capture_sets`
  drops `TyNeeds` from every signature before the refinement pass, so `List.filter`'s
  `pred : a -> Bool[p] needs c` still carries its abstract refinement.

## Migrated in the same change

Test fixtures that used a bare arrow to mean "inferred": the capture-oracle review fixtures,
`test/cap_conformance/` (22 fixtures, 16 by `forge fix`, plus `deps/gate` and `deps/crew`),
`test/errors/cap_ceiling_6.march`, and cases in `test_compiler.ml`, `test_portable.ml` and
`test_captures.ml`. Error goldens changed only by the merged fix rendering and one added "why"
line.

## Tests

`test/test_captures.ml`: group "bare signatures" (25 cases: rejects and accepts per rule, data
types, type variables, unannotated parameters, scoped callbacks with a variable, chains of
arrows, `forge fix` round trips including a set of several scopes) and group "dependency code"
(a dependency's findings warn, a call held to a dependency's signature warns, the entry
package's are errors). Each was shown red with its change undone. New golden cases for
`capture_into_pure` and `capture_unlisted_call`, and explain pages for both.

## Shared seed envs

Running the pass on every public signature that can hold a function exposed an old leak:
`fn_row_bodies` appends a function's bodies, and a seed env shared by many checks (the LSP's
cached stdlib env, `march test`'s files, `test_properties`' stdlib seed) kept every earlier
check's bodies. The capture pass walked them all, so each check was slower than the last; the
macOS property step went from about 6 minutes to its 20-minute timeout. A seeded check now
copies the table (`check_module_core`, and the LSP's `Typecheck_cache.derive`), and
`test_properties` records its stdlib files as the stdlib's (`note_stdlib_decls`), as every
other loader does. Regression test: captures "a shared seed env collects no earlier check's
bodies" (red without the copy: 3 bodies expected, 7 held).

## Lemma manifest

The stdlib migration changes the text of files that 48 shipped lemmas reach, so their digests
in `stdlib/lemmas.verified` went stale and every check proved them again: the z3
crash-mid-run test met those proofs first and timed out instead of reporting the crash, and
the refinecheck job ran past its limit. Regenerated with `scripts/gen-lemma-manifest.sh`; the
same 128 lemmas prove, only the 48 digests changed.

## Refinement inference over migrated folds

`--refine-infer`'s fold-accumulator kind (K7) matched the stdlib's `fold_left`/`fold_right`
callback as a bare arrow, and its probes and before/after walk read the declarations
unerased, while the checker erases capture sets first (`Refine_abstract.erase_capture_sets`).
After the migration (`f : (b, a) -> b needs c`) no accumulator was proposed, and an applied one
did not re-check as predicted. The slot finder looks callees up erased, and the oracle's
`prepare` and the driver's snapshot walk erased declarations; the slots themselves still come
from the unerased tree, so a spliced edit never drops a written set. Covered by the existing
refinecheck groups `infer-accumulator` (F1) and `infer-vocab-oct` (K7 cases 23, 24, 25, 28),
red on the branch before this change.

## Left open

- Callers still use the inferred scheme: `specs/todos/2026-12-01-ocap-callers-see-written-scheme.md`.
- Written sets on interface methods: `specs/todos/2026-12-01-ocap-interface-method-written-sets.md`.
- No fix for an arrow inside a type argument, and `List(a -> b needs c)` does not parse:
  `specs/todos/2026-12-01-ocap-fix-for-arrow-in-type-argument.md`.
- The handle-borrow rule is still a warning: `specs/todos/2026-11-25-ocap-p8c-handle-borrow-rule.md`.

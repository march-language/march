# Capability narrowing: `forge audit --narrow` and `wide_needs`

Two reports of authority wider than the code uses.

**`wide_needs`** (`check_module_needs`, check 2b, `lib/typecheck/typecheck_caps.ml`): a hint beside
`unused_needs`. It compares a `needs` entry that has narrower kinds under it with what this module is known
to use: signatures, body builtins, externs, imports, functions' own `needs` clauses, and the transitive
closure of every key the module owns (functions, impl methods, actor handlers, defaults, bindings). It does
not use check 2's loose test ("some module requires it"). It is silent for a module with `main`, tests, an
`app` or a `protocol`, for a scoped entry, for a body with `restrict` or `mock`, and while an import is not
analysed yet. Measured on `forge/march`: with every `needs` widened to `IO`, 17 of 18 modules got their exact
line back, one got a line with an extra capability it reaches through another module, and the rewritten
program compiled.

**`march caps --reach PACKAGES FILE...`**: `check_dep_grants` with `Dep_grants.reach_only` set. PACKAGES has the
grants file's format, so package ownership is decided as for a real grant, and the walk is the one the check
uses; the verdict step is replaced by `record_reach`. A normal build passes no such file, so nothing about it
changes. Test bodies have no key in the capability tables; in this mode `add_test_keys` gives each one.

**`forge audit --narrow`**: `forge/march/narrow.march`, in March. Plain list code: there is no recursion for
Datalog to do, because the compiler has already done the walk.

**`--apply`** (`ForgeNarrow.apply`): the proposals go into forge.toml and the project's wide `needs` lines are
rewritten, then `forge check` and a second `--reach` (which typechecks the tests) must pass, or every file is put
back. `march caps --reach` prints the compiler's own fix for each wide line (`edit` rows), so there is one rule for
what the narrower line says. `forge/march/edit.march` finds a grant's bytes in forge.toml; the result is read back
and every other dependency and grant must be unchanged. A grant that is too small is never widened, since that
is a person's decision.

A package that only a dependency lists was reported among the project's own modules (the compiler calls a file
the project's when no granted package holds it). `is_own` now asks for the nearest forge.toml; `--apply` would
have edited that package.

What was dropped from the first plan, and why: comparing a dependency's declared set with its inferred set
says nothing about what THIS project reaches, and a grant proposed from declared `needs` is as wide as they are.

An actor is also keyed under a flat name with no module (`Topology__Anchor`), which reads as the entry
module's own; check 2b counts only the actors the entry module declares. Before that, every entry module was
told to keep the standard library actors' capabilities.

The hint is dropped for a file of a dependency (`user_diag` in `bin/main.ml`, `Stage_typecheck.in_dependency`):
the line to narrow is not the app author's. The package's own build shows it.

Tests: `forge/test/test_audit_narrow.ml` (generated projects: equal to a reference, accepted by `forge check`,
refused with one entry less; one fixed project per rule), `test_cap_wide_needs`, `test/errors/wide_needs_*`.

Found on the way: the grant check does not look at test bodies
(`specs/todos/2026-12-27-dep-grant-check-skips-test-bodies.md`).

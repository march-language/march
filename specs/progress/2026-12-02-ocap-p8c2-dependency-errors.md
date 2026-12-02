# ocap 8c-2: dependency code gets the same errors, no warning period (2026-12-02)

Follows `specs/progress/2026-12-01-ocap-p8c2-bare-arrows.md` (PR #1385). That change made the
three written-signature rules (`capture_into_pure`, `capture_exceeds_signature`,
`capture_unlisted_call`) errors in the stdlib and the entry package, but warnings for one
release in a dependency's code and at a call held to a dependency's signature (plan
`specs/plans/2026-11-29-ocap-p8c-public-signatures-plan.md`, Q2 and Task C). No release
shipped that grace period (latest tag v0.8.1, 2026-12-01), and the owner chose to drop it.

## What changed

- `lib/typecheck/capture.ml`: `report` no longer demotes the three rules to warnings by file;
  its `?decl_file` argument (the callee's file at a rule-2 call site) is gone. The one
  remaining warning-by-design, `capture_borrow_escape`, and the migrate-mode report are
  unchanged.
- `Typecheck_builtins.file_is_dependency`, `entry_file` and the `forge.toml` root lookup
  behind them had no other reader and are removed, with the driver's three assignments of
  `entry_file` (`march test`, `march check`, the default path).
- A dependency that has not migrated now fails to compile with the same message and machine
  fix. `forge fix` run on the dependency's package applies it.

## Tests

`test/test_captures.ml`, group "dependency code", against two packages with their own
`forge.toml` (the dependency on `MARCH_LIB_PATH`):

- the three warning tests now expect exit 1, the slug, and no `WARNING` (a dependency's
  findings, a call held to a dependency's signature, and the same under `march check`);
- new: a dependency whose only finding is a bare result arrow returning a capturing closure is
  `capture_exceeds_signature`, an error in `dep.march` that prints the fix (`(Int -> Int needs
  IO.Console)`, shown as a "possible fix" for this rule, as on main);
- new: `forge fix` run on that dependency writes the set, and the entry then checks clean.

The four error-expecting cases were red on main before the compiler change (exit 0 with
warnings); the `forge fix` case passes on both, as the fix was already carried by the warning.

## Fixtures migrated

Two conformance dependencies still had bare callback parameters, which had only warned:
`test/cap_conformance/deps/gate` (`run_cb`, `run_cb_then_probe`, `bounce`) and
`deps/crew` (`task_of`) now write `f : ... needs c` and list `c` in the clause. The capture
oracle's conformance-corpus case (`capture_oracle` 11, Slow) caught it.

## Docs

CHANGELOG's `[Unreleased]` 8c-2 entry, `specs/lang/capabilities.md` (regenerated
`docs/capabilities.md`), the design's §15 and the plan's Q2 and Task C now say dependencies get
the same errors.

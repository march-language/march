# `forge build` typechecks the whole program twice

**Filed:** 2026-12-02. Measured on forgepm in `specs/plans/incremental-codegen-cas-baseline-4.md` §12.

`forge build` runs `march check` over every file in `lib/`, then `march --compile` on the entry.
Both typecheck the whole program, and `check` also lowers it twice for allocation contracts and
the capability ceiling. On forgepm even a fixed check (see
`specs/todos/2026-12-02-march-check-resolves-imports-per-file.md`) would cost ~20 s on top of a
26 s compile. The check exists because the compile only sees what the entry reaches.

Options: let `--compile` check every file on the project's own `lib/` path (not dependencies)
and report like `check` does, so forge needs one call; or run the two concurrently; or skip the
check when the compile's own diagnostics cover the same files. Decide after the per-file parse
fix lands, with new numbers.

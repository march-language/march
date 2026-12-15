# `[P4]` No check that the bundled spec-search snapshot is fresh (2026-12-14)

Split from `specs/progress/2026-12-14-spec-search-bundled-docs-stale.md`.
`.claude/skills/spec-search/docs/` and `spec-search.db` are a manual snapshot of
specs/lang, specs/impl and specs/features, rebuilt by `scripts/build-spec-index.sh`.
Nothing notices when it drifts: it was months behind before the 2026-12-14 refresh.

What to do: a doc-lint check (like Check F for `docs/`) that compares each snapshot
file under `docs/` with its source under `specs/` and fails, or warns, when they
differ, with "run scripts/build-spec-index.sh" as the fix.

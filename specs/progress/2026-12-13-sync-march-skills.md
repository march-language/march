# The user-facing skills are published to march-language/march-skills and kept in sync

Done 2026-12-13. The skills under `.claude/skills/` were only on GitHub as files inside this
repo, so nobody could install them without cloning the compiler. The six that help anyone
writing March (`march-lang`, `march-test`, `march-docs`, `forge-search`, `forge-add`,
`spec-search`) now live in the public plugin repo
[march-language/march-skills](https://github.com/march-language/march-skills) (plugin `march`,
marketplace `march-skills`). The compiler-only skills (`march-debug`, `compiler-rc`,
`compiler-builtin`, `steward`) stay here: they depend on this repo's scripts.

This repo stays the source of truth. `scripts/sync-march-skills.sh <checkout>` copies the six
skills into a march-skills checkout (exact copy, deletions included), rebuilds the spec-search
index from this commit's `specs/lang`, `specs/impl` and `specs/features` straight into it
(`scripts/build-spec-index.sh` now takes `SPEC_SEARCH_DIR`), and sets the README's
synced-from line. The rebuilt `spec-search.db` always differs byte-wise (it records its build
commit and date), so when nothing but it and the README line changed the script puts both
back and reports `unchanged`. `.github/workflows/sync-march-skills.yml` runs it after each
merge touching those paths and pushes with a deploy key (`MARCH_SKILLS_DEPLOY_KEY`; setup in
the workflow's header comment). A missing key fails the job.

The rebuild matters: this repo's own committed index was built from `6023f4c` (2026-11-11),
151 spec commits behind `main`, and the first sync publishes a current one. Refreshing this
repo's copy is still a manual `scripts/build-spec-index.sh`.

Checked by hand against a scratch clone: first run `changed` (the stale index docs), an
immediate re-run `unchanged` with a clean tree, a file present only in the destination is
deleted, and a source skill edit makes `--check` exit 1.

# The docs bots open pull requests

Since 2026-12-22 `main` requires CI's checks, so it rejects a direct push (GH013). Every
run of `gen-browser-repl.yml`, `sync-docs-search-index.yml` and `gen-stdlib-docs.yml`
that had something to publish failed after that, and march-lang.org kept its old REPL,
search index and stdlib pages.

## Fixed (2026-12-28)

All three now call `scripts/bot-pr.sh`, which commits the generated files to the bot's own
branch (`bot/browser-repl`, `bot/search-index`, `bot/stdlib-docs`), force-pushes it, and opens a pull
request, or updates the open one. A person merges it.

A pull request opened with `GITHUB_TOKEN` starts no workflow, so its required checks
would never report. The script runs `scripts/docs-only-checks.py`, which passes them
only when `ci.yml` ignores every changed file. `docs/pagefind/**` was already ignored;
the generated files under `docs/assets/` were added to `ci.yml`'s `paths-ignore`, since
no job reads the committed copies.

`docs/docs/stdlib/**` joined that list as well. One CI step read those pages,
`check-doc-try-it.js`, so `gen-stdlib-docs.yml` now runs it on the new pages before it
proposes them. It no longer regenerates the search index: merging its pull request
starts the index bot.

`doc-lint` still rejects `docs/pagefind/` in any pull request but the bot's.

Test: `scripts/test-bot-pr.sh` (CI: doc-lint), with a local remote and a fake `gh`.

The first run that updated an open pull request pushed its commit and then failed before
passing the checks: the OCaml setup action exports `CLICOLOR_FORCE=1`, `gh` then colours
its JSON even into a pipe, and `docs-only-checks.py` could not parse it. The script now
turns that off for its `gh` calls, and the test runs with it on.

## Not covered

- The repository setting "Allow GitHub Actions to create and approve pull requests" must
  be on. The script names it when GitHub refuses.
- The nightly compares the committed stdlib pages with fresh ones, so it stays red after
  a stdlib change until the bot's pull request is merged.

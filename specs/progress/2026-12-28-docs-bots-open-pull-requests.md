# The browser REPL and search index bots open pull requests

Since 2026-12-22 `main` requires CI's checks, so it rejects a direct push (GH013). Every
run of `gen-browser-repl.yml` and `sync-docs-search-index.yml` that had something to
publish failed after that, and march-lang.org kept its old REPL and search index.

## Fixed (2026-12-28)

Both now call `scripts/bot-pr.sh`, which commits the generated files to the bot's own
branch (`bot/browser-repl`, `bot/search-index`), force-pushes it, and opens a pull
request, or updates the open one. A person merges it.

A pull request opened with `GITHUB_TOKEN` starts no workflow, so its required checks
would never report. The script runs `scripts/docs-only-checks.py`, which passes them
only when `ci.yml` ignores every changed file. `docs/pagefind/**` was already ignored;
the generated files under `docs/assets/` were added to `ci.yml`'s `paths-ignore`, since
no job reads the committed copies.

`doc-lint` still rejects `docs/pagefind/` in any pull request but the bot's.

Test: `scripts/test-bot-pr.sh` (CI: doc-lint), with a local remote and a fake `gh`.

The first run that updated an open pull request pushed its commit and then failed before
passing the checks: the OCaml setup action exports `CLICOLOR_FORCE=1`, `gh` then colours
its JSON even into a pipe, and `docs-only-checks.py` could not parse it. The script now
turns that off for its `gh` calls, and the test runs with it on.

## Not covered

- The repository setting "Allow GitHub Actions to create and approve pull requests" must
  be on. The script names it when GitHub refuses.
- `gen-stdlib-docs.yml` still pushes to `main` and still fails. `ci.yml` reads its pages,
  so its pull request needs a real CI run, which `GITHUB_TOKEN` cannot start.

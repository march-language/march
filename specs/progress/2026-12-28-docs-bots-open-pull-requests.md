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

The bots built from the commit that triggered the run. #1729 and #1730 conflicted: each
run had waited in the queue while the same bot's previous pull request was merged, so
both changed the same generated files. All three workflows now check out `main` as it is
when the job starts.

## Not covered

- Merging a bot's pull request while that bot is running can still leave its next one
  with a conflict. Running the workflow again rebuilds it.

- The repository setting "Allow GitHub Actions to create and approve pull requests" must
  be on. The script names it when GitHub refuses.
- `gen-stdlib-docs.yml` still pushes to `main` and still fails. `ci.yml` reads its pages,
  so its pull request needs a real CI run, which `GITHUB_TOKEN` cannot start.

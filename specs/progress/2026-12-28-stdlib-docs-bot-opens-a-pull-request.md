# The stdlib docs bot opens a pull request

Logged 2026-12-28.

`gen-stdlib-docs.yml` still pushed its pages to `main`, which has rejected direct pushes
since 2026-12-22. Every run after that failed, and march-lang.org kept its old stdlib
pages. `2026-12-28-docs-bots-open-pull-requests.md` fixed the other two bots and left this
one, because `ci.yml`'s `browser-repl` job reads the pages: its pull request would have
needed a real CI run, which `GITHUB_TOKEN` cannot start.

**What changed**

- `browser-repl` makes one check on the pages, `scripts/check-doc-try-it.js`. The workflow
  now builds the in-browser REPL and runs that check on the new pages itself.
- `docs/docs/stdlib/**` is in `ci.yml`'s `paths-ignore`, so `scripts/bot-pr.sh` can pass
  the required checks when a pull request changes only those pages. A change that also
  touches any other file CI reads still runs everything.
- The workflow opens its pull request from `bot/stdlib-docs`. It no longer regenerates the
  search index: merging the pages starts `sync-docs-search-index.yml`, which does.

**Still needs a person**

- All three bots need the repository setting "Allow GitHub Actions to create and approve
  pull requests". It was off on 2026-12-28.
- `march-lean-dispatch.yml` needs the `MARCH_LEAN_DISPATCH_TOKEN` secret
  (`specs/todos/2026-08-10-march-lean-oracle-out-of-sync.md`).

> **Closed 2026-12-13.** Both open bullets are what dependency grants do, as the note below
> predicted: a `grant` in `forge.toml` is a per-dependency budget, and it limits every function
> the package defines, so module B of a package reaching module A's `IO.FileRead` is checked
> against the package's grant, not only A's own `needs`. Phase 6:
> `specs/progress/2026-11-22-ocap-p6-grants.md`; nested grants: #1484. The text below is the
> todo as it stood.

# `--cap-strict` capability ceiling — remaining follow-ups

> **Note 2026-11-22.** Object-capability phase 6 replaces this: dependency grants (design §10): a per-dependency `grant` in `forge.toml` is a limit around every function the dependency defines, which is both open bullets here. Phase 6 has not landed (`specs/todos/2026-11-22-ocap-phase-6-dependency-grants.md`). Do not fix this against the old mechanism; close it with that phase.

Shipped 2026-08-04: `--cap-strict`, per-module attribution, and the three
items closed below. See `specs/progress/2026-08-04-cap-ceiling-strict.md`.

## Closed 2026-08-04

- **`println` not tripping Check 1b — root-caused and fixed.** It was never
  about `println`. `prelude.march` is unwrapped into GLOBAL scope, so its
  declarations are prepended to the ENTRY module's decl list. Check 1b dedups
  its body scan to one `(capability, span)` pair and keeps the FIRST, so any
  capability prelude also uses got a *prelude* span — which the driver's
  `is_user_file` filter then discarded. The warning was generated and thrown
  away.

  Scope, measured rather than assumed: `println`/`print` are the ONLY
  cap-bearing builtins prelude calls, so in practice this only ever hid
  `IO.Console`. Filesystem, network and process warnings were never
  suppressed, and the same code inside a nested module or actor handler
  warned correctly — which is why the three existing enforcement tests
  passed. The mechanism is general, so any future prelude addition would have
  suppressed a real warning silently. Fixed by `Typecheck.stdlib_source_files` +
  `span_is_stdlib`, filtering stdlib-sourced uses out of the body scan.
  Default-build warnings are now a faithful preview of what `--cap-strict`
  demands. Two test fixtures needed `needs IO.Console` added — the migration
  burden is real and immediate.

- **`ECallPtr` witness hunt — no witness found, and there is a reason.** The
  atom scan added with `--cap-strict` catches a capability at the point its
  name is *mentioned*, not where it is invoked. Tried and all attributed
  correctly: builtin returned from a branch as a function value; builtin
  stored in a `Cons` cell, pattern-matched out, and called through a function
  parameter. A capability must be named somewhere to be obtained, and every
  naming site is an atom position. `Cap_ceiling.Unattributed` remains as a
  fail-closed backstop with no known trigger — worth revisiting if
  reflection, dynamic module loading, or runtime-provided closures ever land.

- **`forge cap inspect --strict`.** Binaries now carry a second per-module
  channel, `__march_capdecl_<CAP>__<OWNER>` (what each module declared),
  alongside `__march_capfrom_` (what it was measured to use). The ceiling can
  therefore be re-checked on a binary you did not build. Fails closed when
  the attribution channel is absent rather than reporting a clean ceiling for
  a binary whose ceiling cannot be read.

## Open

Trimmed 2026-09-09: two bullets that used to sit here are done. "`--cap-strict`
is compile-only, not available to `--check`" was resolved by PR #299 ("run the
capability ceiling under march --check", `2fb3a0a5`) — confirmed live,
`bin/main.ml:1843-1844` now sets `cap_strict_ceiling := !cap_strict &&
(!do_check || !check_json)`. "No migration autofix" was resolved — `forge fix`
now exists as a real top-level command (`forge/bin/main.ml:216`,
`forge/lib/cmd_fix.ml`) that generically applies `FInsert`/`FDelete`/`FReplace`
fixes from `--check-json`, including the `needs` autofix this bullet asked
for. The two remaining bullets below are still open.

- [ ] **Per-dependency capability budgets in `forge.toml`** — the original
  motivation, now unblocked on both sides: attribution names the module and
  the ceiling proves the module stays inside its declaration, verifiable from
  source or from the artifact. What remains is the module→package mapping,
  which `forge/lib/cap_package.ml` already computes from source. Design note
  from the earlier analysis: check budgets against *reachability*, not
  against the dependency's declared package set — the latter is stricter than
  reality and would train people to widen budgets until they mean nothing.

- [ ] **Ceiling checking is per-module, so a package can still launder
  authority internally.** Module A of a dependency may declare
  `needs IO.FileRead` legitimately while module B calls A. Both stay inside
  their own ceilings; the package as a whole holds the capability. This is
  correct behaviour for the module rule, but it means "which package can
  touch my files" needs the package-level roll-up above, not just the module
  check.

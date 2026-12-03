# `march check`: stop re-parsing the library path once per file — plan

**Date:** 2026-12-02
**Todo:** `specs/todos/2026-12-02-march-check-resolves-imports-per-file.md` (never committed; landed
straight as `specs/progress/2026-12-02-march-check-resolves-imports-per-file.md`)
**Context:** step S1a of `specs/plans/precompiled-stdlib-plan.md`; numbers from
`specs/plans/incremental-codegen-cas-baseline-4.md` §12 plus the scratch probes below (removed
afterwards; nothing committed). Line anchors are from 2026-12-02. (Both cited plans were added to
the repository after this one landed; the measurements as landed are in the progress file.)

## 1. Problem

`run_check_cmd` (`bin/main.ml:7773`) calls `resolve_imports` once per listed file.
`forge build` and `forge check` list every file in `lib/`. Each call works over the **whole**
library search path, so on forgepm (84 files, 591 discovered files across the app and four
dependencies) one `march check` spends **104 s of 125 s** in parsing and import resolution; one
file alone takes 0.95 s.

Where one call's ~1.1 s goes (probe inside `Resolver.resolve_imports`, `lib/resolver/resolver.ml:358`):

| part | time per call | depends on which file is being checked? |
|---|---|---|
| phase 1: read, parse and desugar all 591 discovered files | 0.39–0.55 s | no |
| reachability: build a reference seed for every discovered file (`ref_seed`) | 0.12–0.14 s | no |
| reachability: seed the entry and walk the queue | ~0.03 s | **yes** |
| phase 2: `find_file`: 242 lookups, 39 of them full scans that re-read every library file looking for a `mod X` line (`file_declares`, `:494-513`) | ~0.5 s | no |
| phase 2: build declarations, the rest | small | yes |

About 95% of each call is work that is the same in every call of one `march check` run.

## 2. Approach: per-file caches inside the resolver

Cache the per-file work in `Resolver`, keyed on the file's content, and leave every per-call
decision as it is. The output of `resolve_imports` (errors, declarations and their order,
`user_files`) stays exactly what it is today, so typecheck order and diagnostics can't change.

### The caches (module-level in `lib/resolver/resolver.ml`)

| cache | key | value | replaces |
|---|---|---|---|
| parsed file | canonical path | content digest, sidecar digest, `parse_march_file_pos` result (`Ok ast` or `Error (msg, line, col)`), and the `desugar_module ~is_entry:false` result for `Ok` | phase 1's parse and desugar; `load`'s parse and desugar (`:568-574`) for explicit imports |
| file facts | same entry | the file's `mod` names (top level, as `file_declares` sees them), `provided_anchor_names`, `ref_seed ~own_decls src`, `has_global_effect_decl` | `file_declares`'s text scan in `find_file`; the per-call seed computation |
| directory listing | per call only | `collect_lib_files dir` | repeated tree walks inside one call; not cached across calls, so a new file is always seen |

**Validity.** An entry is used only when the file's current content digest **and** the digest of
its span-remap sidecar (`March_ast.Span_remap.load_sidecar`, read by `parse_march_file_pos`,
`:211-224`; template-lowered `.march.html` files have one) match the stored ones. Each call still
reads every discovered file to compute the digest (a few MB of plain reads; measure it in step 1).
A path keeps one entry; a new content version replaces the old one, so a long-running LSP process
holds at most one AST per file.

**What stays per call:** `loaded_paths`, `resolved`, `in_progress`, `user_files`, `errors`,
`loaded_srcs`, dependency-grant `claim`s, the reachability queue, `keep`, the sort, and phase 2's
declaration building. These are what make each call's answer depend on its entry, and none of
them change.

**Errors stay per call.** A cached parse failure is reported again on every call exactly as today:
the `[lib] file:line: msg` stderr note in tolerant mode, the positioned error under
`strict_parse`. `load`'s message form (`parse_march_file`, path and line folded in) is derived
from the cached `(msg, line, col)`.

### Why caching desugared ASTs is safe (step 0 confirms each point)

- `desugar_module` is called without an error context in the resolver, so a desugar **error**
  raises `ParseError` (`desugar.ml:450-466`) instead of being recorded. Nothing is cached for a
  call that raised, and the run aborts as today. Warnings are dropped today in this path; still
  dropped.
- Its global state is either reset per call (`Desugar_derive.reset_salt_counts`, the alias table
  via `with_aliases`, `own_check_module`, `expr_err_ctx`) or only feeds **synthetic span numbers**
  (`Desugar._synth_counter`, `Desugar_derive._synthetic_span_counter`). Those numbers must be
  unique within a process, not stable across desugars: a cached AST keeps the numbers it was given
  the first time, and every later desugar still gets fresh ones. In a single `--compile` each file
  is desugared once either way, so compiled output can't move (step 3 checks this).
- **To audit in step 0:** `March_ast.Refine_msg.begin_pass` (called per `desugar_module`), and
  whether any desugar pass reads a process flag that differs between callers
  (`Desugar_actor_names.is_stdlib_file`, test-build flags, environment variables). A flag that
  can differ between two calls in one process goes into the cache key.
- `is_entry` is part of what's cached: the resolver only desugars with `~is_entry:false`, and
  `run_check_cmd`'s own per-file desugar (`is_entry` default) stays outside the cache.

### Expected effect

| | today | after |
|---|---|---|
| one `resolve_imports` call on forgepm | ~1.1 s | ~0.05–0.1 s after the first call (digest reads, entry seed, queue walk, phase 2) |
| `march check` over forgepm's 84 files | 125 s | ~25–30 s: ~5–8 s resolution, then the unchanged 12.5 s typecheck, 6.2 s contracts, 2.5 s cap check |
| `march --compile` of forgepm | resolve-imports ~0.6–0.7 s | ~0.2–0.3 s: one call, but `find_file`'s 39 full scans become lookups |
| LSP | re-parses the library path per analysis | parses each changed file once |

The remaining ~20 s of `march check` (typecheck, two lowerings) is the subject of
`specs/todos/2026-12-02-forge-build-typechecks-twice.md`.

## 3. Rejected for now: one resolve call for all files

Resolving every listed file in a single call would also drop the per-call reachability and
phase-2 work. But `run_check_cmd` builds its program by concatenating each call's result and
keeping the first copy of each module (`bin/main.ml`, the dedup after the per-file loop), so the
declaration order is "file 1's modules, then the new ones from file 2, ...". A single call
sorts globally by search path and depth instead. Declaration order changes typecheck results (the
resolver's own sort comment documents a case: lib before test). Revisit only if the per-call
remainder still matters after this fix; it would need its own diagnostic-equivalence proof.

## 4. Steps

**Step 0 — audit (half a day).** Confirm §2's safety points in the source: everything
`parse_march_file_pos` and `desugar_module ~is_entry:false` read besides the source text, and
what `Refine_msg.begin_pass` resets. Record the result in the PR description. Anything input-like
goes into the cache key.

**Step 1 — the caches (1 day), one PR.**
- The three caches of §2 in `resolver.ml`; `load` and phase 1 go through the parsed-file cache;
  `find_file`'s scan uses cached `mod` names; reachability uses cached seeds and anchors.
- `MARCH_NO_RESOLVER_CACHE=1` turns the caches off, for the equivalence check and for bisecting.
  Not a CAS key input: the output is identical by design, and step 2 is what proves it.
- Measure the digest-read cost on forgepm. If it shows up, add a `(size, mtime)` pre-check before
  hashing, keeping the digest as the deciding test.

**Step 2 — tests (half a day), same PR.**
- Resolver unit tests (next to the existing `resolve_imports` tests, `test/test_compiler.ml:8877-9171`):
  - two calls in one process with different entries give the same results as with the caches off,
    compared with synthetic spans normalised;
  - changing a file's content between two calls is seen by the second call;
  - changing only a span-remap sidecar is seen;
  - a file that fails to parse produces its error on **every** call, both in tolerant mode and
    with `strict_parse`;
  - a file added to a library directory between two calls is discovered.
- **Check-output oracle**: `march check` stderr and exit code, caches on vs `MARCH_NO_RESOLVER_CACHE=1`,
  byte-identical over: forgepm's `lib/` (84 files) and `config/`; each dependency's `lib/`
  (bastion 0.5.0, depot 0.4.0, conduit 0.2.0, march_doc); the repo's forge projects
  (`demo_app/*`, `examples/lab_app`, `examples/topology_app`, `forge/test/fixtures/*`);
  `test/imports/`. Prove it red first: perturb one cached value and see the oracle fail.

**Step 3 — no-regression runs (half a day).**
- `scripts/run-tests.sh` (full), including the LSP suites and `errors`, `test_reports`.
- `scripts/oracle-base.sh ir types`: compiled IR and type results unchanged against the merge base.
- `scripts/determinism-oracle.sh`.
- Timing on forgepm: `march check` over all files, the compile step, and a no-change `forge build`.
  Append the numbers to the baseline file.

**Landing:** todo moves to `specs/progress/` in the same commit; a `CHANGELOG.md` `### Fixed` (or
`### Changed`) bullet: `march check` and `forge build` on multi-file projects no longer re-parse
every library file once per checked file.

## 5. Risks

| risk | guard |
|---|---|
| A desugar input the key doesn't cover, so a stale AST is reused | step 0 audit; key on source and sidecar digests; LSP staleness tests |
| Synthetic span numbers change the output of a multi-call process (REPL, LSP) | spans only need uniqueness; check-output oracle and LSP suites; one desugar per file per process in `--compile`, verified by the IR oracle |
| Memory in long-running processes | one entry per path, replaced on change; measure LSP RSS on forgepm before and after |
| A per-call side effect that was hidden inside parse or desugar | the oracle compares full stderr, not just exit codes |
| `forge check` / `forge build` caching layered on top behaves differently | they run `march check` as a subprocess; nothing they see changes besides time |

## 6. Effort

About 2½ days: half a day of audit, a day for the caches, a day for tests and the no-regression
runs, in one PR.

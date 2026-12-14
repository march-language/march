`[P2]` Adding one function changes the hot-reload impl hashes of many unrelated functions.

Found by the forgepm validation of runtime slot registration (2026-12-07): adding a single
`pfn` to forgepm changed the impl hashes of about 45 functions that do not call it. The count
depends on the edit; rebuilding the same source gives identical hashes, so it is not
nondeterminism between runs. Pre-existing (`hr_slot_hashes`, `bin/main.ml` ~2070-2147). Each
spurious change makes a hot deploy activate (and redeploy callers of) code that did not change,
and can push a small edit past the 256-function batch limit.

Hypothesis: the canonical form renames the type variables that `Pp.string_of_fn_def` prints,
but the CAS serializer writes raw types, including typechecker fresh-variable ids the printer
never shows (`'_64419` versus `'_64420`); one more function shifts the fresh-id counter. The
pre-optimisation fallback path in `hr_slot_hashes` is the second suspect.

Repro: build two `--compile-so --hot-reload` images whose sources differ by one `pfn`, and diff
the name/hash columns of their manifests. A `scripts/determinism-oracle.sh` mode that adds a
function and asserts the other hashes stay put would pin the fix.

## Fixed 2026-12-13

Reproduced with a 40-line module (the fixture of `test/test_hcr_hash_stability.ml`): one
function added at the top moved the manifest line of 7 others. Two causes, and the
hypothesis above was half of it.

1. **Type-variable ids.** As guessed, but in two places. `hr_slot_hashes` renamed the
   variables it found in the pretty-printed definition, which misses types the printer
   does not show. And the signature hash (the manifest's third column and `tsig=`) was the
   raw `Hash.hash_fn_def` sig hash with no renaming at all, so every lifted lambda and
   drop glue with a residual variable in its signature (`$lam0_count$apply$0_count`,
   `__drop$List_V0`) moved. Fix: the renaming is now in the serializer.
   `Serialize.serialize_fn_def`/`serialize_fn_sig` take `~canon_tvars:true`, under which
   `write_ty` writes a variable as its order of first appearance. Every type the
   serializer writes goes through `write_ty`, so none escapes. `hr_canon_type_sigs`
   (`bin/main.ml`) builds the hot-reload copy of the signature hashes with it. The RPC
   registry keeps the raw hashes: two nodes must agree on those whether or not either was
   built with `--hot-reload`.

2. **Panic sites.** This was the larger part and not in the hypothesis. Lowering puts
   `__panic_site(file, line, col, end_col)` before each `panic`/`todo`/`unreachable`, so
   the line number is a literal in the body, and every function below an edit that can
   panic got a new impl hash. Fix: `~canon_sites:true` writes the three numbers as 0 in the
   hot-reload hash (the file name stays). The emitted code is unchanged; only the identity
   ignores the position.

   Cost, documented in `docs/hot-code-reload.md` ("Current limitations"): a function that
   is not redeployed keeps the position it was built with, so its panic can report the
   line it had in the source it was last deployed from.

The pre-optimisation fallback path (the second suspect) uses the same `canon`, so it is
covered. Not changed: the `where` string of an `Authority.restrict` layer
(`lower_restrict`, `file:line`) is still in its layer function's hash; a restrict below an
edit still shows as changed. Filed as
`specs/todos/2026-12-13-hcr-restrict-layer-line-in-hash.md`.

The hashes of functions with a type variable in the signature change once with this
compiler (the canonical numbering is new for the signature column).

Test: `hcr_hash_stability` in the compiler suite. It builds the fixture three times
(base, one function and a comment added above, one string edited) and compares manifest
lines without their `callers:` field. Without the fix it reports 7 moved lines. The third
build checks the comparison can see a change: only `boom` moves.

Oracle: `scripts/ir-oracle.sh` covers no `--hot-reload` build, and the change is inert
without that flag (`canon_tvars`/`canon_sites` default to false; `hr_canon_type_sigs`
returns its input). Not run for that reason.

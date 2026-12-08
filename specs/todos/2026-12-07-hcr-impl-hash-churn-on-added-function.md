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

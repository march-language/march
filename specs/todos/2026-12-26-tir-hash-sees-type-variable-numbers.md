`[P3]` **A function's content hash depends on type-variable numbering**

`lib/tir/lower_types.ml` lowers an unsolved type variable to `Tir.TVar "_<id>"`, where `<id>` is
the typechecker's counter value, and `lib/cas/serialize.ml` hashes the name. So a function's impl
hash, the post-TIR cache key and the `cas_hash` of a hot-reload manifest change when anything
shifts the numbering, with no change to the emitted code:

- any edit to a module that is typechecked earlier (the modules after it get other ids);
- the order modules are typechecked in. The dependency typecheck layer checks dependencies first
  (`specs/features/typecheck-layer.md`): on forgepm 983 of 6,260 impl hashes differ between
  `MARCH_TYPECHECK_LAYERS=0` and the default, while the LLVM IR is byte-identical apart from the
  manifest's hash line.

Cost: post-TIR cache misses and larger hot-reload patches than the source change needs.

Fix: name residual type variables by position within the function (first seen, `_0`, `_1`, ...)
when lowering, or canonicalise them in `Serialize` before hashing. Check with
`scripts/determinism-oracle.sh` and `test/test_hcr_hash_stability.ml`.

# `[P1]` `Map`, `HashMap` and `Enum.uniq` with tuple, list, Option, Atom or Unit keys check but do not compile (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass.

```march
HashMap.get(HashMap.from_list([([1, 2], "a"), (Nil, "b")]), [1, 2])   -- interpreted: Some("a")
Enum.uniq([(1, 2), (2, 1), (1, 2)])                                   -- interpreted: [(1, 2), (2, 1)]
```

A plain `Map` with `(Int, Int)` keys and a `<` comparator fails too, and so does
`Enum.uniq([:a, :b, :a])`.

`--compile` fails: "no `Hash` implementation for type `List`" for List, Option and Atom, and
"ambiguous interface-method call to `hash`" for tuples and Unit. `Enum.uniq_by` and `Enum.frequencies` fail
the same way. `Enum.uniq` is documented for any element type.

Cause: only Int, Float, String and Bool have a `Hash` impl (`builtin_impls` in
`lib/typecheck/typecheck_builtins.ml`, `hash_specs` in `lib/tir/lower.ml`), while the interpreter's
`hash` falls back to OCaml's `Hashtbl.hash`. The typechecker does not object, because the functions
calling `hash(k)` (`key_hash` in `stdlib/map.march` and `stdlib/hash_map.march`) state no `when Hash(k)` constraint.

## Fixed (2026-12-18)

- `Hash` for Unit and Atom is builtin: `builtin_impls` (lib/typecheck/typecheck_builtins.ml)
  and `Hash$Unit.hash` (0) / `Hash$Atom.hash` in lib/tir/lower.ml beside `hash_specs`.
  `Hash$Atom.hash` calls a new runtime function, `march_hash_atom` (runtime/march_extras.c;
  also march_runtime_wasm.c and march_runtime.mjs; registered in llvm_builtins, defun's
  builtin_names, borrow's extern table and js_emit). It mixes a nullary atom's interned
  value (Llvm_ctx.atom_hash: the FNV-1a 64 of the bare name, bit 0 forced on, bit 63 :=
  bit 62) with `march_hash_int`, and the interpreter computes the same from the name.
  A first version hashed the `atom_to_string` rendering with the string hash, but that built
  and freed a temporary String, so the body had an RC op and failed test_eval's perceus test
  "no RC ops for primitives". The exact string hash of the name cannot be recovered from a
  compiled atom (bit 0 is lost), and a generated per-module constant table would also need
  the JIT's cross-fragment registry, so the hash is of the interned value instead: still a
  hash of the name, the same on every backend (JS folded as for every hash), and
  allocation-free. A payload atom (a cell) hashes its rendering in C, the buffer freed there;
  the interpreter hashes the atom's printed form too (lib/eval/eval_builtins.ml), so the two
  agree, except that list, tuple and constructor payloads render differently compiled (the one
  documented exception, specs/todos/2026-12-18-compiled-payload-atom-adt-field-render.md).
- `impl Hash` for 2- to 5-tuples, `List(a)`, `Option(a)` and `Result(a, e)` in
  stdlib/prelude.march, each `when Hash` of its parts. Combine: `acc * 31 + h` as `derive
  Hash` does, but with `acc` and `h` masked to 48 bits first (`int_and(_, 2^48 - 1)`):
  `--target js`'s `int_wrapping_mul` throws a RangeError once a product leaves +-(2^53 - 1),
  and an unmasked combine of two JS hashes (up to 2^53) always does. Masked, the result is
  below 2^53 on every backend. A list starts its accumulator at 1 and walks the spine in a
  tail-recursive loop; Option is None 0 / Some(x) mix(1, x); Result is Ok(x) mix(0, x) /
  Err(e) mix(1, e). The mixing is inline in each impl body, not in a helper fn, because a
  builtin called from a Prelude fn body may not be redefined by a user program
  (lib/modules/prelude_collision.ml), while one called from an impl body may.
- The interpreter's `hash` (`hash_value`, lib/eval/eval_builtins.ml) computes the same
  values natively (tuples, lists, Option, Result, Unit, Atom), so interpreted and compiled
  hashes agree bit for bit; `--target js` folds a hash above 2^53 by design
  (specs/progress/2026-11-16-js-target-hash-builtins-missing.md), so its values differ.
- `when Hash(k)` on the hashing functions of `Map` (singleton, get, get_or, contains_key,
  insert, remove, from_list, filter, merge, merge_with), `HashMap` (put, get, get_or, has,
  delete, from_list, update, filter, merge, merge_with) and `Enum` (uniq, uniq_by,
  frequencies, frequencies_ord). A key type with no `Hash` is now a `--check` error.
  Not done: `Set` and other stdlib modules that hash (Set, Hamt, …) still state no
  constraint; a generic wrapper that does not itself say `when Hash(k)` also drops the
  constraint (core-march-types.md finding 15 covers only a constraint stated on the fn).
  Filed as specs/todos/2026-12-18-hash-constraint-missing-in-set-and-wrappers.md. The JS
  RangeError that the masking avoids still hits `derive Hash`:
  specs/todos/2026-12-18-js-derive-hash-rangeerror.md.
- Tests: test/native/hash_containers (compiled, interpreted, `--target js`, one .expected),
  test/native/hash_containers_values (raw hash values, compiled and interpreted),
  test/errors/missing_impl_8 (HashMap keyed by a type with no Hash), and
  test/stdlib/test_enum.march "uniq and frequencies over hashable containers".
- Follow-up (2026-12-18), refinement proofs: the tuple and List impls call `hash` on a
  part whose type is a type variable, so the termination graph gives each such call an
  edge to every Hash impl. The impls became one recursive SCC that termination could not
  certify. The induction hypothesis then went to no recursive function that hashes, so
  Set's `insert_node` / `insert_children` / `union` contracts fell to skips
  (test_refinecheck nested-measure "Set.union is proved against the trie"). Fix: the impls
  take their parts apart with a `match` (`match t do (x, y) -> …`, and the List impl
  matches `xs` before entering its loop instead of calling `go(1, xs)`), and
  `Refine_encode.structural_subvars` / `structural_arg_occurrences` count a tuple
  pattern's variables as strict components, as a constructor pattern's are (a tuple is
  one constructor under the constructor-count size). The cycle now certifies as
  structural. Hash values are unchanged.

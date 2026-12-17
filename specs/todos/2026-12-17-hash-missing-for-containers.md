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

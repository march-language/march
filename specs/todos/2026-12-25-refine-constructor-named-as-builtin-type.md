# Refinement checker: a constructor named `Int` or `Bool` keeps its function out of predicates

Logged 2026-12-25, found while proving `stdlib/msgpack.march`.

1. `type Value = Null | Int(Int) | ...`. A function that builds `Int(n)` is listed as
   `reflected` by `--reflect-report`, but a lemma that calls it is skipped with
   `unreflectable-predicate` and the warning "`f` is not a measure or known predicate"
   (`refinement_unchecked`). Renaming the constructor to `VInt` makes the same lemma prove.

   ```march
   mod Scratch do
     type V = VNull | Int(Int)
     pfn d1(b, rest) do if b <= 127 do Ok((Int(b), rest)) else Err("bad") end end
     @[lemma]
     pfn l1(n : {Int | _ >= 0 && _ <= 100}, rest : List(Int))
       : {Unit | d1(n, rest) == Ok((Int(n), rest))} do () end
   end
   ```

2. The same happens to a function that only mentions the type: `Msgpack.decode_bin_body`
   builds `Bin(raw)` of type `Msgpack.Value` and cannot be used in a predicate either.

`Msgpack` works around it by stating its laws on helpers and ghost models that return the bare
`Int`. The two reports should agree, and the constructor should resolve by its type.

# A function with a nested or string-literal pattern is "reflected" but unusable in a predicate

**Filed:** 2026-12-25, with `specs/progress/2026-12-25-stdlib-authority-laws.md`.

`--reflect-report` lists these functions as `reflected unfold`, but every predicate that calls
one is skipped as `unreflectable-predicate`, even a one-step fact with a known constructor:

1. **A constructor pattern inside a constructor pattern.**

   ```march
   pfn count(layers : List(Lay)) : Int do
     match layers do
     Nil -> 0
     Cons(Lay(_, _, _), rest) -> 1 + count(rest)      -- nested: not encoded
     end
   end
   ```

   Matching `Cons(la, rest)` and then `match la do Lay(..) -> .. end` (or calling an accessor
   function on `la`) is encoded and proves.
2. **A literal inside a constructor pattern**: `Cons("", r) -> ..`.
3. ~~**A `match` on string literals**~~: `match kind do "IO.FileRead" -> "IO.FileSystem" .. _ -> "" end`.
   **Fixed 2026-12-31** (`specs/progress/2026-12-31-authority-grant-laws.md`): a top-level
   string-literal arm is read as the `==` test it runs. Items 1 and 2 are still open.

Two things to fix: encode these patterns (they desugar to tests the logic already has), and make
`--reflect-report` agree with what a predicate can use, so the report does not send a proof
author down a dead end.

**Cost so far.** `stdlib/authority.march` rewrote five functions to the flat form to state laws
on them (`top_is_frame`, `has_layer`, `layer_in`, `drop_mocks`, `drop_last_empty`). The
generated capability lattice (`lattice_parent`, written by `lib/caps/emit_march_lattice.ml` as a
`match` on string literals) was left alone until item 3 was fixed; the lattice laws are now
stated.

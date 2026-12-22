# `[P3]` JIT REPL prints a single-field `Int` type inside a container as its tagged word (2026-12-22)

Found while fixing `specs/progress/2026-12-21-repl-toplevel-derive-ignored.md`.

    march(1)> type Q = Q(Int)
    march(2)> let r : Result(Q, String) = Ok(Q(1))
    march(3)> r
    = Ok(Q(3))

The value is right (the interpreter REPL prints `Ok(Q(1))`, and `Q(1)` on its own prints
right): the printer shows the payload's tagged word, 2n+1. `Q(Int)` is a newtype, so in
`Ok`'s erased slot its word is a tagged `Int`; `pp_word` / `pp_heap_value`
(`lib/jit/repl_jit.ml`) drop the `~tagged` flag when they go through the newtype. Check a
newtype of `Float`, `Bool` and `Atom` in the same place, and in `List`, `Option` and tuples.

Same area, smaller: a call whose result type the fragment leaves as a type variable prints
as an address (`to_json(Q(1))` prints `= #<0x55d3bcdecb60>`; the interpreter prints the
`Json` value).

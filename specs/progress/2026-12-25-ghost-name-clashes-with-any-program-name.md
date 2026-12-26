# A ghost function's short name must be unique in the whole program

Logged 2026-12-25, found by CI on the Msgpack lemmas (two-node `protocol_evolve`).

`lib/desugar/ghost.ml` (`collisions` / `check_names`) refuses a ghost function, or a function
with ghost parameters, when its short name equals any top-level declaration, import, global or
builtin of the compiled program, in any module, public or private:

    stdlib/msgpack.march:1000:12: error: `count` is ghost code, but another declaration
    visible here is also named `count`, so its calls cannot be told apart and erased.
    [ghost_misuse]

So a `ghost pfn count` in a stdlib module breaks every user program with its own `count`,
whether or not it uses that module. `Msgpack` gives its ghost functions an `_mp` suffix; a
sibling module uses `_dec`. A private ghost function should be resolved by module, as a
private runtime function is, and the stdlib build should fail on a ghost name that is not
qualified-unique before a user program finds it.

## Closed 2026-12-26

Fixed by `specs/progress/2026-12-25-ghost-name-check-own-file.md`: a ghost function declared
directly in a module that is its whole file now collides only with names of that file, globals,
builtins and reserved names. The `_mp` and `_dec` suffixes are gone: `Msgpack`'s eight and
`Decimal`'s eight ghost functions have their plain names again (`count`, `order_of`, `ten_pow`,
`scaled_to`, ...). `test/session/control_peers.march` (own `pfn order_of`) and the two-node
`protocol_evolve` nodes (own `count`) check clean against them.

Not done: the stdlib build does not yet fail on a ghost name that clashes inside its own
nested module with another file's top-level name; that case is still refused only when a
program with the clashing name is compiled.

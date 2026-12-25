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

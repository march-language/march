# Compute a compound module-level `let` once in compiled code

**Logged:** 2026-12-26.

## What happens today

- A module-level `let` in a library module compiles to a zero-argument
  function. Each reference calls it. Only a `String` one is cached
  (`Llvm_toplevel.memoized_module_let`, `march_module_let_string`).
- A module-level `let` in the entry module is copied into every function
  that reads it (`Lower.lower_module`, `top_lets`), and evaluated on each
  call of that function.
- The interpreter evaluates a module `let` once, when the module loads.

So `let table = build_table()` is built again at every reference in compiled
code, and a `let` with an effect (`let started = System.now()`) gives a
different answer compiled than interpreted. The comment on
`memoized_module_let` also says a reference carries no release obligation,
so a compound value built per reference may leak; that was measured for
strings before they were cached and has not been measured for compound
values.

## What to do

`march_module_let_value(cell, init, drop)` now exists
(`specs/progress/2026-12-26-dl-literal-computed-once.md`). It caches a
compound value and makes it immortal by running its type's deep drop under
the marking pass. It is used only for the function of a `~dl` literal.

1. Measure: does a compound module `let` leak per reference today
   (`--rc-trace`, `scripts/gc-trace-report.py`)?
2. Use the helper for every module `let` whose type lowers to a heap
   pointer, in library modules first.
3. Give the entry module's `let`s the same zero-argument-function form, so
   they are cached too.
4. Decide what a `let` holding a resource, a handle or a closure does. The
   marking pass leaves such cells counted, held by their immortal parent.

## Risks

- It changes when an effectful `let` runs in compiled code (to match the
  interpreter). Golden outputs may move.
- `scripts/ir-oracle.sh` will show every program with a compound module `let`.

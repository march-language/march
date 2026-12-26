# A program's function could not share a name with a ghost function in a module it loads

**Fixed:** 2026-12-25

## What was wrong

Ghost code is erased by syntax, without the typechecker. A bare call `f(…)` is
ghost when it is written in the file that declares ghost `f`. To keep that
sound, `Ghost.check_names` (`lib/desugar/ghost.ml`) refuses a ghost function
whose name a bare call in that file could also resolve to something else.

The check compared the ghost name against every top-level declaration and every
`use` import of the whole program, not only of the ghost's file. So a program
with its own `pfn date_y` failed with

```
stdlib/datetime.march:999:12: error: `date_y` is ghost code, but another
declaration visible here is also named `date_y` … [ghost_misuse]
```

an error raised inside the stdlib, for a module the program did not have to
mention. Private ghost functions were hit too. Every ghost name added to a
stdlib module took that name away from all user programs. Sessions adding stdlib
lemmas worked around it with module affixes (`ten_pow_dec`, `count_mp`); a test
program with its own `order_of` and a two-node scenario with its own `count`
broke CI before that.

A second fault hid part of the first. A module spliced in from another file has
no span of its own, so the per-file name scan (`decl_names ~file`) skipped it,
and a stdlib file's own declarations were never compared with its ghost names.

## The fix

- `alone_in_file`: true when the ghost function is declared directly in a module
  that holds every declaration of its file. Every bare call in that file is then
  inside the declaring module, where the module's own declaration is what the
  name means. For such a ghost function, another file's top-level declarations
  and imports no longer count.
- Still a collision in every case: a declaration or import of the ghost's own
  file, a prelude or seeded global, a builtin, a reserved name.
- `decl_file`: a spliced module's file is read from its name, so the per-file
  scan now covers stdlib and `MARCH_LIB_PATH` modules.

## What is still refused

A ghost function in a nested module (`mod G do mod Inner do ghost fn depth …`)
whose name another file declares at its top level. A bare `depth` in `G`, outside
`Inner`, is in the same file but not under the ghost declaration, so the check
stays conservative there.

## Tests

`ghost` group (`test/test_refine_ghost.ml`):

- A program with its own `date_y` and `pair_a` that also calls `DateTime` checks
  with no ghost diagnostic and prints the right value. Before the fix it was
  refused.
- Still refused: a nested module's ghost function named like a function of the
  enclosing module; a ghost function named like a listed import of its file;
  a ghost function named like a builtin.

Checked by hand with a `MARCH_LIB_PATH` module: a direct ghost `weight` next to a
program's own `weight` runs (interpreted and compiled); a nested ghost `depth`
next to a program's own `depth` is still refused.

## Found on the way, not fixed here

A library module can name the entry module's top-level function with a bare
call and typecheck; the program then stops at run time with "unbound variable".
Filed as `specs/todos/2026-12-25-bare-name-resolves-across-modules.md`.

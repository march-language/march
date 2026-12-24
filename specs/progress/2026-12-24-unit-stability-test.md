# Unit stability is a test (2026-12-24)

Package M2 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`.

The object store (package B5) skips emission and clang for a unit whose IR
text did not change. It pays only if a small edit changes the text of few
units. `test/test_unit_stability.ml` (suite `compiler`, group
`unit-stability`, two `Slow` cases, about 60 s together) pins that number, so
a change that makes it worse fails.

## What it measures

`examples/topology_app`, compiled the way `forge` compiles it (with its
topology digest, so the compiler generates `main`), emitted with `--emit-llvm`
under `MARCH_UNITS=module`. Four emissions run side by side: the program as
written, and after each of three edits to `TopologyApp.Back`:

| recipe | edit |
|---|---|
| `body` | `n * env.factor` becomes `(n + 1) * env.factor + n` in `serve_one` |
| `string` | `start` prints one more string literal |
| `fn` | a new function `extra_factor`, called from `start` |

For each edit it counts:

- **units changed**: unit texts of the edited build that the base build does
  not have. Compared as a multiset of texts, so a unit that only moved in the
  order does not count.
- **functions changed**: `define`s, over all units, whose text differs from the
  base build's function of the same name, or that are new.

It does this for the dev build and for the `--hot-reload` build (`forge build`
makes that one for an application with a `[hot-reload]` section; forgepm has
one).

The second number is the sensitive one. All of this fixture's own code is in
one source file, so most edits stay inside one or two units whatever the
numbering does. The functions count moves as soon as an edit renames a
register or a string constant in a function the edit did not touch.

The pins are exact. More than the pin is a regression. Fewer is an
improvement, and the change that makes it lowers the pin.

## Counts today (before B2b)

`main` at `fb6018e2`, x86-64 Linux.

`examples/topology_app` (what the test pins):

| build | units | `body` | `string` | `fn` |
|---|---|---|---|---|
| dev | 49 | 2 units, 13 functions | 2 units, 12 functions | 1 unit, 4 functions |
| `--hot-reload` | 50 | 2 units, 10 functions | 21 units, 309 functions | 3 units, 35 functions |

forgepm `3775d56` (not in the test: it needs the checkout and its
dependencies), built by `forge build`, so with `--hot-reload Forgepm`. Three
edits to `lib/forgepm/packages/name_policy.march`: a new literal in
`reserved_names()` (the bench's `edit_body`), a new `String.trim` call inside
`is_reserved` (the plan's "158 of 167" edit), and a new function that
`is_reserved` calls. Units changed, with functions changed in brackets (of
about 6 300 to 6 800 `define`s):

| `MARCH_UNITS` | new literal | new call | new function |
|---|---|---|---|
| `4` | 1 of 4 (728) | 4 of 4 (2 560) | 4 of 4 (1 344) |
| `8` | 1 of 8 (167) | 8 of 8 (2 346) | 7 of 8 (932) |
| `module` | 2 of 235 (3) | 201 of 235 (2 254) | 62 of 235 (833) |

So today an edit that adds one call changes almost every unit of a forgepm
build. Two causes, both visible in the diffs:

1. A `--hot-reload` build numbers the TIR passes' names (`$rc_352`) over the
   whole program. `Tir_names.fn_local_counters` (package B2a) is off for
   hot-reload builds; it was written when those builds never split.
2. The emitter numbers registers, labels and string constants once per unit
   (`%ld4712`, `@.str57`), so an edit renames them in every later function of
   its unit.

Package B2b is about both.

## Proven red

With `fn_local_counters_requested` made to return `false` (the TIR passes
number the whole program in a dev build too), the dev case fails: `string`
changes 26 of 49 units and 474 functions, `fn` 32 units and 646 functions.

## Registration

The module is part of the `compiler` suite (`test/dune`, `test_compiler.ml`),
so `scripts/run-tests.sh compiler` runs it and `scripts/affected.sh` selects
it for any change under `lib/tir/`. `affected.sh` gained one rule: a change to
`examples/topology_app/src/` selects `compiler` (it is now a fixture), pinned
in `scripts/test-affected.sh`. The group is not in the macOS keep-list: the
counts do not depend on the OS.

## Limits

- One fixture with one source file of its own. forgepm's counts above were
  taken by hand; a second, multi-file fixture would let the test see
  cross-module churn in a dev build.
- `MARCH_UNITS=<n>` (cut by size) is not pinned: where the cuts fall is
  placement policy, package B4's.

# Laws for capability grants: name scopes, the layered check, the lattice

**Done:** 2026-12-31. Closes most of `specs/todos/2026-12-25-authority-laws-still-blocked.md`
(what is left is listed there).

`stdlib/authority.march` had 29 lemmas. It now has 62. The 33 new ones are proved by the
refinement checker and listed in `stdlib/lemmas.verified`. None is `@[trusted]` or admitted.

## Two changes to the checker

1. **`string_starts_with` has a meaning in the logic.** It is an unknown relation on strings
   with four facts, added for the applications that appear in a question
   (`lib/refinecheck/reflect_state.ml` `prefix_sym`, `lib/refinecheck/refine_reflect.ml`
   `prefix_facts`): a string starts with itself; with `""`; the relation is transitive; a prefix
   is no longer than the string. Each is true of the native runtime (`memcmp` after a length
   test), the interpreter (the same on byte strings) and the JavaScript runtime (`startsWith` on
   UTF-16 code units, where a prefix never encodes to more bytes). This is the only new trust.
   Documented in `specs/lang/refinement-types.md`.
2. **A `match` arm that is a string literal is read** as the `==` test it runs
   (`Refine_reflect.pat`). Before, `--reflect-report` listed such a function as reflected but every
   predicate that called it was skipped, which kept the generated lattice table
   (`lattice_parent`) out of every law. No new trust: the literal is the same constant a literal
   in a body already is. This is item 3 of
   `specs/todos/2026-12-25-refine-nested-pattern-not-encoded.md`.

## The laws

**Name scopes** (`IO.Mut("a", prefix("p"))`): 12 lemmas.

| Lemma | Guarantee |
|---|---|
| `name_scope_monotone` | a name scope that `arg_subsumes` puts inside another admits no name the other refuses |
| `prefixes_under_admit`, `names_admitted_has` | the two halves of that: prefixes and listed names |
| `prefixes_under_reflexive`, `names_admitted_reflexive` | a name scope is inside itself |
| `prefixes_under_transitive`, `names_admitted_transitive` | inside is transitive |
| `starts_with_any_step`, `starts_with_any_weaken`, `prefixes_under_weaken`, `name_admits_weaken`, `names_admitted_weaken` | steps: one more prefix or name admits no less |

**A wider scope list admits whatever a narrower one does**: 4 lemmas about `any_entry`, the walk
of `admits_in` and `mock_covers`. `any_entry_append`: a list admits exactly what one of its two
halves admits. `any_entry_here`, `any_entry_weaken`, `any_entry_empty`.

**The layered check**: 9 lemmas about `refusing_layer` (the walk of `first_refusal`, so of
`check`, `check_layers` and `check_unmocked`) and `covering_mock` (the walk of `mock_in`).

| Lemma | Guarantee |
|---|---|
| `mock_layer_never_refuses`, `refusal_is_sound` | a mock never refuses; the layer a refusal names is not a mock and did not admit |
| `failing_layer_refuses` | a layer that does not admit the operation refuses it, whatever lies outside it |
| `refusal_ignores_outside` | under any inner layers, the answer does not depend on the layers outside a failing one |
| `unmocked_keeps_refusal` | `check_unmocked` refuses whatever `check` refuses, and names the same layer |
| `drop_mocks_no_mock`, `unrefused_all_pass` | what `check_unmocked` lets through, every real limit admitted |
| `mocked_is_admitted` | an operation `mock_for` finds a mock for is one `check` does not refuse |
| `no_mock_none_found` | no mock is found when none is in force |

**The lattice**: 8 lemmas.

| Lemma | Guarantee |
|---|---|
| `lattice_depth` | the parent chain of every capability ends within three steps: no cycle in the generated table |
| `lattice_parent_differs` | nothing but a root is its own parent |
| `kind_subsumes_reflexive`, `_transitive`, `_antisymmetric` | `kind_subsumes` is a partial order |
| `kind_chain_is_subsumes` | `has_text(kind_chain(k), p) == kind_subsumes(p, k)`: the run-time check and the launch check agree |
| `kind_chain_monotone` | an entry whose capability subsumes an admitting entry's capability admits too |
| `has_text_cons` | a step |

## What the walk laws do and do not say

`admits_in`, `mock_covers`, `first_refusal` and `mock_in` end in `arg_admits`, which resolves
paths against the filesystem (`cap_realpath`) and parses host scopes. The checker cannot read
that, and a function that reads the filesystem has no fixed value to reason about. So the walks
now take the test of one entry or one layer as a function, and each law is proved for every
pure function in that place. Read: the walk is right whatever the test is, as long as the test
gives one answer per entry during a check (the filesystem does not change under it).

## Refactor of the running code

- `first_refusal` calls `refusing_layer(test, layers)`; `mock_in` calls `covering_mock(test, layers)`;
  `admits_in` and `mock_covers` call `any_entry(test, scopes)`. New helpers `entry_admits`,
  `entry_covers`, `layer_passes`, `layer_mock_id`, `mock_id`.
- `kind_chain` and `kind_subsumes` call `chain_up` and `subsumes_up`: the same climb written out
  for three parents, with no recursion. They had no `Int` argument to recurse on, so the checker
  could not show they end. A table deeper than three would now fail `lattice_depth` at build
  time; until fixed, the walks would refuse a far ancestor (they would not admit more).
- No existing line moved and no panic site changed line: the new functions are at the end of the
  module.

**Same answers.** `test/stdlib/test_authority.march` passes. A benchmark program (three layers,
name scopes, `check_layers`, `subset`, `admits`) prints the same count against the old and the
new module, compiled with `--opt 2`.

**Cost.** Compiled with `--opt 2`, on a four-core container with other work running:

| Program | Path | Before | After |
|---|---|---|---|
| 900,000 `check_layers` calls, three layers of 3 to 4 entries | native, the usual case: the C twin in `runtime/march_authority.c` runs, not this code | 0.14 s | 0.15 s (noise) |
| the same | native, the March policy (the program declares a type named like one of Authority's) | 0.35 s | 0.64 s |
| 1,000,000 `Authority.check` calls under one function frame | native, the March policy | 0.15 to 0.19 s | 0.24 s |
| 60,000 `check_layers` calls | interpreter, start-up included | 9.3 to 9.7 s | 9.7 to 10.6 s |

`subset` and `admits` alone are unchanged (about 0.14 s and 0.1 s for 300,000 calls each). So
the March policy's layered check costs 0.1 to 0.3 µs more per check. That code runs in the
interpreter, on the JavaScript target, and in a native program with a colliding type name.

Where the time goes: each check makes one closure for the layer test and one per layer for the
entry test, and calls each through the closure. In a program with frames the compiler also
makes the layer closure carry the authority in force and enter it around each call
(`lib/tir/auth_rt.ml` `captures`: a lambda that reaches a call of a function value captures).
Entering the authority already in force changes nothing, but it is not free.

A measured alternative: write `admits_in` and `mock_covers` back as plain recursion and keep
only the layer walk as a function-taking one. That gives 0.50 s and 0.18 s on the two March
policy rows, and no captured authority. It costs the four `any_entry` laws ("a wider scope list
admits whatever a narrower one does"), which would then be about no code that runs. Not done;
listed in the todo.

`--check` of a one-line program: median 9.1 s before, 9.3 s after, inside the run-to-run spread
(7.8 to 10.6 s). No new function has a written `@[decreases]`.

**Lowered code (TIR snapshots).** Eleven goldens moved. The four `auth_*` ones and
`typed_call` show the new functions and the six lambdas (two of them, the layer tests of
`first_refusal` and `mock_in`, with the capture described above); the others renumber. The
whole-module counts in `test/snapshots/metrics/trmc_modulo_cons.expected` after Perceus:
functions 173 to 186, allocation sites 268 to 282, `inc` 67 to 80, `dec` 1365 to 1384.
`test/test_unit_stability.ml`: the two provenance pins drop by one (89 to 88, 84 to 83).

The laws are about the March code. A native program runs the C twin, which these proofs do not
cover (as before, for every `Authority` lemma).

## A finding: `subset` and `admits` disagree through a symbolic link

"`subset(a, b)` and `admits(a, x)` give `admits(b, x)`" is **false** for path scopes, in the
interpreter and natively. `subset` compares paths as written; `admits` compares them after
`cap_realpath`. With `a/link -> b`:

```
subset([IO.FileRead("…/a/link")], [IO.FileRead("…/a")])  = true
admits([IO.FileRead("…/a/link")], "IO.FileRead", "…/b/x") = true
admits([IO.FileRead("…/a")],      "IO.FileRead", "…/b/x") = false
```

The only run-time caller of `subset` is `launch_init`, which accepts a `MARCH_GRANT` that is a
subset of `main`'s request and then installs the grant alone. So a grant written through a link
can admit files `main` did not request. Filed as
`specs/todos/2026-12-31-authority-subset-compares-paths-as-written.md`. The law is proved for the
other parts of a scope: name scopes (`name_scope_monotone`) and the capability
(`kind_chain_monotone`).

## Tests

`test/test_refine_stdlib_list.ml`, group `reflect-stdlib-list`:

- `string_starts_with: the four facts prove, false statements do not`: 10 statements that must
  prove (the four facts, a five-string chain, equality, a recursive function over a prefix list,
  two about a string-literal `match`) and 12 false ones that must not (symmetry, "a prefix is
  equal", totality, "always", "never", strictly shorter, "a shorter string is a prefix",
  "starts with `/`", two prefixes of one string, a backwards chain, two about the literal match).
- 24 `order_mutation` cases: one source line of `authority.march` replaced by a plausible bug
  that must stop the named lemma from proving. Every new law group has at least one; two of them
  plant a cycle and a five-step path in the lattice table.
- the 33 names in the manifest admission list.

## Not done

See `specs/todos/2026-12-25-authority-laws-still-blocked.md`: path and host scopes on real
strings, `subset` as a whole, and the parser.

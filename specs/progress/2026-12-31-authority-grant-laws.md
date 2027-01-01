# Laws for capability grants: name scopes, the layered check, the lattice

**Done:** 2026-12-31. Closes most of `specs/todos/2026-12-25-authority-laws-still-blocked.md`
(what is left is listed there).

`stdlib/authority.march` had 29 lemmas. It now has 67. The 38 new ones are proved by the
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

**The layered check**: 18 lemmas about `refusing_layer` (the decision of `first_refusal`, so of
`check`, `check_layers` and `check_unmocked`) and `covering_mock` (the decision of `mock_in`).

| Lemma | Guarantee |
|---|---|
| `mock_layer_never_refuses`, `refusal_is_no_mock` | a mock never refuses; the layer a refusal names is not a mock |
| `failing_layer_refuses` | a layer that does not admit the operation refuses it, whatever lies outside it |
| `refusal_ignores_outside` | under any inner layers, the answer does not depend on the layers outside a failing one |
| `all_pass_unrefused` | when every layer admits, nothing is refused |
| `unmocked_keeps_refusal` | `check_unmocked` refuses whatever `check` refuses, and names the same layer |
| `drop_mocks_no_mock`, `unrefused_all_pass` | what `check_unmocked` lets through, every real limit admitted |
| `mocked_is_admitted` | an operation `mock_for` finds a mock for is one `check` does not refuse |
| `no_mock_none_found` | no mock is found when none is in force |
| `cut_keeps_refusal`, `cut_keeps_mock` | not testing the layers outside the one that decides changes neither answer |
| `no_verdict_refuses`, `no_verdict_no_mock` | a verdict list that is too short never admits: a layer with no verdict refuses, a mock with none is not found |
| `mock_layer_steps`, `mock_found_steps`, `real_layer_mock_steps`, `passing_layer_steps` | one step of each decision |

**The lattice**: 8 lemmas.

| Lemma | Guarantee |
|---|---|
| `lattice_depth` | the parent chain of every capability ends within three steps: no cycle in the generated table |
| `lattice_parent_differs` | nothing but a root is its own parent |
| `kind_subsumes_reflexive`, `_transitive`, `_antisymmetric` | `kind_subsumes` is a partial order |
| `kind_chain_is_subsumes` | `has_text(kind_chain(k), p) == kind_subsumes(p, k)`: the run-time check and the launch check agree |
| `kind_chain_monotone` | an entry whose capability subsumes an admitting entry's capability admits too |
| `has_text_cons` | a step |

## What the layer laws do and do not say

`first_refusal` and `mock_in` end in `arg_admits`, which resolves paths against the filesystem
(`cap_realpath`) and parses host scopes. The checker cannot read that, and a function that reads
the filesystem has no fixed value to reason about. So the check is now in two steps: test each
layer (`layer_verdicts`, a list of `Bool`), then decide from the verdicts (`refusing_layer`,
`covering_mock`). The checker reads the decision, and each law holds for every list of verdicts:
the decision is right whatever the tests answered.

`layer_verdicts` stops at the first layer that decides (`stops_walk`), as the old walk did.
`cut_keeps_refusal` and `cut_keeps_mock` prove that the verdicts it leaves out are never read.
The stop test is one function used by both the running code and the proof, so a wrong stop test
breaks a law. What is not proved: that `layer_verdicts` puts the verdicts in the order of the
layers (six lines of plain recursion), and anything about `layer_passes` itself.

**A first design was dropped.** The walks first took the test as a function
(`refusing_layer(test, layers)`), which proved the same laws and also "a wider scope list
admits whatever a narrower one does". `lib/tir/auth_rt.ml` reads a call of a function value as
"may do anything": every function that reaches `Authority.check` was then treated as reaching
unknown code. `test/test_auth_rt.ml` caught it (a module initialiser got a grant frame it did
not have before), and the lambda of the layer walk was made to carry and re-enter the authority
in force. So no function in `Authority`'s check path takes a function.

## Refactor of the running code

- `first_refusal` is `refusing_layer(layers, layer_verdicts(layers, ..))` and `mock_in` is
  `covering_mock(layers, layer_verdicts(layers, ..))`. New helpers: `layer_passes`,
  `layer_verdicts`, `stops_walk`, `first_verdict`, `later_verdicts`, `layer_mock_id`, `mock_id`.
  `admits_in` and `mock_covers` are unchanged.
- `kind_chain` and `kind_subsumes` call `chain_up` and `subsumes_up`: the same climb written out
  for three parents, with no recursion. They had no `Int` argument to recurse on, so the checker
  could not show they end. A table deeper than three would now fail `lattice_depth` at build
  time; until fixed, the walks would refuse a far ancestor (they would not admit more).
- No existing function moved and no panic site changed line: the new functions are at the end of
  the module.

**Same answers.** `test/stdlib/test_authority.march`, the `authority` suite (78 tests; its
differential test compares the March policy with the compiler's static checks in `lib/caps`) and
the `cap_conformance` suite (495 tests) pass.

**Cost.** Compiled with `--opt 2`, median of nine runs on an idle four-core container:

| Program | Path | Before | After |
|---|---|---|---|
| 1,000,000 `Authority.check` calls under one function frame | native, the usual case: the C twin in `runtime/march_authority.c` runs, not this code | 0.09 s | 0.09 s |
| 900,000 `check_layers` calls, three layers of 3 to 4 entries | the same | 0.14 s | 0.14 s |
| 1,000,000 `Authority.check` calls under one function frame | native, the March policy (the program declares a type named like one of Authority's) | 0.15 s | 0.20 s |
| 900,000 `check_layers` calls, three layers, one call in three refused | native, the March policy | 0.34 s | 0.54 s |
| the same plus 300,000 `subset` and 300,000 `admits` | native, the March policy | 0.55 s | 0.76 s |

Every program prints the same count before and after. The C twin is unchanged. The March
policy's layered check costs 0.05 to 0.22 µs more per check (one list of `Bool` per check, built
and read back). That code runs in the interpreter, on the JavaScript target, and in a native
program with a colliding type name. `--check` of a one-line program: median 9.1 s before, 9.3 s
after, inside the run-to-run spread (7.8 to 10.6 s). No new function has a written
`@[decreases]`.

**Lowered code (TIR snapshots).** Eleven post-Perceus goldens moved by renumbering only. The
whole-module counts in `test/snapshots/metrics/trmc_modulo_cons.expected` after Perceus:
functions 173 to 184, allocation sites 268 to 287, `inc` 67 to 73, `dec` 1365 to 1420.
`test/test_unit_stability.ml`: the two provenance pins rise by three (89 to 92, 84 to 87): the
new functions get `$own` copies, which are emitted in the program's unit
(`specs/todos/2026-12-24-own-specializations-in-program-unit.md`).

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
`specs/progress/2026-12-31-authority-subset-compares-paths-as-written.md`. The law is proved for the
other parts of a scope: name scopes (`name_scope_monotone`) and the capability
(`kind_chain_monotone`).

## Tests

`test/test_refine_stdlib_list.ml`, group `reflect-stdlib-list`:

- `string_starts_with: the four facts prove, false statements do not`: 10 statements that must
  prove (the four facts, a five-string chain, equality, a recursive function over a prefix list,
  two about a string-literal `match`) and 12 false ones that must not (symmetry, "a prefix is
  equal", totality, "always", "never", strictly shorter, "a shorter string is a prefix",
  "starts with `/`", two prefixes of one string, a backwards chain, two about the literal match).
- 29 `order_mutation` cases: one source line of `authority.march` replaced by a plausible bug
  that must stop the named lemma from proving. Every new law group has at least one; two of them
  plant a cycle and a five-step path in the lattice table, two a wrong stop test, two a
  missing verdict that counts as passed.
- the 38 names in the manifest admission list.

## Not done

See `specs/todos/2026-12-25-authority-laws-still-blocked.md`: "a wider scope list admits
whatever a narrower one does" and `subset` as a whole, path and host scopes on real strings,
and the parser.

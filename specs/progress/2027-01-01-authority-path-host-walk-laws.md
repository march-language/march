# Laws for path scopes, host scopes, `admits` and `subset`

**Done:** 2027-01-01. Closes items 1 to 4 of
`specs/todos/2026-12-25-authority-laws-still-blocked.md` (what is left is listed there).

`stdlib/authority.march` had 67 lemmas. It now has 136. The 69 new ones are proved by the
refinement checker on every build and listed in `stdlib/lemmas.verified`. None is `@[trusted]`
or admitted, and there is no new `@[assume]`.

## The idea: resolve first, then decide

`Authority.admits` compares a path with a scope on the paths the filesystem reaches
(`cap_realpath`). That builtin reads the filesystem, so two calls need not agree and it can have
no meaning in the checker. The earlier attempts failed on this: every function on the way to it
was unreadable.

A check is now two steps:

1. **Resolution** (`admits_in`, `real_scopes`, `real_dirs`): every `cap_realpath` call. It
   returns plain strings: the resolved target, and a scope list whose path scopes hold resolved
   paths.
2. **Decision** (`admits_pure`): a pure function of a scope list, a kind, the target as given
   and the resolved target. The checker reads it.

Every law is about `admits_pure`, for **any** scope list and **any** strings. So the laws hold
whatever the filesystem answered, and nothing is assumed about `cap_realpath`.

`subset` never read the filesystem, and is not changed. Its laws are stated on `scopes_within`,
a specification-only function with the same body: no entry is outside (`first_outside`, which
`launch_init` calls too). In a refinement the name `subset` means the checker's own operator on
sets, so a law cannot name it. The existing law `scope_subset` says `subset` is exactly that
test.

### Early exit and the number of `cap_realpath` calls

- The walk still stops at the first entry that admits. `real_scopes` resolves an entry, asks the
  pure test `stops_scan` whether it admits, and stops there. The lemma `cut_keeps_admits` proves
  that the entries after the cut do not change the answer. `stops_scan` is one function used by
  the running code and by the proof, so a wrong stop test breaks the lemma.
- Nothing is resolved unless the walk reaches a path scope before an entry that admits without
  one (`wants_real`). The lemma `unresolved_ignores_td` proves that in the other case the answer
  does not read the resolved target.
- Scope paths: the same calls as before (every path of each path scope the walk reaches).
- The target: once per scope list, where it was once per path scope reached. So never more
  calls than before, and fewer for a list with two path scopes for one kind.

### Paths as directory prefixes

`dir_form` writes a path as a directory: `/a/b` becomes `/a/b/`, the root stays `/`, and a path
that is not absolute gets `./` in front. Then "path `n` is inside scope path `p`" is
`string_starts_with(dir_form(n), dir_form(p))`, and the checker already knows that "starts with"
is reflexive and transitive. No new fact about strings was needed for paths.

`subset` compares path scopes the same way (`dirs_within`), so `subset` and `admits` apply one
test to the strings they are given. For normalized paths this is the answer whole-segment
comparison gives (`norm_within` in the C twin). `test/test_authority_differential.ml` compares
the March policy, the C twin and `lib/caps` row by row.

### Hosts: a wildcard as a prefix test

`*.example.com` admits a host that ends with `.example.com` and is longer. The checker knows
nothing about suffixes. `under_wild` reverses both hosts (`host_key(h)` is `h` reversed, then
`.`) and tests a prefix, which is the same answer. `pattern_subsumes` uses `under_wild` too,
where it called `string_ends_with`: the two differ only for a pattern whose host is `.` followed
by the wildcard's host, which `parse_host_pattern` rejects (a label cannot be empty).

## Two changes to the checker

1. **Ten pure string builtins are unknown functions** (`lib/refinecheck/reflect_state.ml`
   `str_fn_ops`, `lib/refinecheck/refine_reflect.ml` `builtin`): `string_split`, `string_join`,
   `string_slice`, `string_index_of`, `string_last_index_of`, `string_contains`,
   `string_ends_with`, `string_to_lowercase`, `string_reverse`, `string_to_int`. Each is one
   uninterpreted symbol: equal arguments give equal results, and nothing else. For each, the
   three runtimes were read (`runtime/march_runtime.c`, `lib/eval/eval_builtins.ml`,
   `runtime/march_runtime.mjs`); the comment at `str_fn_ops` says why each is a function of its
   arguments alone. `string_to_lowercase` was checked for the locale: the native runtime and the
   interpreter map the 26 ASCII letters byte by byte and do not read the C locale; JavaScript's
   `toLowerCase()` is defined without the locale (`toLocaleLowerCase` is the one that reads it,
   and is not used). This is the only new trust.
2. Nothing else. `cap_realpath` has no meaning in the logic, and no fact beyond "same arguments,
   same result" was added for any builtin.

Documented in `specs/lang/refinement-types.md`, "Other string builtins: unknown functions of
their arguments".

## The laws

**Path scopes**: 6 lemmas.

| Lemma | Guarantee |
|---|---|
| `path_scope_monotone` | a path scope inside another admits no path the other refuses |
| `path_scope_reflexive`, `path_scope_transitive` | a path scope is inside itself; inside is transitive |
| `path_subsumes_is_prefixes` | `arg_subsumes` on two path scopes is the prefix test on their directory forms |
| `any_dir_is_prefix`, `any_raw_is_prefix` | the two walks over a path list are `starts_with_any` |

**Host scopes**: 25 lemmas.

| Lemma | Guarantee |
|---|---|
| `host_scope_monotone` | `host_subsumes(o, i)` and `host_permits(i, t)` give `host_permits(o, t)` |
| `host_scope_reflexive` | `host_subsumes(x, x)` **for a spec that decodes** (see the findings) |
| `host_scope_transitive` | `host_subsumes` is transitive, for every spec |
| `host_match_monotone`, `under_wild_transitive` | the same for `host_matches` on decoded patterns; a host under `*.b`, with `b` under `*.a`, is under `*.a` |
| `pat_monotone`, `pat_covers_reflexive`, `pat_covers_transitive` | the three laws on a decoded pattern (`HostPat`) |
| `pattern_monotone`, `pattern_reflexive`, `pattern_transitive` | the same on pattern texts, through the parser |
| `text_monotone`, `text_covers_reflexive`, `text_covers_transitive` | the same with "" as "any host" |
| `decl_monotone`, `decl_covers_reflexive`, `decl_covers_transitive` | the same on a decoded spec (`HostDecl`: pattern, `no_redirects`, methods) |
| `host_decl_pattern`, `host_options_keep_pattern` | `host_subsumes` (through `host_decl`) and `host_permits` (through `spec_pattern`) read the same pattern of a spec |
| `host_permits_decoded`, `host_subsumes_decoded` | each test is the test on what the spec decodes to |
| `host_covers_reflexive`, `host_covers_transitive`, `path_covers_reflexive`, `path_covers_transitive` | steps |

**One scope, every sort**: 8 lemmas.

| Lemma | Guarantee |
|---|---|
| `scope_admits_its_sort` | a path scope admits only an operation of a kind that takes a path, a name scope only one of a kind that takes a name; a host scope under another kind only the host-neutral operations (target "") |
| `scope_monotone` | a scope inside another (`arg_subsumes`) admits no operation the other refuses: paths, hosts, names. For well-formed scopes (see the findings) |
| `scope_reflexive` | a well-formed scope is inside itself |
| `scope_transitive` | inside is transitive, for every scope |
| `host_at_is_spec`, `host_decides_is_spec`, `host_subsumes_is_specs`, `pat_permits_fields` | a well-formed `HostAt` admits what its spec permits |

**Scope lists**: 19 lemmas.

| Lemma | Guarantee |
|---|---|
| `admits_append`, `admits_wider` | `admits` is monotone: a list of two lists admits exactly what either admits; one more entry admits no less |
| `subset_admits` | `subset(a, b)` and `admits(a, x)` give `admits(b, x)`, on the strings the decision is given, for well-formed lists |
| `subset_reflexive` | `subset(a, a)` for a well-formed list |
| `subset_transitive` | `subset` is transitive, for every list |
| `unscoped_request_adds_nothing` | for a request with no scope, `subset_admits` holds with no condition: why `launch_init` adds no second layer for such a request |
| `covered_admits`, `entry_covers_admits`, `covered_transitive`, `covered_through`, `entry_covers_reflexive`, `entry_covers_transitive`, `subset_weaken`, `covered_by_unscoped`, `unscoped_covers_admits`, `any_decides` | the same for one entry |
| `admits_step`, `covered_step`, `within_step` | one step of each walk |

**The resolution step**: 6 lemmas.

| Lemma | Guarantee |
|---|---|
| `cut_keeps_admits` | not resolving the entries after the first that admits changes no answer |
| `unresolved_ignores_td`, `entry_ignores_td`, `arg_ignores_td` | when nothing is resolved, the answer does not read the resolved target |
| `drop_paths_admits_less`, `drop_paths_no_path` | a relative target with no directory to resolve it against: the path scopes are dropped, which admits no more and leaves none |

**The layered check over the decision**: 5 lemmas. The 2026-12-31 laws of `refusing_layer` hold
for any list of verdicts. Here the verdict of a layer is `admits_pure` of its scopes.

| Lemma | Guarantee |
|---|---|
| `unadmitted_is_refused` | a layer whose scopes do not admit the operation refuses it, whatever lies outside it |
| `refused_is_unadmitted` | the layer a refusal names is one whose scopes do not admit the operation |
| `unrefused_all_admit` | with no mock in force, "not refused" is exactly "every layer's scopes admit" |
| `inner_layer_decides` | two layers, the inner one's scopes a `subset` of the outer one's: the inner one alone decides |
| `real_layer_decides` | a step |

## Findings

Each was found by the checker refusing a statement, then confirmed by running the code.

1. **`subset` is not reflexive for a host scope whose spec does not decode.**
   `subset([CapEntry("IO.NetConnect", Hosts(""))], the same)` is `false`, and so for `"a b"`.
   `host_subsumes` answers `false` when either spec fails `host_decl`, so such a scope is inside
   nothing, itself included. `parse` never builds one; a `Hosts` value written by hand can hold
   one. The law is stated for specs that decode (`host_scope_reflexive`, `subset_reflexive`).
   Transitivity needs no such condition.
2. **"`subset` and `admits` give `admits`" is false for a `HostAt` whose fields disagree with its
   spec.** `subset` reads the spec; `admits` reads the decoded fields. Inner
   `HostAt("a.com", "b.com", false, 0)` is inside `Hosts("a.com")` and admits `b.com:443`, which
   the outer scope refuses. `parse` builds consistent values (`scope_arg`); the constructor is
   public. The laws that join the two are stated for well-formed scopes (`arg_wf`). Filed:
   `specs/todos/2027-01-01-authority-hostat-fields-can-disagree-with-spec.md`.
3. **A bug in the March policy, fixed here: a path scope whose own path is a loop of symbolic
   links admitted every absolute path.** `cap_realpath` answers "" for a loop. The old string test
   (`any_normal_within`) took "" as a prefix of any path whose first byte is `/`. So in the
   interpreter and on the JS target, `IO.FileRead("/x/loop")` admitted `/etc/passwd`. The C twin
   refused (it compares absoluteness first). The directory-prefix test refuses: "" becomes `./`.
   It also refuses a loop target under the scope `/`, which the old code admitted and the C twin
   refused. `test_authority_differential.ml`, "symbolic links and .. are resolved before
   matching", has the case in every runtime.
4. **A checker bug, worked around.** A function that returns `Result((String, Bool, Int,
   Option(List(String))), String)` is reported as reflected, and every question that mentions it
   is rejected by z3 (`unknown sort 'M_Result$$Tup4$Str$Bool$Int$M_Option$M_List$Str$Str'`) and
   then reported as `reflect-fuel`. `parse_host_pattern` and `host_decl` now return the declared
   types `HostPat` and `HostDecl`. Filed:
   `specs/todos/2027-01-01-refine-nested-instance-sort-not-declared.md`.

No law asked for was found false apart from 1 and 2.

## Refactor of the running code

- `admits_in` resolves and calls `admits_pure`; `arg_admits`, `any_within`, `any_within_segs`,
  `any_normal_within`, `path_within`, `all_paths_within` and `path_in_any` are gone. New:
  `admits_pure`, `entry_decides`, `arg_decides`, `host_at_permits`, `dir_form`,
  `any_dir_within`, `any_raw_within`, `norm_dirs`, `raw_dirs`, `dirs_within`, `wants_real`,
  `real_scopes`, `real_entry`, `real_arg`, `real_dirs`, `stops_scan`, `drop_path_scopes`.
- `mock_covers` is `admits_in` with the kind alone as the chain (the same test as before).
- `covered` calls `entry_covers`; `launch_init`'s `all_unscoped` calls `entry_unscoped`.
- Hosts: `HostPat` and `HostDecl` replace two tuples. `host_subsumes` is `decl_covers` of two
  decoded specs, `pattern_subsumes` is `pat_covers` of two decoded patterns, with `host_covers`,
  `path_covers`, `options_cover` and `text_covers` for the parts. `spec_pattern` reads the pattern
  with the same `string_split` as `host_decl` (it used `string_index_of` and `string_slice`).
  `host_options` carries the pattern. `under_wild` and `host_key` are new.
- `path_kind` tests the length first, and `dir_form` tests bytes: both run in every check, and a
  string literal costs a call each time it is compared.
- No function takes a function (`lib/tir/auth_rt.ml` reads a call of a function value as unknown
  code). The C twin is not changed: it already gave these answers.

Three things the checker needed in the code, none of which changes an answer: one flat pattern
per `match` (it does not read a pattern nested in another); no helper that takes a tuple; and a
lemma never matches on the result of a parser call (it would make the checker unfold the whole
parser), it calls a ghost projection (`pat_of`, `decl_or`) instead.

## What the laws do not say

- They are about the decision. That the resolution step hands the decision the right strings is
  not proved, and cannot be: `real_scopes`, `real_dirs` and `admits_in` call `cap_realpath`. They
  are 30 lines.
- `layer_passes` chooses the chain (`kind` alone for a mock) outside the laws, as before.
- `dir_form` is an unknown function in the proofs. That it writes a path as a directory, and
  that the prefix test on directory forms is whole-segment comparison, is tested
  (`test_authority_differential.ml`, `test/stdlib/test_authority.march`, the conformance corpus),
  not proved.
- The laws are about the March code. A native program runs the C twin
  (`runtime/march_authority.c`), which these proofs do not cover.
- Host scope options (`no_redirects`, `methods(...)`) are compared by `subset` and not read by
  `admits`, so no law joins them to a check.
- A `PathsAt` built by hand with paths that are not normalized: `subset` in the March policy
  now compares them as written (as `admits` does after resolving), where the C twin normalizes
  first. `PathsAt` is documented as holding normalized paths, which is what `parse` gives it; a
  program that builds path scopes by hand uses `Paths`, which both normalize.

## Cost

Compiled with `--opt 2`, 15 runs of each build taken in turn, medians, on a four-core container.
"Before" is the tree with only the launch fix
(`specs/progress/2027-01-01-authority-launch-keeps-request.md`). "March policy" is the program with
a type named like one of `Authority`'s, which makes a native program run the March code.

| Program | Path | Before | After |
|---|---|---|---|
| 1,000,000 `Authority.check("IO.Console", ..)` under a frame | native, the C twin | 0.094 s | 0.089 to 0.095 s |
| 200,000 `Authority.check("IO.FileRead", path)`, scope directory does not exist | the same | 0.190 s | 0.179 to 0.191 s |
| 200,000 path checks, directories exist (7 components) | the same | 1.06 s | 0.98 s |
| 600,000 `check_layers` calls, three layers of 3 to 4 entries | the same | 0.186 s | 0.172 to 0.186 s |
| 1,000,000 console checks under a frame | March policy | 0.330 s | 0.324 s |
| the same, with a launch grant (three layers) | March policy | 0.496 s | 0.494 s |
| 600,000 `check_layers` calls (names, hosts, no scope) | March policy | 0.885 s | 0.915 s (+3%) |
| 200,000 path checks, directories exist | March policy | 1.80 s | 1.96 s (+8%) |
| 200,000 path checks, scope directory does not exist | March policy | 0.438 s | 0.534 s (+22%) |
| the same, with a launch grant | March policy | 0.822 s | 0.993 s (+21%) |

The C twin is not changed and its numbers move only by noise (about 6% between runs of one
binary). On the March policy a check that names no path costs the same. A path check costs
about 0.5 µs more: the resolved scope list is built (a list cell, an entry and a path list per
path scope reached, and one string per path for its directory form) and the entry that admits
is tested twice, once to stop the resolution and once by the decision. How much that is in
percent depends on how long `cap_realpath` takes: 8% when the directories exist, 22% in the
shortest case (a scope directory that does not exist is one `lstat`). The March policy runs in
the interpreter, on the JS target, and in a native program with a colliding type name.

A first version was 12 to 33% slower on every March-policy program. Three changes took that
back for the checks that name no path: `path_kind` tests the length before it compares with a
literal, the entry test is written out in the loop of `admits_pure`, and `layer_passes` does not
return the chain. `dir_form` tests bytes and returns a string already in directory form as it
is, so a check builds no string per scope path.

Not resolving into a list at all (deciding each entry as it is resolved) would cost nothing, and
then the walk that runs would not be the walk the laws are about.

**`--check`.** A one-line program, private `HOME`, fresh directory, three cold runs each: 5.1 to
6.8 s before, 4.9 to 5.1 s after; seven more of each after the metric below was added: median
6.7 s before, 6.2 s after (the machine was busier). One function has a new written metric:
`all_chars`, `@[decreases(len(s) - i)]`. Without it the loop is reflected when `authority.march`
is checked by itself, and not when a user program is: there the checker certifies a stdlib loop
early only from a written metric. Fifteen lemmas that reach the host parser were then neither
admitted from the manifest nor proved again in a user program, with no message. The test
"every shipped lemma is admitted from the manifest" caught it.

**Lowered code.** TIR goldens: ten post-lowering and ten post-Perceus files moved (new functions
and types; the rest is renumbering). The whole-module counts in
`test/snapshots/metrics/trmc_modulo_cons.expected` after Perceus: functions 186 to 217,
allocation sites 294 to 319, `inc` 73 to 91, `dec` 1426 to 1485. `test/test_unit_stability.ml`:
the two provenance pins of the dev build fall by three (82 to 79, 77 to 74); the hot-reload pins
do not move.

**The audit baseline** (`test/refine_audit/`): every "(user + stdlib)" line moves by 69 enforced
obligations, the number of new lemmas. Nothing became inert or unenforced.

**The refinement oracle** (`scripts/oracle-base.sh refine`, 738 fixtures against the merge base):
in 737 the only difference is the number of trusted stdlib lemmas (54 or 69 more); proved,
violated and skipped counts are the same. The other fixture is `authority.march` itself. So the
ten new symbols moved no existing diagnostic.

## Tests

`test/test_refine_stdlib_list.ml`, group `reflect-stdlib-list`:

- `pure string builtins: equal arguments give equal results, and nothing else proves`: 12
  statements that must prove (congruence for each of the ten builtins, through three of them at
  once, and through a list walk) and 15 that must not (a split joins back, a split is not empty,
  a slice is shorter, a slice has the asked length, an index is found, `contains(a, a)`,
  `ends_with(a, a)`, "ends with gives contains", lowercase twice, lowercase keeps the length,
  reverse twice, `to_int` is `None`, two different inputs give one result, lowercase is
  injective). All fifteen are true or plausible statements about the real builtins; none may
  prove, because the checker is told nothing that gives them.
- `every unknown string function has a row in the test`: a new entry of `str_fn_ops` without
  rows fails.
- 32 more `order_mutation` cases (one source line of `authority.march` replaced by a plausible
  bug that must stop the named lemma from proving), 76 in all. Every new law group has several:
  a path test turned round, `subset` and `admits` reading a path differently, an exact host that
  covers a wildcard, a wildcard with no length test, a port test that lets any port cover a fixed
  one, `host_permits` and `host_subsumes` reading different patterns, a capability compared the
  wrong way round, `subset` skipping an entry nothing covers, `admits` with `&&` for `||`, a
  resolution walk with the wrong stop test, a check that resolves nothing when a path scope is
  reached, a request read as unscoped when one entry is.
  Two of the first 31 survived and were wrong tests, which found a missing law: nothing said
  that a name scope admits only under a kind that takes a name. `scope_admits_its_sort` was added
  for it.
- the 69 names in the manifest admission list. With the list, the test "every shipped lemma is
  admitted from the manifest" found the fifteen lemmas above.
- `reflect-stdlib-sweep`, "March lemmas cover at least half the standard library", failed on a
  first version that made `subset` call `scopes_within`: the law `scope_subset` pins the shape of
  `subset`. `subset` was put back as it was.

`test/test_authority_differential.ml`: the symlink test has a third line, a scope whose own
path is a link loop (finding 3), in every runtime.

The answers did not change: the `authority` suite (79 tests: the March policy against the C twin
and `lib/caps` row by row, `test_auth_rt`, launch, mocks, frames, the size of a hello world),
`cap_conformance` (500 tests, five runtimes) and `test/stdlib/test_authority.march` pass.

# Cover 80% of the public March standard library with checked laws

**Goal.** Cover at least 2,192 of 2,740 public runtime functions with general March value or domain-specific behavior lemmas. The current inventory covers **1,372 functions (50.07%)**, two above the 50% gate. Reaching 80% requires **820** more. Another 734 functions have only closed or restricted-input proofs and receive no credit.

## Measure progress

From the repository root with Z3 available, run

```sh
dune build bin/main.exe stdlib/lemmas.verified stdlib/*.march
scripts/gen-lemma-manifest.sh --check
python3 scripts/stdlib-law-coverage.py --minimum 50
python3 scripts/stdlib-law-coverage.py --check-operations
python3 scripts/stdlib-law-coverage.py --feasibility
python3 scripts/stdlib-law-coverage.py --json
python3 scripts/test-operation-laws.py
python3 scripts/check-map-lookup.py --mutations
```

The [summary script](../../scripts/stdlib-law-coverage.py) counts distinct public runtime functions with a substantive claim over distinct, independent inputs in an admitted stdlib lemma. See [symbolic evaluation and coverage](../proof-by-symbolic-evaluation.md) for the scope of this metric. Operation specifications, assumed contracts, proof-body calls, ambient-state independence, fixed shapes and closed proofs earn zero credit. The percentage gate uses exact counts over the full API. Use the same staged stdlib and manifest in CI. JSON reports list qualifying lemmas under `covered_by` and all admitted matches under `all_lemmas`.

The initial baseline before the HTTP request batch was as follows.

| Public runtime function status | Count | Treatment |
| --- | ---: | --- |
| Covered by an admitted library law | 143 | Count once per module and function name |
| Reflected without a law | 433 | First source of new proofs |
| Only unproved laws | 0 | Keep uncovered |
| Higher-order specialization | 38 | Require a reusable theorem over callbacks |
| Outside reflection | 2,115 | Keep in the denominator and classify by blocker |
| **Total** | **2,729** | **5.24% covered** |

This snapshot spans 137 source files with public functions. The compiler reports top-level functions in loaded modules. Private helpers, ghost functions, lemmas, generated interface law copies and implementation methods are outside this metric. Track interface obligations separately. Public runtime helpers already in the API count. An imported user's theorem cannot add coverage. For direct lemma coverage a function counts when a checked theorem calls it in its statement. Calls made only inside proofs do not count.

The initial manifest contained 236 lemmas, including supporting proofs. It measures a different quantity. Public first-order reflected coverage was 143/576 (24.83%). Including the 38 specialized functions gives 143/614 (23.29%). Even a perfect score on those 614 yields only 22.50% overall. **At least 1,570 currently non-reflected functions must gain support** at the current API size. The report's `not-reflected` category includes effectful functions and missing verdicts. It does not identify the cause by itself.

## Delivery sequence

Milestones count distinct covered public functions. Numbers below are minimum cumulative targets at today's API size. Recompute each percentage by rounding up against the current total. Treat module counts as inventories to investigate, never as guaranteed proof yields.

| Milestone | Covered | Additional | Acceptance condition |
| --- | ---: | ---: | --- |
| Baseline | 143 | — | Reproducible inventory, checked manifest and strict Queue caller |
| 10% | 274 | 131 | Public behavior laws for records, classifications and transitions |
| 20% | 548 | 274 | Collection and scalar models used by ordinary callers |
| 40% | 1,096 | 548 | Checked higher-order functions, data transformations and representation bridges |
| 50% | 1,370 | 274 | General value or policy proofs over arbitrary inputs, including arbitrary-length collections |
| 60% | 1,644 | 274 | Machine-level operations and state transitions with explicit assumptions |
| 80% | 2,192 | 548 | Checked public operation contracts, audited exceptions and a sustained CI gate |

### 1. Establish the inventory and start with record laws

- [x] Report library functions and library laws independently of the caller. Include non-reflected functions, exclude proof-only helpers and check for duplicate identifiers.
- [x] Finish Queue. Its 12 public runtime functions have laws. Check a strict caller and mutations for order, size, peeks and both ends. Deque has 13/19 covered. Its six callback operations remain open.
- [x] Record the first reflection rule, reason and source span in [the JSON inventory](../../lib/refinecheck/law_coverage.ml). Distinguish absent verdicts from recorded blockers.
- [ ] Trace R6 dependencies to their underlying blockers and distinguish unsupported builtins from unreflected dependencies. For each group, record a minimal positive case and a rejected false statement. Reconcile the inventory with package exports and flag modules absent from the loaded build.
- [x] **First proof batch.** [Http request laws](../../stdlib/http.march) cover all eight getters and six direct setters. Each setter proves the new value and preservation of the seven other fields. A [strict caller](../../test/test_refine_stdlib_list.ml) composes three updates on an arbitrary request. Mutations swap a getter, ignore an update, overwrite a sibling field or drop a query. Http moved from 6 to 20 of 54 public functions. The manifest grew to 245 lemmas including two private proofs.
- [ ] Link `set_header` and `set_query` to their checked structural updates in public contracts. The private laws prove exact header prepending and replacement or removal of the encoded query. Recheck the public wrappers after the string construction work. `string_join` still needs a model. Keep the [runtime tests](../../test/stdlib/test_http.march) for sanitization, duplicate headers and query encoding.
- [x] [Channel](../../stdlib/channel.march) covers message construction, all five accessors, round trips, socket assignments and handler results (17/32). [Logger](../../stdlib/logger.march) covers level codes, ordering, clamping, entry fields and value constructors (15/54). [Plot](../../stdlib/plot.march) covers initial settings, field preservation, series construction and ordered append with unchanged layout (14/22). All 46 reflected public functions across these modules have laws. The manifest grew to 278 lemmas. Transport, log delivery and rendering remain outside these proofs.
- [x] [DataFrame](../../stdlib/dataframe.march) covers 29/134 functions. Its laws specify schema order, column names and nullability, dropping every matching column, value and builder classification, key equality, grouping, aggregate naming, CSV defaults and exact lazy plan construction. The [checker](../../lib/refinecheck/refine_reflect.ml) accepts a constructor update that forwards an opaque subtree intact. Evaluating a plan or invoking a stored callback still requires separate proof support. Use `DataFrame.CellValue` in proofs to distinguish it from Config and Msgpack values. Existing `DataFrame.Value` annotations remain available.
- [x] [Html](../../stdlib/html.march) covers 12/21 functions. The five context-specific trust wrappers and the raw wrapper round-trip verbatim. These proofs provide no guarantee of sanitization, escaping or safety. [Session.Theory](../../stdlib/session_theory.march) covers 57/57 functions, including action endpoints, exact peer and payload checks, choice handling, informedness and composition within the supported fragment. This concerns the protocol model only.
- [x] The manifest grew to 327 checked laws. All 53 newly covered public functions have admitted proofs. The [caller and mutation tests](../../test/test_refine_stdlib_list.ml) exercise all three modules.
- [x] **Reached 10% with 273/2,729 public functions and 335 checked laws.** Eight [Http laws](../../stdlib/http.march) cover the remaining 17 reflected functions. They specify built-in and extension method spellings, all ten named statuses, arbitrary integer status codes, response fields and reconstruction, and the exact 2xx and 3xx boundaries. The [strict caller](../../test/test_refine_stdlib_list.ml) combines the laws for any status, header list and body type. All 37 reflected Http functions have laws. The other 17 of 54 remain outside reflection.
- [x] Review feasibility at 10%. Keep all public runtime functions in the denominator.

#### Feasibility review at 273 covered functions

**The initial reflection inventory could not reach 80%.** The original optimistic first-order ceiling is 576/2,729 (21.11%). This includes 303 uncovered functions, of which 273 (90.1%) would have to gain laws to reach 20% without new support. Some reflected signatures still fail when used in predicates. Even if all 38 specialized functions also gain reusable proofs, the ceiling for these two groups is 614 (22.50%). At least 1,570 of the 2,115 functions outside reflection (74.23%) need a new proof route. At most 545 may remain uncovered. The inventory does not establish how many are permanently out of reach.

Run `python3 scripts/stdlib-law-coverage.py --feasibility` to refresh the totals. For each non-reflected function, the JSON inventory now records the first blocking rule, reason and source span in `blocker`. A null blocker means no verdict. At this milestone all 2,115 have verdicts. Each function appears once, even when several rules apply.

| First blocker | Functions | Proof route to investigate |
| --- | ---: | --- |
| R6, unavailable callee | 1,678 | 1,135 cite another unreflected function. Trace dependencies before modeling the other 543 calls, including string operations. |
| R3, effects | 172 | Check transitions and exact emitted effects against implementations. |
| R4, possible failure | 109 | Prove guards on valid inputs or specify errors explicitly. 103 cite panic. |
| R7, higher-order use | 80 | Prove callback contracts and reject effectful substitutions. These are separate from the 38 specialized functions. |
| R8, unsupported type or contract | 51 | Extend sort encoding where the runtime representation is understood. |
| R2, termination | 17 | Seek metrics for nine uncertified functions. Keep eight diverging operations out of total-function reasoning. |
| R9, assumptions | 5 | Require checked implementations before awarding credit. |
| R5, exhaustiveness | 3 | Cover missing cases and test them. |

Prioritize string construction and Map lookup alongside the next collection proofs. The first blocker names `string_concat3` for 29 functions and `Map.get` for 28. These counts describe dependencies, not promised gains. Recount after each change. Start effect models before exhausting pure candidates because the number of effectful functions hidden behind R6 is unknown.

Range baseline from `--check --stdlib-source --reflect-report stdlib/range.march` shows R4 for `size`, `is_empty` and `new_step` due to zero-step panics. Both `first` and `last` have R6 through `is_empty`. Preserve zero-step rejection and address floor division and overflow before claiming exact sizes.

### 2. Reach 20% with collections and values

- [x] The first batch added 15 laws covering 14 more public functions. The manifest contains 350 laws. **259 more functions** are needed for 20% (546/2,729).
- [x] [List](../../stdlib/list.march) proves empty and singleton contents and the length of a cons. [Tuple](../../stdlib/tuple.march) proves its zip agrees with List.zip even for unequal inputs. Unzipping recovers both inputs when lengths agree. Tuple now reuses the List unzip implementation.
- [x] [Duration](../../stdlib/duration.march) proves signed millisecond conversion and scaling. [Decimal](../../stdlib/decimal.march) proves construction, negative scale clamping, the zero test, absolute value and multiplication through coefficient and scale. These proofs use mathematical integers. Machine overflow remains a separate obligation.
- [x] [Range](../../stdlib/range.march) proves default endpoints and the exclusive stop test for nonzero steps. The checked return contract for `is_empty` uses that test after the zero-step guard. The first batch covered `new`. Runtime witnesses cover descending, empty, one-element and zero-step cases.
- [x] Prove `first` and `size` for every nonzero step. The checker recognizes a leading zero panic only when its translated guard contradicts the parameter refinement. The size law specifies zero for empty ranges and an exact count by endpoint quotients and signed remainders otherwise. It uses mathematical integers. [Runtime tests](../../test/stdlib/test_range.march) cover zero-step panics, representable sizes near both integer limits and overflow of the size itself.
- [x] [String](../../stdlib/string.march) proves byte-size addition, both empty identities and the exact emptiness condition for concatenation. Reflection models ordered two-part, three-part and variadic construction. Ground facts describe bytes, with no general rules for code points or slicing. [Caller and mutation tests](../../test/test_refine_stdlib_list.ml) cover a descending range, dropped bytes, incorrect counts and a wrong first element.
- [x] [Map](../../stdlib/map.march) proves leaf selection given the comparison result and preservation or rejection of an entire collision bucket by hash. [Runtime tests](../../test/stdlib/test_map.march) force collisions and check that a hash miss skips comparison. Both laws concern production helpers. The general membership contract on `get` remains assumed and earns no credit. Its next dependencies include `key_hash`, comparator semantics, bitmap routing and recursive search. Disambiguate the private `HEntry` types in Map, Hamt and HashMap before stating laws over full nodes.
- [x] Seven new laws bring the manifest to 357. Five more public functions have proofs, leaving **254 more** to reach 20% (546/2,729).
- [x] Recount after string construction. The first-order inventory is now 615 functions, with 323 still uncovered. Another 38 have higher-order candidates. At least 1,531 of the 2,076 outside reflection need a proof route for 80%. No first blocker cites a `string_concat` primitive. Six cite `string_join` and 28 still cite `Map.get`.
- [ ] Follow the [verification roadmap](2026-12-14-march-verification-roadmap.md) for Map, Set and HashMap. Prove insertion, lookup, overwrite, deletion, unrelated-key preservation and size against production representations. Exercise collisions and bitmap boundaries. Require checked equality and hash premises.
- [ ] Add pure record and variant models for Json values, encoders and error paths. Prove the exact tag and payload. Pair each family with a wrong-branch or dropped-field test. Even covering all 303 reflected functions still uncovered at the 10% milestone leaves little margin at 20%, so start the next checker work in parallel with this batch.

### 50% public March lemma checkpoint

- [x] Added 20 ordinary March lemmas for frame overhead, TLS configuration projections, protocol constants and JSON error context. Three [Topology](../../stdlib/topology.march) lemmas cover ranked and unranked placements and settlement without a rejoin. The manifest includes these supporting and closed proofs independently of the coverage gate.
- [x] [ValueLaws](../../stdlib/value_laws.march) checks exact input/output equations for collections, encoders, parsers, vectors and other public functions. Many inputs and expected results come from published examples. See [proof by reduction](../proof-by-reduction.md) for the proof rule and its limits. Follow up with quantified laws and caller tests for these APIs.
- [x] The [production Map lookup proof](../todos/2026-11-06-prove-map-set-contracts.md#production-lookup-under-the-path-invariant) passes 46 isolated obligations and nine mutation controls. It is conditional on the hash-path invariant and a stable hash and comparator. The March lemmas cover concrete lookups, including a collision. They do not discharge the general membership assumption.
- [x] Recount the original [symbolic lemmas](../../stdlib/general_laws.march) with the independent-argument rule. The corrected baseline is 316 public functions. Keep the operation mutation suite separate.
- [x] Add [arbitrary-input laws](../../stdlib/unrestricted_laws.march) for collections, typed fields, SIMD, protocols and response handling. Only the caller earns credit for an `on_result` proof.
- [x] Check [denial policies](../../stdlib/denial_laws.march) for all inputs, including both source and destination permissions for copy and rename. Test incorrect targets, premature effects and swallowed errors.
- [x] Reach the 50% gate of 1,370 public functions. The current 1,372 include checked policy proofs. The 1,121 separate operation checks contribute zero to the count.
- [x] Check ordered calls, including the key reaped after a Vault mutation and the request passed from one HTTP header step to the next. Reject swapped calls, stale arguments, reused replies and discarded results.
- [ ] Continue reviewing the strength of each family and mutating implementations. A function can qualify for one behavior while other cases remain open. For example, the parser repetition laws cover initial failure and stopping conditions. They leave the full sequence of successful parses open.

### 3. Complete the higher-order and data models

- [ ] Let callers pass a pure callback with a checked contract. Start with identity and composition for List, Option and Result, then filter membership and fold order. Reject impure substitutions and comparators lacking the required ordering laws.
- [ ] Use the six remaining Deque operations as the first complete module test. Relate map, filter, both folds, any and all to the corresponding operations on `to_list`. Use a noncommutative fold to distinguish direction.
- [ ] Model bytes, strings and array slices with explicit indexing units, bounds and conversion failures. For DataFrame (134 public functions), prove schema, row count and order through selection, renaming and slicing before joins. Every model needs a checked link to the production operation.

### 4. Reach 60% with machine arithmetic and transitions

- [ ] Establish fixed-width, overflow, rounding and exceptional-value semantics before lifting scalar laws to NativeArray and Simd. Begin with lane order, bounds, update locality and conversions. Check native and interpreter behavior at boundary values. A differential test alone earns no law credit.
- [ ] Extend the existing Actor.Theory and Session.Theory work to concrete handlers. Start with mailbox ordering, legal transitions, unchanged fields on rejection and exact emitted intents. Prove that Topology, Control and ClusterNode operations implement their models. Keep environmental assumptions in the report.

### 5. Reach 80% with checked effect boundaries

- [ ] Specify observable outcomes for effectful APIs using explicit state, requests, replies, failures and traces. Start with a file read or write, an HTTP response and an actor send. Check that the implementation refines its transition and that failures preserve the claimed state. A pure model alone covers only the model.
- [ ] Prove public operation contracts with March lemmas over the runtime function. Keep independent operation checks and assumptions outside the coverage numerator. Report transitive trusted dependencies. Require mutation tests that drop, duplicate or reorder an effect.
- [ ] Audit all remaining exceptions by module and reason. Retain unsupported APIs in the denominator. Publish the inventory, proof results, uncovered list and replay commands alongside the release.

## Merge and release checks

1. Run fresh manifest verification and the affected standalone module checks. Require a strict external caller, runtime witnesses and at least one rejected implementation change per behavior family. Inspect the proof report for skipped obligations and new trusted dependencies.
2. Review theorem statements for observable claims. Reject tautologies, unreachable premises and unrelated calls added solely for credit. Use law strength mutations where supported. Mark undecided and ungenerated tests separately.
3. Store the per-function inventory in CI. Compare against the merge base by module and function, report additions, deletions and losses, and require review for visibility or scope changes. Track both the absolute count and the percentage. Adding an API must not silently lower the target.
4. At each milestone, ratchet the minimum on the full public denominator. At release require `5 * covered >= 4 * total` on a clean build, no unexplained coverage losses, and no assumption-only entries counted as proved.

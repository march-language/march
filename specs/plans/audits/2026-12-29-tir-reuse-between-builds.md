# How much TIR work repeats between two dev builds (experiment S2)

Date: 2026-12-29. Experiment S2 of `specs/plans/2026-12-29-resident-compiler-plan.md` (§5). It decides
R4 in that plan.

## The answer

**A narrow go, for one design only, and on disk.**

| question | answer |
|---|---|
| Share of TIR time spent on functions whose input is identical to the last build | **73–76%**, for all eight edits |
| The rest | 24–25% is whole-program work; under 2% is functions that really changed |
| Left after costs, keys built pass by pass | **nothing**: the keys cost 8.0–10.6 s, to save 4.7 s |
| Left after costs, keys chained from pass to pass, results on disk | **51–54%** of TIR time (3.2–3.9 s here) |
| The same, results in memory | about 55–58% |
| Memory against disk | **0.3 s** per edit. The rule asks for more than 1 s, so: **disk** |
| Do unstable names matter? | Little for time (at most 1.6%). A lot for the number of functions: 1,024 instead of 13 |

"Chained" means that a function's input digest for one pass is the output digest stored for the pass
before it. A function that did not change is then never read or hashed again. Only the facts about
*other* functions are looked up.

**How sure.** The 75% is solid: every run of every edit was between 73% and 76%. The 51–54% is not
far enough from the threshold to be safe. It is built from costs measured one by one, not from a working
cache. With the slowest run of every cost it is 43–47%, with the fastest 53–56%. Read it as "about half".

**One pass is a clear go alone: borrow inference.** It takes 0.7 s here, 92% of it per function. A
standalone cache of its answers saves at least 0.35 s after hashing, and stores about 0.1 MB.

*Added later the same day:* borrow inference was restructured instead of cached, which saves more (0.5 s) and
needs no store (`specs/progress/2026-12-29-borrow-inference-callees-first.md`). The tables here are from
before that change.

Times are from a machine about 1.4 times slower than the plan's: TIR takes 6.3 s here and 4.4 s there.
Half of 4.4 s is about 2.2 s per edit.

## Per pass

The one-string edit in a handler; the other edits have the same shape. Milliseconds, medians of 5 runs.
*Repeated* is time spent on functions with identical input. *Keys* is the chained cost of finding that
out. *Left* is repeated minus keys, before the shared costs in the next section.

| pass | wall [range] | per function | repeated | whole-program part | keys | left |
|---|---|---|---|---|---|---|
| erase proofs and ghost code | 398 [388–433] | 206 | 100% | 192 | see below | 0 |
| lower | 627 [616–673] | 462 | 100% | 165 | 67 | 395 (63%) |
| dependency grants (`auth_rt`, `auth_native`) | 254 [243–258] | 185 | 100% | 68 | 38 | 147 (58%) |
| TRMC | 25 [25–26] | 25 | 100% | 0 | 8 | 17 |
| prune before Mono | 80 [80–83] | 43 | 100% | 37 | 0 | 43 |
| Mono, `Tvar_canon` | 187 [185–218] | 148 | 100% | 39 | 29 | 120 (64%) |
| `Html_dps` | 151 [150–162] | 138 | 100% | 13 | 26 | 112 (74%) |
| Fusion | 28 [28–43] | 18 | 100% | 10 | 4 | 14 |
| Defun | 54 [53–78] | 50 | 100% | 3 | 54 | −3 |
| early DCE | 52 [51–53] | 35 | 100% | 17 | 0 | 35 |
| Portable check | 64 [64–65] | 21 | 100% | 44 | 0 | 21 |
| `Hof_spec` | 90 [89–92] | 52 | 100% | 38 | 2 | 49 |
| known-call, beta-ADT, join-points, simplify (before Perceus) | 62 [61–68] | 58 | 100% | 4 | 7 | 52 |
| **borrow inference** | 709 [685–826] | 651 | 100% | 58 | 42 | **610 (86%)** |
| **Perceus** | 537 [531–656] | 484 | 100% | 49 | 78 | **406 (76%)** |
| Drop | 207 [201–308] | 171 | 100% | 36 | 34 | 137 (66%) |
| Escape | 146 [131–200] | 129 | 100% | 17 | 57 | 72 (49%) |
| capability attribution | 243 [236–343] | 172 | 100% | 72 | 0 | 172 (71%) |
| opt: inline | 340 [325–383] | 289 | 99.9% | 51 | 63 | 226 (67%) |
| opt: single-use-inline | 575 [568–590] | 256 | 99.5% | **319** | 121 | 134 (23%) |
| opt: DCE | 601 [598–624] | 475 | 99.9% | 127 | 96 | 378 (63%) |
| opt: everything else | 406 [398–434] | 306 | 99.7% | 103 | 19 | 285 (70%) |
| CAS hash, hash tables | 331 [312–478] | 264 | 99.5% | 68 | 19 | 244 (74%) |
| **total** | **6,261 [6,049–6,849]** | 4,707 | **4,702 (75%)** | 1,554 (25%) | 748 [643–876] | |

"100%" is rounded: the edited function is a miss in every pass that reads it.

## The other edits

Repeated time as a share of all TIR time. Each edit is compared with a build of the unedited source.

| edit | repeated, today's names | normalised | functions not repeated: today / normalised | left, disk |
|---|---|---|---|---|
| a string in a handler (`packages_handler`) | 75.0% | 75.0% | 12 / 12 | 52% |
| a list element in a leaf (`name_policy`) | 74.2% | 75.2% | 1,024 / 13 | 51% |
| a number in the most used module (`packages`, named by 37 files) | 75.0% | 75.0% | 12 / 12 | 52% |
| text in a template (`pages`) | 75.3% | 75.3% | 6 / 6 | 53% |
| two comment lines above a function (`packages`) | 75.0% | 75.2% | 98 / 0 | 54% |
| a new `let` with a lambda (`packages`) | 73.7% | 74.8% | 1,058 / 42 | 51% |
| type edit: the `Email` record gains a field | 74.5% | 74.5% | 66 / 65 | 53% |
| an added function with a lambda, and a call to it | 74.1% | 75.3% | 1,315 / 42 | 54% |

How widely the module is used made no difference: a body edit reaches only the functions that inline it.
The timings of the last row are the noisiest (6.2–8.4 s).

## Names

Two builds differ in names almost only **before and during Mono**. Lowering calls an unsolved type
variable `_<checker counter>`, and the counter moves with most edits. In the leaf edit that changes 1,014
of the roughly 10,000 functions up to Mono, and 12 after it. `Tvar_canon` renames the variables after
Mono, and lambda and temporary names are already numbered per function, so later passes are stable.

The gap is 1.0–1.6% of the time, because the passes before the rename are cheap. What would close it:
number residual type variables by position within the function *while lowering*
(`specs/todos/2026-12-26-tir-hash-sees-type-variable-numbers.md`). It is worth doing before R4 because
of the misses it removes. Without it a cache recomputes, and stores again, 1,000 functions per edit.

Spans matter only at the entry: a line added above a function changes the spans in its AST, but not its
TIR. A digest of the AST without spans removes those 98 misses. The spans are still needed to look up
types.

## Costs

| cost | ms, median [range] | disk | memory |
|---|---|---|---|
| chained keys: look up the facts of other functions and digest them, all passes | 748 [643–876] | ✓ | ✓ |
| hash the source of each lowered function, once | 147 | ✓ | ✓ |
| find 219,000 keys in a table | 32 [31–44] | ✓ | ✓ |
| read the stored keys and name lists (22 MB) | 65 [64–89] | ✓ | |
| build the table | 49 [42–77] | ✓ | |
| read the final TIR (8.3 MB, 5,727 functions) | 92 [69–314] | ✓ | |
| write the store again | 84 [73–158] | ✓ | |
| **total** | | **1,217** | **927** |

For the handler edit: 4,702 repeated, minus 206 for erasure (next paragraph), minus 1,217, leaves
**3,279 ms of 6,261, or 52%**.

- **Erasure is not worth caching per function.** It would save 0.2 s, and hashing the AST of every
  function costs 0.5–0.7 s for each of its three walks. It has to be reused per module, by the result of S1.
- **Pass-by-pass keys** (hash every pass's input, remembering the digest of a value that did not change)
  cost 8.8 s [8.0–10.6]. Almost every pass rebuilds the functions it visits, so there is nearly always
  something new to hash.
- **Storing every pass's output** takes **420 MB** marshalled. The final TIR takes 8.3 MB, the lowered
  functions 5.6, the TIR before `Opt.run` 9.3. A chained store needs the final TIR, the key table, and
  bodies at a few places where a miss can start.
- **Comparing instead of hashing** (needs both builds in memory) is cheap: 31–35 ms for one stage.
  It does not help with the facts, which are most of the cost.

## What each pass reads

From the source, and checked (see "Method"). "Types" means the definitions of the types the function
mentions, and of the types those mention.

| pass | besides the function itself |
|---|---|
| lower | the checker's type for each span; what each name resolves to |
| grants, captures | the grant of its package; which callees reach an authority check; signatures of named functions |
| TRMC, Fusion | types |
| Mono | type arguments; callee signatures; impl table rows of the names it mentions; types |
| `Html_dps` | which callees render a template, their bodies, which are impure |
| Defun | which names are top-level; captures of its own lambdas |
| `Hof_spec` | static closure parameters of callees, and how many clones they have (order-dependent, limit 16) |
| known-call | arity of the apply functions, and whether they are erased |
| join-points, beta-ADT, cprop, struct fusion | nothing |
| simplify, fold | whether the program defines its own `not` |
| borrow | bodies of its own call cycle; final modes of callees outside it; types |
| Perceus | modes, return types, extern flags and useful clone positions of callees; types |
| Drop | own modes; whether its environment owns its captures; which names are module functions; types |
| Escape | which parameters callees retain; types |
| inline, single-use-inline | **bodies** of the callees that will be inlined; its own instance counter |
| opt DCE | which callees are impure |
| CAS hash | hashes of callees; types |

## Passes that need a whole-program answer

They have one shape: read each function once, then solve something over the call graph. The first part
repeats like any other. Only the second is in the "whole-program part" column (1.55 s in total).

| answer | read from each function | whole-program part |
|---|---|---|
| single-use inlining: how often is each function referred to? (5 rounds) | the names it mentions | 319 ms, the largest |
| erasure: which names are only lemmas or ghost code? | names bound and used | 192 |
| lowering: name tables, imports, lazy demand | the declarations | 165 |
| reachability: three prunes, and one per `opt` round | the names it mentions | part of 37 + 17 + 127 |
| impurity (`Purity`, and a second copy in `Html_dps`) | whether it is impure itself, and its callees | part of 127 + 13 |
| capability attribution | capabilities used directly; callees | 72 |
| who reaches an authority check | callees | 68 |
| borrow modes, retained parameters | owning uses; callees | 58 + 17 |
| call-graph components for the CAS hash | callees | 68 |
| kind table, collision set | types only, no functions | under 5 |

**Borrow and retention are the good surprise.** They are fixpoints over the whole program, but a
function's answer depends only on its own call cycle and on the final answers of its callees. So 92% of
borrow's time can be reused by walking the components of the call graph.

## Method

- forgepm at `0ace563`, March at `4d86333f`, 4-core Linux cloud machine, z3 4.16.0. The compile command is
  the one `forge build` issues, run alone. Each compiler binary got three warm-up builds.
- The probe (`lib/tir/reuse_probe.ml`, in a separate commit **not for merging**) wraps every per-function
  loop of every pass between erasure and the hash tables: 62 loops, 643,000 rows per build. A row has the
  time, a digest of the function, a digest of the facts, and a digest of the result.
- Digests and times come from different builds. The digest build is slow (85 s). Times come from builds
  that only read the clock: 5 per edit, interleaved.
- Normalised digests replace each compiler-made number by its order of appearance in the function.

**Checks on the instrument**

- Two builds of one source: 100.0% repeated, in every loop.
- The handler edit marks the edited function in every pass that reads it, and in `opt` also the
  functions it is inlined into. Nothing else.
- **Identical input must give identical output.** For today's names there were 0 violations in all eight
  edits. The check can fail: with the facts left out it finds wrong reuse in all five edits I tried,
  for example 284 functions in `lower` for the leaf edit.
- With normalised names the CAS hash does fail it (421 rows), as it must: its result is a hash of the
  real names. A cache on normalised names has to rename the results it returns.
- The probe does not move the baseline. TIR stages: unmodified compiler 6.35 s [6.21–6.82], probe
  switched off 6.24 s [6.11–6.75].

## Not checked

- **No cache was built.** Costs were measured separately and added. Not included: garbage collection
  with the store in memory, and rewriting the whole-program parts to work from stored lists.
- One program, one machine, Linux only. No signature edit, new impl, deleted file or branch switch.
- Each edit was compared with the unedited source, not with the edit before it.
- For lowering I recorded types and resolved names. It also reads constructor and interface tables. The
  output check found no error from that, but these edits hardly change those tables.
- Release and hot-reload builds, `forge test`, and the second lowering inside `march check`.

## What this means for R4

1. **Do not add caches pass by pass.** Hashing eats the gain. R4 needs one chain of keys from lowering to
   the final TIR, with every fact from the table above in it. That is a change to every pass, for about
   2.2 s per edit on the plan's machine. A missing fact is a miscompile, so the "same input, same output"
   check has to become its verify mode.
2. **Build it on disk.** The server gains 0.3 s here. S2 gives no reason to build one.
3. **Start with what pays alone:** name type variables by position while lowering, then cache or
   restructure borrow inference by call-graph component. Measure again before the full chain.
4. **The limit is the whole-program part.** Even a perfect cache leaves 1.55 s of the 6.3 s. The
   reference counts of single-use-inline are the largest piece, and can be fixed without any cache.
5. **Fewer, larger steps would widen the margin.** The five `opt` rounds are 40% of the key cost. One key
   for a run of passes, instead of one per pass, was not tried.
6. **Decision 5 of the plan (cross-module inlining in dev builds): leave it.** It does not limit TIR
   reuse. An edit reached 6 to 13 functions through inlining.

# S1: how much typechecking an edit could reuse (2026-12-29)

Experiment S1 of `specs/plans/2026-12-29-resident-compiler-plan.md` (§5). The question: after a
small edit, how much of a project's typechecking could be reused, and is a file on disk as good a
place to keep it as the memory of a server?

## Answer

- **The cutoff works.** 56 of 59 body edits (95%) leave the module's interface unchanged. The bar
  was 70%. Only the edited module is then rechecked: 15 to 109 ms.
- **The cost bar is missed.** One edit costs **1.74 s**, against 3.85 s today. The bar was 0.8 s.
- So by the rule in the plan this is a **no-go for R3 as it stands**. The module work is not the
  problem: 0.97 s of the 1.74 s is whole-program work at the end of the check, and 0.39 s is getting
  to the installed dependency layer.
- **Use the disk, not a server.** All of forgepm's module results are 3.3 MB and take about 55 ms to
  read and install. Keeping everything in memory would save about 0.3 s per edit. The bar was 1 s.
- **Do one thing first, whatever happens to R3.** 0.60 s of every typecheck solves capabilities, and
  88% of the functions solved belong to the stdlib and dependencies. **Done since**, in a simpler way
  than this report first proposed: solve in one pass, with nothing stored
  (`specs/progress/2026-12-29-capability-solve-in-one-pass.md`). The numbers below are from before it.

| criterion | bar | measured | |
|---|---|---|---|
| body edits that keep the hash | at least 70% | 95% (56 of 59; 95% interval 86–98%) | met |
| one edit, loading from disk included | under 0.8 s | 1.74 s (range 1.69–1.80, 7 runs) | **missed** |
| memory better than disk | more than 1 s per edit | about 0.3 s | **no: use disk** |

**How sure.** The first and third answers are far from their bars and would survive large errors.
The second is a miss by a factor of two on this machine. This machine is slower than the plan's:
3.85 s here for what the plan measured as 2.6 s (at a slightly older commit). Scaled by that ratio
the edit costs about 1.2 s, still a miss. After the fixes listed below it would be close to the bar,
and then the machine decides.

## 1. What a module's interface is

I read the interface off the source: everything that checking module `M` leaves behind and that the
check of another module reads. There are three ways out of a module.

**The environment.** The `DMod` arm of `check_decl` (`lib/typecheck/typecheck.ml`) ends in one record
update. The fields it changes are the only ones a later module gets.

| in the hash | why |
|---|---|
| type schemes of public functions and values | a caller instantiates them. 96% of forgepm's public functions have no annotation (757 of 792, `2026-12-21-typecheck-order-audit.md`), so the type comes from the body |
| types, constructors, records | annotations, patterns, field access |
| which names are functions, their arity, and the arity they call each callback with | checked at each call |
| `needs`, proof capabilities, always-linear types, `cap no_panic` | read by importers |

**Shared tables.** The typechecker has nearly 60 mutable tables and lists that a
module's check adds to. Most are read only under spans of the
module's own file, or only by the sweeps at the end. These are read by other modules:

| in the hash | why |
|---|---|
| **capabilities each public function reaches** | `import M` requires what the functions *used* from `M` reach, through any number of calls (`import_required_caps`). So a body edit can change another module's errors |
| actor names and `init` signatures | `spawn` |
| type variables that accept linear values | keyed by the variable's *number*, so the hash marks the variable instead |
| deprecation messages, `@[net_dest]` parameters, names of module-level `let`s | warnings at the use |

**One flat namespace.** Type, constructor, record, interface and impl names are visible to every
module, imported or not. A module can also expand a record it never names. One hash covers all of
them for the whole project, and if it changes everything is rechecked. This is safe and coarse.

**Left out on purpose:**

- **Spans.** Function definitions carry their position. With positions in the hash only 20 of the 59
  body edits (34%) keep it, because an edit moves the functions below it.
- **Type-variable numbers.** Variables are lettered in order of appearance.
- **The order of constraints.** It is the order the body produced them in.
- **Names of private functions.** Only error texts read them.

**The order-dependent re-export**
(`specs/todos/2026-12-26-phantom-sibling-reexport-is-order-dependent.md`) is covered when it happens:
the phantom names are in the module's environment change, so in its hash. No forgepm module showed a
problem from it.

## 2. Is the hash right?

The prototype does not only hash. It stores each module's result and runs a second check that reuses
a stored result when the module's source and the hashes of the modules it uses are unchanged. I
compared that check with a plain one: every diagnostic, the type of every expression, every top-level
scheme and every function's capabilities (407,170 lines on forgepm).

**Made-up edits** to `Forgepm.Web.ClientIp`, which seven module groups use. In all 15 the reusing check gave
the same result as the plain one.

| edit | hash | groups rechecked (of 105) |
|---|---|---|
| change a literal; rename a local; add an `if`; add a line above a function | same | 1 |
| add or rename a private function | same | 1 |
| annotate a parameter or a result with the type it already had | same | 1 |
| result type changes, unannotated | changed | 8 |
| add a parameter; rename or add a public function; add a `needs` | changed | 8 |
| the body starts to use a capability | changed | 14 |
| add a public type | changed | 105 |

**The comparison can fail.** With the interface test switched off, the result-type edit differed in 80
lines and the added parameter in 42: errors in the callers were missed.

**Real edits.** The same comparison ran on 42 commits. 38 were identical. The other four differ in one
line each, always the same one, and it is an existing bug: a name used in one module can silence the
"unused import" warning of another
(`specs/progress/2026-12-29-unused-import-warning-lost-to-another-module.md`, fixed since). The reusing check prints
the warning; the plain check loses it.

## 3. Real edits from forgepm's history

**The rule.** Take commits on forgepm's `main`, newest first, first-parent, no merges, that modify an
existing `.march` file under `lib/` or `config/`. Skip a commit when the number of type errors differs
before and after it. Take the first 30. They run from `0ace563` to `db063e5`; one candidate (`28a06ec`)
was skipped. Each commit was compared with its parent, using today's compiler and dependencies.

An edit is one existing module changed by one commit. It is sorted by comparing the two syntax
trees, not by hand:

| what changed in the module | edits | hash kept | kept if spans counted |
|---|---|---|---|
| only comments or positions | 1 | 1 | 0 |
| only bodies | 46 | 44 | 20 |
| bodies and private functions | 12 | 11 | 0 |
| **body edits, total** | **59** | **56 (95%)** | **20 (34%)** |
| imports or `needs` | 6 | 2 | 0 |
| public declarations | 38 | 0 | 0 |

The commits also added 21 modules.

The three body edits that changed the hash all changed the interface for real. Two changed the
inferred type of an unannotated public function (`browse_page` and `fetch_with`). One made four page
functions reach `IO.Process`.

Per commit:

| | commits | groups rechecked, median | range |
|---|---|---|---|
| only body edits | 10 | 1 | 1–11 |
| anything else | 20 | 11 | 2–104 |

Five of the 20 added or changed a type, and rechecked almost everything because of the flat
namespace. A finer rule (recheck only modules that mention a changed name) would help those.

## 4. What an edit costs

forgepm at `0ace563`, the compile's typecheck, dependency layer hitting, one string changed in
`lib/forgepm/api/packages_handler.march` (the plan's edit). Milliseconds, medians. Runs of the
variants alternate.

| | today (6 runs) | reuse, from disk (7 runs) |
|---|---|---|
| program order, layer key, read the layer | 178 | 172 |
| install the layer | 229 | 217 |
| read and install 105 stored results | – | about 55 |
| check the modules | 2,451 | 48 |
| hash the type names; digest the sources | – | 146 |
| cut out, hash and store the new result | – | about 100 |
| sweeps at the end of the check | 980 | 970 |
| **total** | **3,854** (3,676–5,373) | **1,742** (1,693–1,801) |

The rows do not add up exactly: they are medians, and small steps are left out. For the largest
module (`pages.march`) the recheck is 109 ms and the total 2.01 s (1.76–2.46, 5 runs). For a small one
(`client_ip.march`) they are 15 ms and 1.89 s (1.72–2.14, 5 runs). Those two sets ran during a noisier
spell.

### What costs the time that is left

| whole-program step | ms |
|---|---|
| solve the capabilities every function reaches | 602 |
| dependency grants | 175 |
| deferred sites, races, retired forms | 90 |
| the entry module's `needs` | 54 |
| tail calls and the rest | about 40 |

The first row can almost disappear (see "Answer"). About 200 ms more is the prototype's own waste: it
hashes all type names from scratch and finds the new result by scanning whole tables. Without those
three an edit would cost about **1.0 s** here. That is an estimate, not a measurement. Going below
0.8 s on this machine then needs the grants check or the layer install to get cheaper too.

## 5. Can one module's result be separated?

**Yes, for every module group of forgepm.** The dependency layer is one value because modules could
share type-variable cells. They no longer do once a module group is closed (`close_dep_group`): of 680
unsolved variables in the project's results, none is in two groups and none belongs to the layer.

**Cycles are small in the project.** Modules in a cycle have to be stored together.

| | groups of more than one module |
|---|---|
| forgepm (107 modules, 105 groups) | one of 3: `Forgepm.Web.PageCache`, `DetailCache`, `DocsCache` |
| dependencies | 18 (`Conduit.*`), 5 (`Conduit.Dashboard.*`), 2 (`Depot.Gate` and bastion's `Gate`, a known false cycle) |

**Four things have to be handled first.** The prototype handles the first two.

1. **Variable numbers collide.** Results made by different builds reuse the same numbers, and some
   tables are keyed by them. Start each build's counter above every stored number.
2. **Two values hold more than the module.** A record's home definition holds a whole environment, and
   a discarded-result record holds the diagnostics list. Both must be replaced on store and rebuilt on
   load.
3. **Stored results hold positions in other modules.** `cap_leaves` stores where a callee is
   *defined*, and the final sweep looks it up by position. In a two-module fixture, adding a comment
   line above `Aa.op` made the reused `Bb` print a false "result is discarded" warning. These must
   refer to functions by name. Error labels that point into another module have the same problem.
4. **The import index was shared by all modules** (the bug above, fixed since).

## 6. Disk or memory

| | size | marshal | write | read | unmarshal |
|---|---|---|---|---|---|
| one module group, median | 14 KB | 0.18 ms | 0.03 ms | 0.01 ms | 0.12 ms |
| one module group, largest (`Pages`) | 429 KB | 6.9 ms | 0.16 ms | – | 2.8 ms |
| all 105, one file each | 3.4 MB | 44 ms | 4 ms | 3 ms | 20 ms |
| all 105, one file | 3.3 MB | 58 ms | 1.4 ms | 2.4 ms | 20 ms |

The per-group columns are maxima taken separately; one read outlier of 21 ms is left out of the table.
With the page cache dropped before the run, reading takes 10–18 ms for 105 files and 4–6 ms for one
file (5 runs each). Half of the bytes are function bodies kept for the capability rows.

What a server would save per edit, by keeping the installed state:

| | ms |
|---|---|
| read and install the dependency layer | about 265 |
| read and install the project's results | about 55 |
| **total** | **about 320** |

This is a sum of measured parts; I did not build the server variant. It leaves out the fork (about
25 ms per GB, from the plan), which would make the server's case slightly worse. Even if the server
also avoided the layer's key and the module ordering (another 0.1 s), it would be well under 1 s.

One file per module is the better layout: an edit then rewrites 14 KB instead of 3.3 MB, and reading
costs the same.

## 7. What this means for R3

- **Do not build R3 on a server.** Nothing here needs one.
- **Order of work.** First make the capability solve cheap; it stands alone, and is done.
  Then measure again. With it, R3 would bring an edit's typecheck from about 3.3 s to about 1.0 s here.
- **The plan's estimate for R3** (10.1 s to about 8 s) is a little high. Today's prototype saves 2.1 s
  on this machine, or about 1.4 s scaled to the plan's.
- **If the 0.8 s bar is kept, R3 waits.** If the bar is "worth more than 1 s per edit", it passes. That
  is a decision for the plan, not for this experiment.
- **R3 has to include** the four items of §5, a verify mode like the layer's, and a rule for type names.
  Rechecking everything when one changes is correct and would be a fine first version.

## 8. Not checked

- **`march check`.** Only the compile's typecheck was measured. `march check` runs beside it with
  different switches and would need its own results or a shared key.
- **Later stages.** I compared the typechecker's output, not the binary. A reused module keeps its old
  variable numbers, which changes some hashes in `lib/tir`
  (`specs/todos/2026-12-26-tir-hash-sees-type-variable-numbers.md`).
- **One project.** forgepm declares no actors, no impls and no linear types, so those parts of the
  interface are read from the source and not exercised.
- **Commits are bigger than saves.** A commit is many saves. The share for single saves is probably
  higher, but I did not measure it.
- **Edits in one commit are not independent**, so the 86–98% interval is somewhat too narrow.
- **Old commits, new compiler.** 29 of the 30 commits have type errors on both sides, because the
  stdlib and dependencies have moved on: 4 to 11 errors, in at most 5 modules where I looked. Leaving
  out the one body edit in such a module gives 55 of 58 (95%).
- **A chain of edits.** Each reuse run started from a full check. Results written by one reusing build
  and read by the next were written, but not read back.
- **macOS.**

## 9. How to repeat it

The code is commit `74265442`, which was taken off the branch again: `lib/typecheck/s1_probe.ml`, a block
in `lib/typecheck/typecheck.ml`, and the scripts in `scratch/s1/`. Its switches are named `S1_*`,
because a changing `MARCH_*` variable changes the layer's key.

```
S1_SAVE=DIR S1_HASHES=FILE    write each module's result, and its hashes
S1_LOAD=DIR [S1_MODE=blob]    reuse them
S1_SUMMARY=FILE               every diagnostic, type, scheme and capability, to compare
S1_UNSOUND=1                  ignore changed interfaces: the comparison must then fail
S1_TIMES=1 S1_SIZES=1 S1_SHARE=1 S1_ALT=1   times, sizes, shared variables, the capability solve
S1_EXIT=1                     stop after the typecheck
```

Every timed run used `MARCH_TYPECHECK_LAYERS_DEBUG=1`, and runs that did not print `hit` were dropped.
Machine: 4 cores, Intel Xeon at 2.10 GHz, 16 GB, Linux, OCaml 5.5.1, March `4d86333f`.

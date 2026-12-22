# E2: which programs typecheck differently in dependency order (2026-12-21)

Package E2 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` (§5), for
`specs/plans/incremental-compiler-plan.md` Phase 4 and its open decisions 2 and 3 (§9).
A3 PR 4 wants to cache a dependency's typecheck as a closed layer. That is sound only if
checking the package alone infers what a whole-program check infers. This audit measures
how far today's compiler is from that, and what closes the gap.

## Answer

- **Today the two disagree.** Six public functions of forgepm's dependencies get a
  different type when their package is checked alone than when it is checked inside
  forgepm: `CSRF.token`, `CSRF.ensure_token`, `CSRF.tag`, `CSRF.tag_string` (bastion) and
  `Depot.Repo.insert`, `Depot.Repo.update` (depot). Inside forgepm they come out more
  general (`forall a. a -> String` where the package alone gives `Conn -> String`).
- **Checked in dependency order they agree.** With the scratch switch on, every public
  function of bastion, conduit, depot and march_doc has the same type standalone and inside
  forgepm (0 differences over 951 + 498 + 323 + 140 compared functions).
- **Nothing in any corpus changes acceptance.** No program in the types oracle, the
  `test/errors` corpus, the stdlib, forgepm or its four dependencies is newly rejected, newly
  accepted, or reports different diagnostics under the switch. The only differences are
  class (a): 8 stdlib functions and 22 functions of forgepm's program get a more specific
  type, plus one quantifier-count artefact in each.
- **The more general types are a soundness hole, not a feature.** Every one of them comes
  from a function body that was checked against an unconstrained placeholder for a callee
  whose module had not been checked yet. The placeholder is never compared with the
  callee's real type, so an ill-typed call is accepted. Eight fixtures under
  `test/typecheck_order/` pin this.
- **Open decision 3 is small.** No public function in forgepm or its dependencies has its
  type pinned by a call site in another *package*. Eighteen have their placeholder pinned
  by a call site in another module of the same package before their definition is checked.
- **Recommendation: A3 can enable dependency layers without a language change**, provided
  the layer is built in dependency order with the placeholders of a module cycle reconciled
  at the cycle's boundary (the switch's mode 2), and the fallback rule in "What A3 can
  rely on" is applied. Requiring annotations on public functions (decision 2) is not needed
  for soundness of layers; it would only remove the remaining in-cycle case.

## 1. How module order is decided today

A program reaches the typechecker as one list of sibling `DMod` declarations followed by
the entry module's own declarations. The resolver builds the sibling list: modules named by
the entry's imports first (`lib/resolver/resolver.ml:1006`), then every auto-discovered
module on `MARCH_LIB_PATH`, sorted by search-path index, then dot-count descending, then
name (`resolver.ml:1150`); a module's import and alias targets are emitted just before it
(`transitive @ [self_dmod]`, `resolver.ml:944`, `:1183`), and the two lists are concatenated
(`resolver.ml:1198`). A compile checks `extra_decls @ entry decls`, so the entry module is
unwrapped and always last (`bin/main.ml:3421`, `:4550`); `march check` on a directory wraps
every file as a `DMod` under a synthetic `LibCheck` module (`bin/main.ml:8195`–`:8303`).
`reorder_decls` (`lib/typecheck/typecheck_reorder.ml:832`) then sorts each run of sibling
modules with `dependency_order_dmod_run` (`:471`): a depth-first post-order over the edges
`module_refs_in_decls` finds (`:200`), which reads qualified references in `DFn`, `DLet`
and `DType` bodies only, plus "hard" edges for bare type and constructor names
(`unqualified_module_deps`, `:365`, owner table first-wins at `:504`) and import edges that
do not close a cycle (`:567`–`:592`). If the result violates a hard edge the run is re-sorted
by Kahn's algorithm over the hard edges only (`:648`), and when that meets a hard cycle it
emits the cycle and everything waiting on it in resolver order (`:673`). A run with a
duplicated module name is not reordered at all (`has_dup`, `:478`). Before any body is
checked, pass 1 binds every public function `M.f`: its declared type if it has one,
otherwise one monomorphic placeholder `Mono (fresh_var 1)` (`prebind_mod_members`,
`lib/typecheck/typecheck.ml:15025`, placeholder at `:15060`; the entry module's own at
`:15300`). When module `M` is checked, `reconcile_qkey` (`typecheck.ml:9689`) **rebinds**
`M.f` to the scheme the definition got. It does not unify the placeholder with it. So a
body checked before `M` sees `M.f` as an unconstrained variable: the first use pins it,
later uses must agree with the first use, and nothing ever compares it with the
definition. Module cycles are not detected as such; the members are checked in whatever
order the walk leaves, sharing placeholders the same way. `forge test` relies on the
search-path key of the resolver sort: it puts `lib/` before `test/` on `MARCH_LIB_PATH`
because test modules call library modules, and `test`/`describe` bodies are among the
references the reordering does not read (comment at `resolver.ml:1140`).

## 2. The scratch switch

`MARCH_TC_DEP_ORDER`, read in `lib/typecheck/typecheck_reorder.ml` (`dep_order_mode`,
`:113`). Unset or `0` is today's behaviour, unchanged.

- `1`: after today's ordering, `dependency_order_dmod_run` builds the complete reference
  graph of the run (every declaration form, nested modules, aliases expanded, all import
  edges, the hard edges), finds strongly connected groups (Tarjan), and returns the groups
  in dependency order, ties broken by today's position. After the last module of each
  top-level group is checked, `close_dep_group` (`typecheck.ml:8732`) generalises every
  exported scheme of the group that still has a free variable.
- `2`: as `1`, and the placeholders are created at level 0, so a caller cannot generalise
  over one, and at the group boundary every placeholder of the group is unified with an
  instance of its definition's scheme. This is the textbook rule for a monomorphic binding
  group: inside a cycle a function is used at one type, and that type must be the
  definition's.
- `MARCH_TC_ORDER_TRACE=FILE` appends tab-separated events in any mode: `prebind`,
  `fixed` (a placeholder was pinned before its definition was checked, with the
  declaration that did it), `group`, `order-today` / `order-dep` (when the orders differ),
  `close`, `reconcile`, `stale-placeholder`, and one `scheme` line per public function at
  the end of the unit.

Both variables bypass the source-level `--check` cache, and the stdlib typecheck cache
under `~/.cache/march` is keyed on the mode (`bin/main.ml:331`, `:4048`).

Limits of the switch, all deliberate for a scratch tool:

- It orders sibling modules only. The entry module's own declarations are still checked
  last (root cause 4 below is visible but not changed by it).
- It closes groups at the top level only; nested modules are ordered but not closed.
- The incremental path (`prebind_mod_members_inc`, `typecheck.ml:15899`, used by the LSP) is
  not instrumented.
- The `fixed` scan notices a placeholder that is no longer an unbound variable. A
  placeholder unified with another still-unbound variable is counted when that happens,
  not when the other variable is later pinned.
- In mode 2 the trace's `fixed` lines after a `reconcile` were noise in the build the
  sweeps used (fixed in the committed switch); mode 2 `fixed` counts are not reported here.

## 3. What was run

Every corpus was run in mode 0, 1 and 2 from cold caches under a private `HOME` and
`TMPDIR`. Commands are in section 8.

| Corpus | Size | What was compared |
|---|---|---|
| `scripts/types-oracle.sh` | 1189 fixtures | core-AST inference results and diagnostic text |
| `test/errors` (`run_errors.exe`) | 585 cases | full rendered diagnostics, text and JSON |
| stdlib's own check | 278 modules, 2875 public fns | every public scheme, trace |
| forgepm `forge check` | 117 files + deps, 2146 public fns | exit code, log, every public scheme |
| forgepm `forge build` | same, as a compile | exit code, log, schemes, `--emit-core-ast`, `--emit-llvm --opt 0` |
| bastion, conduit, depot, march_doc standalone | 1066 / 499 / 413 / 140 public fns | `forge check` and `forge build`: exit code, log, schemes |

forgepm is `e91544d`; bastion `8be09b6`, conduit `5481982`, depot `2482672`, march_doc
`8b1a5f0` (the versions `M0-RESULT.md` pins).

The oracle was first proved red: appending one function to
`specs/lang/types/accept/t01_literals.march` and running `check` against the baseline
reported exactly that one fixture changed in both tiers (`TIER1 CORE-AST CHANGED — 1 fixtures: accept_t01_literals`, 12 diagnostic lines, exit 1).

## 4. Classification

Classes: (a) same acceptance, a more general or more specific type; (b) newly rejected;
(c) newly accepted; (d) diagnostic text or order only; (e) crash or unresolved variable.
Counts are public functions for (a) and programs for (b)–(e). Mode 1 and mode 2 gave the
same counts everywhere except where noted.

| Corpus | (a) | (b) | (c) | (d) | (e) |
|---|---|---|---|---|---|
| types oracle (1189) | 0 | 0 | 0 | 0 (identifiers only, see below) | 0 |
| `test/errors` (585) | 0 | 0 | 0 | 0 | 0 |
| stdlib own check | 8 more specific, 1 artefact | 0 | 0 | 0 | 0 |
| forgepm check | 22 more specific, 1 artefact | 0 | 0 | 0 | 0 |
| forgepm compile | the same 23 | 0 | 0 | 0 | 0 |
| bastion standalone | 1 artefact | 0 | 0 | 0 | 0 |
| conduit standalone | 0 | 0 | 0 | 0 | 0 |
| depot standalone | 0 | 0 | 0 | 0 | 0 |
| march_doc standalone | 0 | 0 | 0 | 0 | 0 |
| `test/typecheck_order` (8, written for this audit) | — | 6 in mode 1, 7 in mode 2 | 0 | 0 | 0 |

`forge check` and `forge build` exit 0 with identical logs (timing lines aside) for all
five projects in all three modes.

### Types oracle: identifiers only

Tier 2 (diagnostic text) is identical in both modes: 10708 lines over 1189 fixtures. Tier 1
(core-AST hashes) reports 510 changed fixtures in mode 1 and 670 in mode 2, with no verdict
change. All of it is type-variable numbering: the stdlib's check allocates a different number
of fresh variables in another order, and every later id shifts. After renumbering ids by first
occurrence, the JSON of every fixture is equal except `stdlib_session_node`, whose `schemes`
list holds the same 62 schemes with five of them in a different position (the list is in
id order). So: no inferred type, instantiation or diagnostic differs in the oracle corpus.
The corpus is single-file programs over the stdlib, so it exercises the stdlib's reordering
and almost no reordering of user modules; the multi-module evidence is forgepm and the
fixtures.

### Class (a), stdlib: 8 functions, root cause 1

Today on the left, the switch on the right.

| Function | Today | Dependency order |
|---|---|---|
| `HttpAcme.webroot` | `forall a. String -> a` | `String -> Conn -> Conn` |
| `HttpCompress.response` | `forall a. a -> a` | `Conn -> Conn` |
| `HttpCompress.wrap` | `forall a b. (b -> a) -> b -> a` | `forall a. (a -> Conn) -> a -> Conn` |
| `HttpStatic.serve` | `forall a. String -> a -> a` | `String -> Conn -> Conn` |
| `HttpStatic.serve_indexed` | `forall a. String -> String -> a -> a` | `String -> String -> Conn -> Conn` |
| `HttpStatic.serve_with_prefix` | `forall a. String -> String -> a -> a` | `String -> String -> Conn -> Conn` |
| `Node.enqueue_tagged` | `forall a. a -> Pid -> String -> JsonValue -> Policy -> Result(Int, EnqueueError)` | `forall a. (a, Int) -> Pid -> …` |
| `Node.enqueue_tagged_schema` | `forall a. a -> Pid -> String -> String -> …` | `forall a. (a, Int) -> Pid -> …` |

`HttpServer` and `WebSocket` use each other's bare types, a hard cycle. The fallback puts
the pair, and `NodeQueue` behind it, after `HttpAcme`, `HttpCompress`, `HttpStatic`,
`Node`, `ClusterNode` and `SessionNode`, which call them. 21 placeholders
(`HttpServer.*` ×12, `NodeQueue.*` ×9) are pinned by those callers before their own module
is checked; with the switch, 0. `MARCH_DEBUG_ORDER=1` prints the "hard-dependency violation
… falling back" line for the stdlib today.

The artefact: `JsonStream.each_typed : String -> (b -> a) -> Result(Result(Int,
DecodeError), CapError)` is stored today with one of its two variables unquantified; the
group close quantifies it (`forall 1` → `forall 2`). Same shape as
`Bastion.JS.add_event_listener` below. It is a separate, harmless leak of a free variable
into a stored scheme, found by the close step, not an ordering effect.

### Class (a), forgepm's program: 22 functions, root causes 1 and 3

| Functions | Today | Dependency order | Cause |
|---|---|---|---|
| `CSRF.token`, `CSRF.tag_string` | `forall a. a -> String` | `Conn -> String` | 3 (alias) |
| `CSRF.ensure_token` | `forall a. a -> a` | `Conn -> Conn` | 3 |
| `CSRF.tag` | `forall a. a -> IOList` | `Conn -> IOList` | 3 |
| 16 of `Forgepm.Web.Pages.*` (`login_page`, `signup_page`, `account_page`, `api_keys_page`, …) | first parameter `a` | first parameter `Conn` | follows from `CSRF.*` |
| `Depot.Repo.insert`, `Depot.Repo.update` | `forall a b c d. Schema(c, d) -> b -> Result(a, b)` | `forall a b c. Schema(b, c) -> Gate -> Result(a, Gate)` | 1 |

Bastion's `CSRF` reaches `Bastion.Session` through an `alias`, which today's ordering does
not read, so `CSRF` is checked first and `Bastion.Session.get`/`put` are placeholders in its
bodies. The sixteen page functions call `CSRF.tag` and inherit its generality.
`Depot.Repo` is checked before `Depot.Gate` because of a false hard cycle: depot's
`Depot.Gate` and bastion's `Gate` both define types named `Gate` and `ConstraintOpt`, the
bare-name owner table is first-wins, so each module's use of its own type is read as a
hard edge to the other, and the fallback emits the pair late.

The compile agrees: `--emit-core-ast` differs only in `schemes` and `instantiations`, and
`--emit-llvm` differs in seven `define`s that lose a monomorphisation suffix
(`@Forgepm.Web.Pages.login_page$Conn$String` → `@Forgepm.Web.Pages.login_page`,
`@CSRF.tag$Conn` → `@CSRF.tag`) plus renumbering. The binary is therefore not
byte-identical under the switch. It was built, not run.

The artefact in bastion (also seen standalone): `Bastion.JS.add_event_listener :
JsElement -> String -> (JsEvent -> a) -> ()` has an unquantified `a` today.

### Class (b): only the fixtures

No real program is rejected. The fixtures are rejected under the switch because each one
contains a deliberately ill-typed call that today's order hides (section 6).

### Standalone against whole-program (the A3 question)

Public schemes of each dependency, checked alone and checked inside forgepm, type names
normalised (`Depot.Gate.Gate` is printed qualified inside forgepm because bastion also has
a `Gate`):

| Package | Compared | Differ today | Differ in dependency order |
|---|---|---|---|
| bastion | 951 | 6 (`CSRF.*` ×4, `Depot.Repo.insert`/`update` as bastion sees depot) | 0 |
| conduit | 498 | 2 (`Depot.Repo.insert`/`update`) | 0 |
| depot | 323 | 2 (`Depot.Repo.insert`/`update`) | 0 |
| march_doc | 140 | 0 | 0 |

The distinct functions are six. In every case the standalone type is the specific one and
the whole-program type is the over-general one.

## 5. Root causes

1. **The hard-cycle fallback.** When Kahn's algorithm meets a cycle of hard edges it
   emits the cycle and every module waiting on it in resolver order, after modules that
   only call them. Triggered by a real cycle (`HttpServer` ↔ `WebSocket`) and by a false
   one (two modules that define the same short type or constructor name, because the owner
   table keeps the first). Fixture `hard_cycle`.
2. **Module cycles share placeholders that are never reconciled.** Inside a cycle some
   module must be checked before another it calls. Groups found: stdlib
   {`HttpServer`, `WebSocket`}, {`Channel`, `PubSub`, `ChannelSocket`}; forgepm
   {`Forgepm.Web.PageCache`, `DetailCache`, `DocsCache`}; conduit, an 18-module group around
   the root `Conduit` and a 5-module `Conduit.Dashboard` group. Fixture `module_cycle`.
   Ordering alone (mode 1) cannot fix this; mode 2 does.
3. **References the ordering does not read.** `module_refs_in_decls` walks `DFn`, `DLet`
   and `DType` only. A qualified reference inside an `impl` method, an actor handler, a
   nested module, a `test`/`describe` block, or through an `alias` creates no edge.
   Fixtures `unread_impl`, `unread_actor`, `unread_nested`, `unread_test`, `unread_alias`.
4. **A library module that references the entry module.** The entry's declarations are
   unwrapped and checked after every sibling, so `Entry.f` is a placeholder in every
   library body. Fixture `entry_referenced` (accepted in all three modes; the switch does
   not cover it).

Underneath all four is one mechanism: `reconcile_qkey` rebinds a placeholder instead of
unifying it with the definition. The ordering code exists to keep bodies from ever
seeing a placeholder; each root cause is a way it fails to.

## 6. Fixtures

`test/typecheck_order/<name>/`, each a program of `entry.march` plus the modules it finds
on `MARCH_LIB_PATH=.`. `run.sh` checks each in modes 0, 1 and 2 and prints the exit code
and diagnostic headlines; the dune rule in `test/dune` diffs that against `expected.txt`
under `runtest`.

| Fixture | Root cause | Today | Mode 1 | Mode 2 |
|---|---|---|---|---|
| `hard_cycle` | 1 | accepted | rejected: expected `TicketT` but got `String` | rejected |
| `module_cycle` | 2 | accepted | accepted | rejected: expected `Int -> Int` but got `String -> Int` |
| `unread_impl` | 3 | accepted | rejected: expected `String` but got `Int` | rejected |
| `unread_actor` | 3 | accepted | rejected | rejected |
| `unread_nested` | 3 | accepted | rejected | rejected |
| `unread_test` | 3 | accepted | rejected | rejected |
| `unread_alias` | 3 | accepted | rejected | rejected |
| `entry_referenced` | 4 | accepted | accepted | accepted |

"Accepted" today means an ill-typed program passes `march --check`. The fixtures pin that
so the fix shows up as a reviewed change to `expected.txt`.

## 7. Proposals

**Root causes 1 and 3: order by the complete graph.** Make the switch's ordering the
default: the full reference graph, strongly connected groups, groups in dependency order.
It replaces the DFS, the hard/soft split and the Kahn fallback with one pass, and it makes
the false cycle from duplicate short names harmless (a group is closed together, no
module is pushed behind its callers). Cost measured here: no program in any corpus changes
acceptance; 30 public functions get the more specific type; seven functions of forgepm
are monomorphised once instead of per call shape. Programs outside these corpora that
contain an ill-typed call hidden today will be rejected, with an ordinary type mismatch.

**Root cause 2: reconcile at the group boundary.** Mode 2's rule, or the cheaper variant:
in `reconcile_qkey`, when the placeholder has already been pinned, unify it with an
instance of the definition's scheme and report the mismatch at the use that pinned it.
Either makes a cycle a monomorphic binding group, as inside one module. A function that is
used polymorphically *inside its own cycle* from another module would then need an
annotation; no such function exists in the stdlib, forgepm or its dependencies (4 in-cycle
reconciliations in forgepm, 4 in conduit, all at the definition's own monomorphic type).

**Root cause 4: reject or order.** A library package cannot reference an application's
entry module once it is a layer (the entry is not in its closure). For whole-program
checks, either include the entry module in the graph or report a library-to-entry
reference; this audit found none in forgepm or its dependencies.

**The stale keys.** `stale-placeholder` events (16 in the stdlib, 30 in forgepm) are
qualified keys seeded for a module reachable under two prefixes, where only one prefix is
rebound. They are never read through that key in these corpora, but a layer that stores
its environment should drop them or it will serialise an unbound variable.

### What A3 can rely on, and the fallback rule

A3 can build a dependency layer without a language change if the layer builder does this:

1. Check the package's modules in dependency order with boundary reconciliation (the
   switch's mode 2 behaviour, promoted from scratch), whatever the whole-program default
   is at that time.
2. Refuse to cache the layer, and fall back to whole-program checking of that package,
   when any of these holds after the check:
   - an exported scheme still contains a free, unquantified type variable (the trace's
     `close` event; one function in bastion, one in the stdlib today);
   - a placeholder of the package was pinned by a module outside its own group before
     its definition was checked (`fixed` outside a group: 0 in every package in dependency
     order);
   - a module of the package is in a strongly connected group with a module of another
     package (none in dependency order once duplicate short names stop creating hard
     edges; `{Depot.Gate, Gate}` is the one false positive today);
   - the package references a module that is neither its own nor in a declared dependency
     (which includes the entry module, root cause 4).
3. Treat the layer's schemes as declared types in the dependent's check, the way the
   stdlib baseline is treated now.

With that rule, on today's forgepm: march_doc, conduit and depot cache as they are;
bastion caches once `Bastion.JS.add_event_listener` is closed or annotated; forgepm's own
check sees the six dependency functions at their specific types, which is what mode 1
already checks and accepts.

What a layer changes for users even with all of this: a dependency's function that is
over-general today becomes specific, so an application that passed a wrong argument to
it stops compiling. That is the same change as making dependency order the default, and
it should ship as that change first, with a CHANGELOG entry, rather than arrive as a
side effect of caching.

### Open decision 3, sized

Unannotated public functions and how many have their placeholder pinned by another
module before their definition is checked (today, inside forgepm's program; the unique
functions over the check and the compile):

| Package | Public fns | Unannotated | Pinned by another module, same package | Pinned from another package |
|---|---|---|---|---|
| forgepm | 792 | 757 (96%) | 2 | 0 |
| bastion | 627 | 427 (68%) | 9 | 0 |
| conduit | 175 | 99 (57%) | 3 (4 standalone) | 0 |
| depot | 323 | 312 (97%) | 4 | 0 |
| march_doc | 140 | 60 (43%) | 0 | 0 |
| stdlib | 2875 | 1724 (60%) | 21 | — |

In dependency order the only ones left are inside cycles: 2 in forgepm
(`Forgepm.Web.DetailCache.invalidate`, `DocsCache.invalidate_latest`), 2–4 in conduit
(`Conduit.Backoff.exponential`, `Conduit.API.cluster_leader`, two `Dashboard` fragments),
0 elsewhere. Note what "pinned" means: the call site never changes the callee's exported
type (the definition replaces the placeholder); it changes the *caller's*. So the number
of public functions whose exported type depends on a call site in another package is 0,
and the number whose exported type depends on the order their module was checked in is
the class (a) count above. Requiring annotations on the handful of in-cycle functions
would be a six-line change to forgepm and conduit; requiring them on all 1,655 unannotated
public functions of the five packages is not needed for layers.

## 8. Commands

Build: `dune build --root . bin/main.exe forge/bin/main.exe`.

Fixtures: `sh test/typecheck_order/run.sh "$PWD/_build/default/bin/main.exe" test/typecheck_order`.

One program, all modes, with a trace (cold caches each time):

```
for m in 0 1 2; do
  rm -rf .march
  HOME=$PRIV/home$m MARCH_LIB_PATH=. MARCH_TC_DEP_ORDER=$m \
    MARCH_TC_ORDER_TRACE=$PRIV/trace$m.tsv march --check entry.march
done
```

Stdlib's own check: the same loop on any one-file program; the stdlib is the trace's
`StdlibBaseline` unit. Scheme diff: `awk -F'\t' '$2=="scheme"{print $3"\t"$4}' trace0.tsv | sort -u`
against the same for `trace1.tsv`.

Types oracle (private `HOME` is the script's own; give it a private `TMPDIR`):

```
scripts/types-oracle.sh baseline $O/types
# prove red: append a fn to specs/lang/types/accept/t01_literals.march, check, restore
scripts/types-oracle.sh check $O/types
MARCH_TC_DEP_ORDER=1 scripts/types-oracle.sh check $O/types
MARCH_TC_DEP_ORDER=2 scripts/types-oracle.sh check $O/types
```

Error corpus: `MARCH_TC_DEP_ORDER=$m ./_build/default/test/run_errors.exe -e` for `m` in 0 1 2.

forgepm and dependencies: a private `HOME` holding the M0 dependency store
(`.march/cas/{deps,packages,sources,tarballs}` copied from the M0 home), a toolchain
directory `.march/versions/e2audit/{bin/march,bin/forge,stdlib,runtime}` made from this
build and selected by `.march-version`, and one detached worktree per project
(`git -C <repo> worktree add <dir> <sha> --detach`). Per project and mode, from cold
caches (`.march` in the project, `$HOME/.cache/march`, `$HOME/.march/cas/artifacts*`):

```
MARCH_TC_DEP_ORDER=$m MARCH_TC_ORDER_TRACE=$R/trace-check.tsv forge check
MARCH_TC_DEP_ORDER=$m MARCH_TC_ORDER_TRACE=$R/trace-build.tsv forge build
# then, with the MARCH_LIB_PATH and MARCH_DEP_GRANTS forge passed to the compile:
march --emit-core-ast lib/forgepm.march
march --emit-llvm --opt 0 lib/forgepm.march
```

## 9. Not covered

- `forge test` for forgepm was not run under the switch (it needs the project's Postgres).
  Its `test` blocks are exactly root cause 3, and the search-path sort that protects them
  today is kept as the tie-break, so the expectation is no change; it is not measured.
- The forgepm binary built under the switch was not executed.
- Only `forge check`/`forge build` shapes were measured; the LSP's incremental path was not.
- The corpora contain no program that is ill-typed and accepted today, other than the
  fixtures. The class (b) count for real code outside them is unknown and is the risk of
  making dependency order the default.

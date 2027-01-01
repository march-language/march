# Resident compiler: what it can save, and the order to build it in

**Date:** 2026-12-29. Second draft, after an independent review against the source (§10).
**Status (2027-01-01):** R0, R1 and the capability solve have merged. Both experiments have answered
(`specs/plans/audits/2026-12-29-interface-cutoff.md`, `specs/plans/audits/2026-12-29-tir-reuse-between-builds.md`).
**The server is dropped** on that evidence. R3 is next, on disk; its start was approved on 2027-01-01.
**Replaces:** package D3 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` and the order
(not the content) of Phases 3–6 of `specs/plans/incremental-compiler-plan.md`.

## 1. Summary

- A one-line edit to forgepm builds in about **14 s** when every cache is warm.
- A server that only keeps loaded state warm (D3 as written) saves **under 1 s** of that.
- Running the proofs *beside* code generation saves **3.3 s** and needs no server. A prototype
  measured it, and the binary was byte-identical. Do this first.
- After that, almost all the time is work repeated for code that did not change. Two experiments (§5)
  say how much of it could be reused, and whether a file on disk would do as well as a server.
- **S2 has answered for the whole-program passes:** 73–76% of their time repeats, and about half is left
  after costs, narrowly. Keeping the results in memory beats disk by 0.3 s, so they give no reason to
  build a server. R4 is now a disk store, after cheaper fixes to single passes.
- **S1 has answered for type checking:** 95% of real body edits leave the module's interface unchanged, and
  memory again beats disk by only 0.3 s. An edit cost 1.74 s against a bar of 0.8 s, so it missed the cost
  bar. R3 goes ahead anyway: it saved 2.1 s, and the capability solve that was 0.6 s of the rest is fixed.
- The one-second target still needs incremental type checking, whole-program passes and emission.
  Nothing here makes that cheap.

## 2. Where the time goes

forgepm at `3775d56`, March `15c096e52`, 4-core Linux cloud machine, dev `forge build`, a string
changed in one handler (`lib/forgepm/api/packages_handler.march`), dependency typecheck layer
hitting. `forge build` runs `march --compile` and `march check` side by side and waits for both.

| `march --compile` | s | | `march check` | s |
|---|---|---|---|---|
| load the stdlib, resolve imports | 0.4 | | load the stdlib | 0.1 |
| inference | 2.6 | | parse 116 files, resolve, desugar | 1.6 |
| refinement and other proofs | 3.6 | | inference | 2.6 |
| whole-program passes (lower to hash) | 4.4 | | refinement and other proofs | 3.5 |
| emit, clang, link | 2.8 | | capability check (lowers again) | 2.6 |
| **total** | **13.8** | | **total** | **10.3** |

Compile: medians of 4 builds. Check: one warm run. Turning the check off does not make the compile
faster (13.86 s), so on 4 cores the two do not compete.

**Older numbers are too high.** `scripts/compile-time-bench.sh` puts a per-step path in
`MARCH_BENCH_LOG`. Every `MARCH_*` variable is in the typecheck layer's key, so since the layer
landed (#1701) no benchmark build has hit it. Real builds do: the first edit misses, the second
makes the layer, later ones hit. Fix this before measuring anything else (R0).

Other facts used below:

| fact | measured |
|---|---|
| fork and exit, by live heap (synthetic program) | 8 ms at 250 MB, 23 ms at 1 GB, 47 ms at 2 GB |
| a full GC in a forked child, against the same GC in the parent | about 25% slower (page copies) |
| peak memory | compile 1.14 GB, check 0.80 GB |
| starting the `march` binary | 10–20 ms, 76 MB |
| project code in the edited module | median 0.4% |
| project code in the edited module and everything that depends on it, transitively | median 81% |
| module-level `ref`s and tables (`grep`, approximate) | typecheck 79, desugar 34, refinecheck 222, tir 123 |

The dependents row comes from a text scan for module names, so it is rough. It decides one thing:
rechecking "the edited module and its dependents" saves almost nothing. Reuse has to stop at a
module whose *interface* did not change.

## 3. Phase R1: overlap the independent work (no server)

**R0. Make the benchmark hit the layer.** Rename the harness's own variables so that they do not
start with `MARCH_`, and do two untimed edits before the first timed one. Assert in the harness that
the layer hit (`MARCH_TYPECHECK_LAYERS_DEBUG=1`). Then record a new baseline.

**R1a. Proofs beside code generation, in the compile.** In a dev build, refinement and the passes
after it only report: `lib/tir`, `lib/driver` and `lib/cas` do not link the proof libraries, and the
proofs do not change the AST, the type map or typechecker state. So fork after inference. The child
runs the proofs. The parent goes on to lowering and emission, and joins the child before the link.

Prototype, 5 alternating pairs with the check running beside both:

| | median | range |
|---|---|---|
| today | 13.99 s | 13.64–14.41 |
| proofs beside code generation | 10.69 s | 10.47–11.05 |

The same source built both ways gave the same binary (SHA-256). The prototype threw the child's
diagnostics away and enforced none of the rules below, which are most of the real work.

*Which builds overlap.*
- Use the test that already exists: `refine_skip_stdlib_bodies` (`bin/main.ml:1509`) lists every flag
  and variable that reads the ledger or the verdicts, and an unhealthy z3. Share its condition; do not
  write a second list.
- **Hot-reload builds must not overlap.** They read proof results into the binary: `hr_abi_sigs` puts
  `Reflect_state.used_logic_hash_of_name` in each slot hash, from a table the proofs fill. A parent
  that skipped the proofs would emit different hashes with no error. The shared condition covers this;
  a test must too.
- `--check`, `--timings` and a program with inference errors run as today. So do machines with fewer
  than 4 cores, until measured: with both overlaps, four busy processes run at once.

*What waits for the join.*
- **Must wait:** the link, which writes the output file directly (`bin/stage_backend.ml:2176`); every
  cache entry keyed on source (`store_artifact`, `store_diagnostics`, `depend_store`, in both
  `stage_backend.ml` and `main.ml`); the post-TIR artifact; sidecars and `.testfacts`; the protocol
  files (`emit_protocols`, which runs before lowering today); the `.ll` files, whose publication is an
  `at_exit` action, and the removal of the last build's `.u<k>.ll`.
- **May be written early:** stores keyed on their own content or on all their inputs: object-store
  units, the VC cache, the typecheck layer.

*Who prints.*
- The child inherits the inference diagnostics, so it renders the whole front-end block, with the
  hint and cascade filters that need both kinds together. It writes the text to a file and exits with
  the verdict. `Stage_typecheck.in_child` already works this way. The parent adds the text to
  `replay_log`, so a cached replay prints the same thing.
- Today a program that fails a proof never reaches lowering. With the overlap the parent can meet its
  own errors there (`exit 1` after lowering, host scopes, policy) before the child has reported. So
  hold every exit and exception of the parent until the join. If the proofs failed, print only the
  child's text.
- A child that dies, or a fork that fails, means the parent runs the proofs itself. It is never a pass.

*Stopping.* forge cancels a compile with `pkill -TERM -P <shell>`, which reaches `march` but not its
children, and `march` handles SIGTERM only once the object store is open. Install the handler before
the fork, and have it stop the proof child, z3 and the emit workers.

*Memory.* The child is a copy of a 1.1 GB process and runs major GCs. Give it the emit workers'
`space_overhead` setting and measure peak memory with both overlaps on, before turning it on.

**R1b. Proofs beside the capability check, in `march check`.** The capability check reads only the
type map and the typed environment, and `run_check_cmd` already holds its output until after the
proofs. Expected: 10.3 s to **7.8 s** (0.1 + 1.6 + 2.6 + 3.5). `march caps`, `march facts` and
`--obligations` run as today.

**Guards.** `test/errors`, `test_reports`, `refinecheck` and the refine oracle in both modes. Tests for:
a proof that fails after code generation finished (no binary, no source-keyed entry, no protocol file,
last build's `.ll` untouched, no surviving process); a proof failure together with a lowering error
(today's text only); a killed child; a cancelled build; a hot-reload manifest identical to today's for
a program whose proofs unfold a reflected function; an identical replay from the cache.

**Expected:** 14.0 s to about 10.7 s (measured). The compile is then the longer half: load 0.4 +
inference 2.6 + whole-program passes 4.4 + emit 2.8. The check follows at 7.8 s.

## 4. What a server has to do to be worth it

After R1 the chain is about 10.2 s. What each kind of state could remove from it:

| state kept in memory | removes at most | needs |
|---|---|---|
| parsed stdlib, resolved files, installed dependency layer | about 0.4 s + 0.2 s of layer loading; 1.6 s of parsing in the check | R2 |
| typed project modules, reused while interfaces hold | most of 2.6 s | R3, experiment S1 |
| per-function results of the whole-program passes | about 2.2 s of 4.4 s, and only 0.3 s of it needs memory rather than disk (S2) | R4 |
| emitted units | part of 2.8 s (the object store already reuses 6–7 of 8) | R4 |
| proof results per function | nothing until the compile is under 7.8 s; then the proofs bound the check | later |

The first row is the server in D3. On its own it is not worth its cost: a long-lived process, a
protocol, cancellation, and a second way for every build to run.

**The other rows do not need a server either, if the results can be stored on disk.** The dependency
layer is an example: 24 MB, loaded in about 0.2 s. A server wins only if loading the state costs much
more than that. For the whole-program passes it does not (S2: 0.3 s). S1 has to measure it for typed
modules.

**The check and the compile also repeat each other.** `march check` gets every file in `lib/` but the
entry, so almost all of forgepm goes through inference and the proofs twice. A text scan finds only 11
modules, about 840 lines, that no other module names. Checking just those looks attractive, but:
- it saves nothing until the compile is under 7.8 s, since the two run side by side;
- the two commands differ. The compile's capability checks run on what is left after dead code is
  removed, so the check reports things the compile does not
  (`specs/progress/2026-12-02-forge-build-typechecks-twice.md`);
- they cannot simply share typed state: they set different typechecker switches.
The current decision is to keep both. Look again when the check becomes the longer half.

## 5. Two experiments

Each is one session, on a scratch branch, and ends in a number and a go or no-go.

**S1. Interface cutoff.** Which part of a module's typecheck result do other modules read? Compute a
hash of it per module, before and after 30 real edits taken from forgepm's git history.
- Report how often the hash is unchanged, and how long it takes to recheck one module on top of
  installed state, plus the whole-program steps that remain (capability rows and grants, about 0.5 s).
- Report whether one module's result can be separated at all. The dependency layer is a single value
  because modules share type-variable cells. Give the sizes of the groups of modules that depend on
  each other in a cycle, and the time to write and read one module's result.
- Watch for: spans in `type_map`, type-variable numbers, the order-dependent re-export
  (`specs/todos/2026-12-26-phantom-sibling-reexport-is-order-dependent.md`), and unannotated public
  functions, whose types come from the body.
- **Go** if at least 70% of body edits keep the hash and an edit costs under 0.8 s in total,
  including loading the state from disk.

**S2. How much of the whole-program work repeats. Done: a narrow go, on disk.** The question was: run two body edits in a row and compare the input
of each pass, function by function. `lib/tir/fn_memo.ml` is not enough: it matches physically equal
values inside one `Opt.run`, and nothing is physically equal between two builds.
- Count as input everything a pass reads about a function, including facts about the functions it calls.
- Names in the TIR carry type-variable and lambda numbers, so one edit can rename unrelated functions.
  Report the share with today's names and with those numbers normalised.
- Report, per pass, the share of its time spent on functions whose input was identical, **minus** the
  cost of hashing or comparing to find that out and of loading the stored results. Report separately
  the passes that need a whole-program answer (borrow inference, reachability, escape).
- **Go** if at least half of the 4.4 s is left after those costs.

*Result* (eight edits on forgepm; the machine was about 1.4 times slower than the one in §2, so shares
carry over and seconds do not):

| | share of the TIR time |
|---|---|
| spent on functions with identical input | 73–76% for every edit, a type edit and an added function included |
| whole-program work that no per-function cache removes | about 25% |
| left after costs, hashing each pass's input | nothing: the keys cost twice what they save |
| left after costs, each pass's key taken from the stored output of the pass before | 51–54% on disk, 55–58% in memory |

- The margin is thin. The costs were measured one by one and added; with the slowest run of each, 43–47%
  is left.
- Unstable type-variable names cost at most 1.6% of the time, but turn 13 changed functions into 1,024.
- Erasing proof code is not worth caching per function: hashing its input costs more than the work.

**Server or disk.** The server is worth building only if keeping the state in memory beats loading it
by more than 1 s per edit. Otherwise build R3 and R4 on the existing store.

**S1's result.** 56 of 59 body edits (95%) kept the hash. One edit's type check went from 3.85 s to 1.74 s
with results on disk, on a machine about 1.5 times slower than the one in §2. Keeping them in memory would
save about 0.3 s more. So the cutoff passes, the 0.8 s cost bar is missed, and disk wins.

**Both say disk, so there is no server.** The cost bar was set to decide whether a server's reuse was worth
a server. Without one, the question for R3 is what it saves: about 2 s there, about 1.4 s scaled to §2.

## 6. The server (dropped), and the reuse phases

§6.1 and R2 are kept as a record of the design. Reopen them only if loading state from disk comes to cost
more than 1 s per edit. D1 and D2 of the parallel plan are then no longer needed for speed either.

### 6.1 Shape

- **`march` is its own client.** `march --compile …` and `march check …` look for a server for this
  project. If there is one, they send the request, relay output and exit with its status. If not,
  they do the work themselves, as today. Starting the binary costs 10–20 ms, and reading it to get
  its identity about 30 ms more. This replaces most of D3's PR 2, which rewrote every compiler call in
  forge.
- **forge still needs one change.** It deletes the staging directory as soon as the shell it started
  has died. It has to wait until the client reports that the server stopped the work. On SIGTERM the
  client asks the server to stop, waits for the answer, then exits.
- **One server per project directory and compiler identity.** A new compiler never talks to an old
  server. The environment is not part of that key: `MARCH_COLOR`, for one, differs between a terminal
  and a pipe, and would give two servers.
- **The whole environment travels with each request**, not only `MARCH_*`: the compiler also reads
  `HOME`, `PATH`, `NO_COLOR`, `TERM`, `COLUMNS`, `XDG_CACHE_HOME`, `WASI_SDK_PATH` and `LLC`, and clang
  reads more. The child installs it. Each piece of state in the parent is keyed on the variables it
  depends on.
- **Every request runs in a forked child.** The parent holds only state that is safe to share and
  never runs a request itself, so a crash, an `exit` or a stray global in a build cannot affect the
  next one. Fork costs about 25 ms per GB.
- **The child sends back what the parent should remember**, as plain data with a key. The parent
  checks the key and keeps it. Nothing else flows back.
- **Never a wrong answer quietly.** Each kind of remembered state has a verify mode that also does
  the work from scratch and compares, as `MARCH_TYPECHECK_LAYERS=verify` does.
- The parent starts no threads and no domains: OCaml does not allow a fork after a domain has run.

### 6.2 Packages

**R2. Server core.** Needs D1 and D2 of the parallel plan. Neither has been done: `run_check_cmd` and
`compile` are still in `bin/main.ml` (8,434 lines).
1. D1: move `run_check_cmd` and what it shares with `compile` out of `bin/main.ml`.
2. D2: `main ~argv ~cwd ~env`. About a dozen variables are read when the program starts, before a
   request exists. Each one becomes a late read.
3. The server, opt-in with `MARCH_SERVE=1`: socket, requests, fork, output relay, cancellation when
   the client goes away (kill and reap the whole process group), idle exit after 30 minutes, a memory
   limit, `march serve --stop`. The socket is in a directory only the user can read.
4. The parent keeps the parsed stdlib, parsed project files (by content) and the dependency layer.
5. A CI job that runs the suites through the server.

**R3. Typed modules, on disk.** Next. Modules are already checked in dependency order (A9). Store each
module group's result with its interface hash, one file per group, on top of the dependency layer. Recheck
a group if its source, or the interface hash of something it uses, changed. S1 defines the interface (§1 of
its report) and lists what has to be handled first (§5 of it):
1. type-variable numbers from different builds must not collide;
2. record definitions and discarded-result records hold more than the module;
3. stored results refer to other modules by position, which goes wrong when a line is added there;
4. any new type, constructor, record, interface or impl name rechecks everything. Coarse, correct, and
   fine for the first version.

It needs a verify mode like the layer's, `march check` as well as the compile, and the edit sequences of
§6.3, with each build reading what the one before it wrote. S1 tried neither chains nor the binary.

**R4. Function results of the whole-program passes, on disk.** S2 is a narrow go. It needs no server.

*R4a. Single passes first.* S2 shows where a pass repeats its own work inside one build. Fixing that needs
no keys, no files and no verify mode, and it also helps cold builds, `march check` and release builds.
- **Borrow inference: done.** S2 suggested a cache that saves about 0.35 s of its 0.7 s. Visiting
  callees before callers, and between the first and last round only functions with a changed callee, saves
  0.5 s and gives the same answer (`specs/progress/2026-12-29-borrow-inference-callees-first.md`).
- **Single-use inlining: done.** It saves 0.13 s in a build. S2's 0.32 s was too hopeful: part of that is
  reading the program, which has to happen (`specs/progress/2026-12-30-single-use-inline-numbered.md`).
- Candidates left, in S2's milliseconds: the impurity rounds of `Html_dps` (138, a second copy of what
  `Purity` already does with a worklist); the retention rounds of `Escape` (95).

*R4b. The chained store.* Start it only when all three hold:
1. R1 has merged and the compile, not `march check`, is the longer half of the build.
2. S2's measurement, repeated after R4a, still leaves half. R4a shrinks what a cache can save.
3. Residual type variables are named by position while lowering
   (`specs/todos/2026-12-26-tir-hash-sees-type-variable-numbers.md`).

Then: one chain of keys from lowering to the final TIR. A key holds the function's digest from the step
before and every fact the pass reads about other functions; the S2 report lists those per pass. Store the
final TIR (8 MB) and the key table (22 MB), never every pass's output (420 MB). Its verify mode is S2's own
check: the same input must give the same output. A missing fact is a miscompile.

### 6.3 Tests that every package adds to

- Binaries and diagnostics identical to a run without the server, on the corpus and forgepm.
- **Edit sequences:** change a literal, rename a local, insert a line above a function, add a
  function, change a signature, add a record field, add an impl, delete a file, rename a module,
  switch branches, then undo each. After each step compare with a clean build.
- Two projects taking turns; two builds at once; the client killed mid-build; the compiler replaced
  while the server runs.

### 6.4 Estimates

| after | body edit | basis |
|---|---|---|
| today | 14.0 s | measured |
| R1 | 10.7 s | measured with a prototype. As merged (#1751): 25.2 s to 20.7 s on a slower machine |
| R3 | about 9 s | estimate: S1's saving scaled, 1.4 s, and the capability solve |
| R4a | about 0.45 s less | borrow inference (0.5 s) and single-use inlining (0.13 s), measured on a slower machine and scaled |
| R4b | up to 2.2 s less for the compile, minus what R4a took | S2; visible only once the check is shorter too |

## 7. Decisions

| # | question | recommendation |
|---|---|---|
| 1 | R1 before the server? | Done. |
| 2 | Build the server? | **No.** Disk is within 0.3 s of memory for both kinds of reuse. |
| 3 | R3 on by default? | Opt-in first. On by default once verify mode and the edit sequences pass on forgepm. |
| 4 | One process for builds and the LSP? | No longer arises. |
| 5 | Cross-function inlining in dev builds | Leave as is. S2: it does not limit reuse; a body edit reached 6 to 13 functions through it. |

## 8. Work that can run at the same time

| session | files | can start |
|---|---|---|
| R0, R1, S1, S2, capability solve | | done |
| R3 | `lib/typecheck`, `bin/stage_typecheck.ml` | now |
| R4a | one pass of `lib/tir` at a time | now; two small candidates left |
| R4b | every pass of `lib/tir` | after R3, and its three conditions |

## 9. Not covered

- Type edits and signature edits were not measured here.
- macOS: fork with a large heap, and linking, were measured only on Linux.
- `forge test` builds a different program. R1 applies to it; its time was not measured.

## 10. Review record

Reviewed 2026-12-29 by an independent agent that read the source and was asked to refute the plan. The
findings that changed it were then checked again in the source:

- **Hot-reload builds read proof results.** The first draft said no build does.
- The overlap let a parent exit, write protocol files or replace the last `.ll` before the proofs had
  answered. The rules now say what waits and who prints.
- The first draft named only `main.ml` as the place artifacts are stored. The main sites are in
  `stage_backend.ml`.
- Cancelling a build would have left the proof child running.
- R1b's estimate was wrong: 7.8 s, not about 7. So was R2's: about 10.1 s, not 9.5–10.
- §4 did not consider keeping R3's and R4's results on disk, or the check and the compile repeating
  each other.
- S1 and S2 measured only upper bounds.
- The server needed a change in forge, and its key was wrong.

Not checked by the review: timings, macOS, the JS and WASM paths line by line, socket security.

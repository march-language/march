# Resident compiler: what it can save, and the order to build it in

**Date:** 2026-12-29. First draft, not reviewed.
**Status:** proposed. Decisions in §7.
**Replaces:** package D3 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` and the order
(not the content) of Phases 3–6 of `specs/plans/incremental-compiler-plan.md`.

## 1. Summary

- A one-line edit to forgepm builds in about **14 s** when every cache is warm.
- A server that only keeps loaded state warm (D3 as written) saves **under 1 s** of that.
- Running the proofs *beside* code generation saves **3.3 s** and needs no server. A prototype
  measured it, and the binary was byte-identical. Do this first.
- After that, almost all the time is work repeated for code that did not change. A server helps only
  if it remembers the results of that work. Two experiments (§5) say how much it could remember.
  Build the server after them, not before.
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

**R1a. Proofs beside code generation, in the compile.** In a build, refinement and the passes after
it only report: `lib/tir`, `lib/driver` and `lib/cas` do not read their results. So fork after
inference. The child runs the proofs and sends its diagnostics back. The parent goes on to lowering
and emission, and joins the child before anything is published.

Prototype, 5 alternating pairs with the check running beside both:

| | median | range |
|---|---|---|
| today | 13.99 s | 13.64–14.41 |
| proofs beside code generation | 10.69 s | 10.47–11.05 |

The same source built both ways gave the same binary (SHA-256). The prototype threw the child's
diagnostics away, which is most of the real work:

- **Nothing may be published before the join.** Not the binary, and not a cache entry: an artifact
  stored for a program whose proofs fail would be served to the next build as good
  (`store_artifact`, `store_diagnostics` and `depend_store` in `bin/main.ml`).
- Diagnostics come out in today's order, with today's text and exit code. The parent holds its own
  output until the child's is printed.
- If the proofs fail, stop the emit and clang workers and leave the previous binary in place.
- If inference found errors, do not fork: run as today.
- Any flag that prints from the obligation ledger or the verdict index (`--refine-report`, `--check`,
  the audits, proof diagnostics) runs as today. Only a plain build overlaps.
- If fork fails, or the child dies, run the proofs in the parent. A dead child is never a pass.
- On fewer than 3 cores, run as today until it is measured there.
- z3 is started by the child, and the child reaps it.

**R1b. Proofs beside the capability check, in `march check`.** Same method. Expected: 10.3 s to about
7 s. Without it the check becomes the longer half as soon as anything else in the compile improves.

**Guards.** `test/errors`, `test_reports`, `refinecheck` and the refine oracle in both modes; a test
that fails a proof *after* code generation finished and then checks that there is no binary, no cache
entry and no surviving process; a test that kills the child.

**Expected:** 14.0 s to about 10.7 s (measured), then limited by the compile's own chain:
load 0.4 + inference 2.6 + whole-program passes 4.4 + emit 2.8.

## 4. What a server has to do to be worth it

After R1 the chain is about 10.2 s. What each kind of state could remove from it:

| state kept in memory | removes at most | needs |
|---|---|---|
| parsed stdlib, resolved files, installed dependency layer | about 0.4 s + 0.2 s of layer loading; 1.6 s of parsing in the check | R2 |
| typed project modules, reused while interfaces hold | most of 2.6 s | R3, experiment S1 |
| per-function results of the whole-program passes | an unknown part of 4.4 s | R4, experiment S2 |
| emitted units | part of 2.8 s (the object store already reuses 6–7 of 8) | R4 |
| proof results per function | nothing on this chain once R1 has landed, until the rest is under 4 s | later |

The first row is the server in D3. On its own it is not worth its cost: a long-lived process, a
protocol, cancellation, and a second way for every build to run.

## 5. Two experiments first

Each is one session, on a scratch branch, and ends in a number and a go or no-go.

**S1. Interface cutoff.** Which part of a module's typecheck result do other modules read? Compute a
hash of it per module, before and after 30 real edits taken from forgepm's git history.
- Report how often the hash is unchanged, and how long it takes to recheck one module on top of
  installed state, plus the whole-program steps that remain (capability rows and grants, about 0.5 s).
- Watch for: spans in `type_map`, type-variable numbers, the order-dependent re-export
  (`specs/todos/2026-12-26-phantom-sibling-reexport-is-order-dependent.md`), and unannotated public
  functions, whose types come from the body.
- **Go** if at least 70% of body edits keep the hash and a recheck is under 0.8 s in total.

**S2. How much of the whole-program work repeats.** Run two body edits in a row and compare the input
of each pass, function by function. `lib/tir/fn_memo.ml` already does this inside one compile.
- Report, per pass, the share of its time spent on functions whose input was identical in the
  previous build. Report separately the passes that need a whole-program answer (borrow inference,
  reachability, escape).
- **Go** if the repeats cover at least half of the 4.4 s.

If both are no-go, stop after R1 and spend the effort on single passes instead.

## 6. The server

### 6.1 Shape

- **`march` is its own client.** `march --compile …` and `march check …` look for a server for this
  project. If there is one, they send the request, relay output and exit with its status. If not,
  they do the work themselves, as today. Starting the binary costs 10–20 ms. forge, editors and
  scripts do not change. This replaces D3's PR 2, which rewrote every compiler call in forge.
- **One server per project directory**, compiler identity and digest of the `MARCH_*` environment. A
  new compiler never talks to an old server.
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
   request exists. Each one becomes a late read, or part of the server's key.
3. The server, opt-in with `MARCH_SERVE=1`: socket, requests, fork, output relay, cancellation when
   the client goes away (kill and reap the whole process group), idle exit after 30 minutes, a memory
   limit, `march serve --stop`. The socket is in a directory only the user can read.
4. The parent keeps the parsed stdlib, parsed project files (by content) and the dependency layer.
5. A CI job that runs the suites through the server.

**R3. Typed modules in the parent.** Needs a go from S1. Modules are already checked in dependency
order (A9). Keep each module's result with its interface hash; recheck a module if its source or the
interface of something it uses changed. The capability rows get the same cutoff.

**R4. Function results in the parent.** Needs a go from S2. Start with the passes that look at one
function at a time. The whole-program ones stay as they are until measured again.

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
| R1 | 10.7 s | measured with a prototype |
| R2 | 9.5–10 s | estimate: 0.6 s of loading, plus noise |
| R3 | 7.5–8 s | estimate, if S1 is a go |
| R4 | not known | S2 decides |

## 7. Decisions

| # | question | recommendation |
|---|---|---|
| 1 | R1 before the server? | Yes. It is the largest single saving measured and has no long-lived process. |
| 2 | Build the server core without a go from S1 or S2? | No. Alone it saves under 1 s. |
| 3 | On by default? | Opt-in until the CI job has been green for two weeks and edit sequences pass on forgepm. |
| 4 | One process for builds and the LSP? | Two, as the incremental plan says. Look again after R3. |
| 5 | Cross-function inlining in dev builds | Leave as is until S2 shows whether it limits reuse. |

## 8. Work that can run at the same time

| session | files | can start |
|---|---|---|
| R0 then R1 | `scripts/compile-time-bench.sh`, `bin/main.ml`, `bin/stage_backend.ml` | now |
| S1 | scratch switch in `lib/typecheck` | now |
| S2 | scratch switch in `lib/tir` | now |
| D1, D2 | `bin/main.ml` | after R1 has merged: both edit the same functions |
| R2 | new `bin/serve.ml` | after D2, with a go from S1 or S2 |

## 9. Not covered

- Type edits and signature edits were not measured here.
- macOS: fork with a large heap, and linking, were measured only on Linux.
- `forge test` builds a different program. R1 applies to it; its time was not measured.

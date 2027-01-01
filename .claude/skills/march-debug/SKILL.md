---
name: march-debug
description: Debugging and triage tools for the March compiler. Use when a March program misbehaves, a test fails, compiled and interpreted output differ, something leaks, a compile is slow, CI is red, or you need to prove a refactor changed no behaviour.
---

# March debugging and triage

Organised by **symptom → first command → how to read it → what not to do**.
Every tool here exists on `main`; each entry is short and links the plan section
that has the depth:

- triage design: `specs/plans/diagnostics-and-triage-plan.md` (Part T, §13–§15)
- observability design: `specs/plans/incremental-codegen-cas-plan.md` (Part A, §6–§10)

Run the compiler as `./_build/default/bin/main.exe` (the `march` binary) after
`dune build --root . bin/main.exe`. A fresh worktree may ship a stale binary:
check `--help | grep -c <flag>` before trusting a flag is there.

**Never skip, disable or quarantine a test to get green.** A timing flake gets
one re-run and a comment naming it (the steward skill lists the known ones).
Anything else is a real failure until proven otherwise.

---

## Compiled output differs from interpreted, or a compiled program crashes

**First command:**
```bash
scripts/triage.sh FILE                 # add --expect OUT if the interpreter can't be trusted
```
It runs interp vs compiled, then (only if they differ, or with `--deep`) each
optional-pass switch in turn, splits a `MARCH_DUMP_TXT=all` dump into one file
per stage, and rebuilds with `MARCH_SANITIZE=1` on a crash. Private `HOME` and a
fresh temp project, so no cache can confuse it.

**Read it:** the `switches` line names the first switch that makes compiled match
("blamed"). None helps → a mandatory pass (mono/defun/perceus/drop/escape/trmc).
`--fn NAME` reports the first stage where that function's body changed. The last
line is the next command to run.

**Don't:** rerun the ladder by hand before reading triage's screen. Don't trust a
"no divergence" from a narrow repro; a bug can stay live in the full program.

## Ask the compile a question: `march query`

One compile, one answer, nothing written (no binary, no `.ll`, no cache entry);
`--json` for a single JSON object, and any compiler flag passes through
(`--no-opt`, `--opt 0`, `--target ...`), so the answer is about that build.
```bash
march query fn NAME FILE [--at PASS]   # the passes that changed NAME (and NAME$...), and its body at the last (or PASS)
march query origin NAME FILE           # where an emitted fn came from: span, host, derivation chain, passes
march query callers NAME FILE          # who references NAME in the final IR (callees: what NAME references)
march query repr TYPE FILE             # each instance's representation (boxed/niche/unboxed/newtype) and why
march query verify FILE                # the TIR verifier over every stage; findings, not exit 3
march query key FILE                   # both cache keys and every input that fed them, cached or not
march query why-miss FILE              # which input changed since the last successful build of FILE
```
`march-lsp query <same>` proxies to it (`MARCH_BIN` picks the compiler).
`forge query <same, FILE optional>` is the project form: it adds the entry file, the
project's `MARCH_LIB_PATH` and `forge build`'s own flags (`--release`, `--target T`,
`[ffi]`, topology, protocol baselines), so `key`/`why-miss` describe the build
`forge build` would run. Compiler flags go after `--`; `--opt`/`--target` are refused
(use `--release` / `--target`). It builds no `[ffi.rust]` crate and writes nothing.
**Read it:** a name the optimiser inlined is not in the final IR; the answer says
the last stage that had it, and `--no-opt` keeps it. `why-miss` says which layer
will hit (source-level, post-TIR, neither) and names each changed input; it needs
one successful build of FILE in this project first.

## Who calls this, and what does it reach?

`march query callers` reads one program's final IR, after inlining. For the source program,
or a whole project, use the typechecker's facts:
```bash
march facts FILE | grep -P '^refs\t.*\tMod\.fn$'   # one file: who names Mod.fn
forge facts --rules q.dl 'above(F)'               # a project: everything that reaches it
forge test --affected --explain                   # which tests the last edit can have broken
```
The `forge-ask` skill has the rules and the other questions `forge` answers.

## What can this function value reach?

**First command:**
```bash
./_build/default/bin/main.exe --dump-captures FILE
```
One line per function value in FILE (a lambda, a local fn, a named function read
as a value) with its inferred capture set and the reason for each element, then
the bindings that hold a set and each function's capture type. `needs ?` is a
value the inference does not follow; the line under it says why. It is
inference only (ocap phase 8a): it changes no verdict and no generated code.
`MARCH_CAPTURE_DEBUG=1` adds every untracked spot, the stdlib's included, on
stderr. To test the sets against a real run, `MARCH_CAPTURE_ORACLE=1 march FILE`
(interpreter) reports any admitted operation outside the set of a function value
that was running (`[capture-oracle] MISS ...`); `scripts/run-tests.sh captures`
runs that over the corpus.

## Which TIR stage went wrong?

**First command:**
```bash
MARCH_DUMP_TXT=all ./_build/default/bin/main.exe --compile FILE -o /tmp/x 2> dump.txt
MARCH_DUMP_TXT=tir-mono ...            # substring filter on the stage name
```
Pretty-printed TIR on **stderr**, one `===== tir-<stage> =====` section per
pass. Read forward to the first wrong body. `Opt`'s inner passes print nothing
here.

`--dump-phases` is different: a node/edge graph for `tools/phase-viewer.html`,
written to `trace/phases/phases.json` (and legacy `march-phases/`) **relative to
the CWD**, with function names but no bodies. Use it for the viewer and for
`Opt`'s per-pass snapshots, not for reading code.

**Don't:** blame codegen before reading `tir-lower`. A "codegen mis-lowering" has
been a parser bug before.

## Is the TIR itself malformed?

**First command:** `--verify-tir` (or `MARCH_VERIFY_TIR=1`, which also reaches
the REPL/JIT and every compile `test_oracle` runs).
```bash
./_build/default/bin/main.exe --verify-tir --compile FILE -o /tmp/x
```
Checks scoping and references after every pass (each variable bound, each callee
resolvable, indirect calls through something callable, no duplicate fn names).
From `tir-mono` on, it also checks types: call arity, each argument's
representation against its parameter, case-branch binder counts, projected
field names, and no source-named type variable left in a signature.
From `tir-defun` on it also checks Defun's contracts, tagged `[contract]`: no lambda
creation site survives, and a call through a locally bound name is indirect. A
`[contract]` finding on a name that is also a top-level function means a later pass
captured it; the wrong value shows only compiled, at `--opt 0`/`--opt 2`.
At emission it also runs check 4, tagged `repr/`: codegen's recorded encodings
(the `MARCH_REPR_AUDIT` table, forced on) must not mix families for one payload,
and a type whose short name several modules declare must be Boxed with
constructor tags that are distinct and in the collision range. These report
`after llvm-emit`; `march query verify` stops before emission and skips them.

**RC balance:** after Perceus it also walks every path of every function. It
reports an over-release or a use after release with the object, its binding and
the path (`case kv: $Tuple2`). `MARCH_VERIFY_TIR_LEAKS=1` adds leaks.
`--verify-tir-rc` / `MARCH_VERIFY_TIR_RC=1` are older spellings of the same switch.
A use after release on a field read (`bound to \`d.tag\``) is the shape of the
fixed parent-released-before-field-use bugs
(`specs/progress/2026-10-08-perceus-parent-released-before-field-use.md`).
A finding exits 3 and names the stage and function: the first stage listed is
the pass that broke it. Always on in `run_snapshots` and the hand-rolled
pipelines in `test_codegen.ml`. Design: observability plan §6 (A1).

**Don't:** suppress a finding by name without classifying it; the checks' false
positives are fixed in `lib/tir/tir_verify.ml` with a comment saying why.
## Which commit broke it?

```bash
scripts/bisect-ir.sh GOOD BAD FILE          # first PR merge whose emitted IR for FILE differs
scripts/bisect-output.sh GOOD BAD FILE [--expect OUT]   # ... whose compiled program behaves differently
```
Both run in a throwaway worktree with a private `HOME`, bisect `--first-parent`
along `main`'s PR merges, skip commits that do not build, and print the blamed
merge with its `specs/progress/` entry. `bisect-ir` renumbers fresh names
(`$lamN`, numbered `%` locals) before hashing, because a lambda added anywhere
in the stdlib renumbers every program's IR; `--exact` hashes the raw IR.
`bisect-output` compiles each step against that commit's own `runtime/` and
`stdlib/` (`MARCH_RUNTIME_DIR`, `MARCH_STDLIB`), so runtime changes are seen.

**Don't:** `git bisect` by hand in your own checkout: a targeted build there
does not restage `runtime/`, and the stale `_build` stdlib copy leaks in.

## Which optional pass?

**First command:** `--bisect-pass`.
```bash
./_build/default/bin/main.exe --bisect-pass FILE              # vs the interpreter
./_build/default/bin/main.exe --bisect-pass FILE --expect OUT # vs a known-good stdout
```
It reports the smallest set of optional TIR passes whose removal makes the
compiled output right. If disabling all of them does not help, it says so; then
the bug is in a mandatory pass, codegen or the runtime. Any build takes
`--disable-pass P1,P2` (or `MARCH_DISABLE_PASS`, in the CAS key), and
`--list-passes` names the passes. Each probe is a full compile, so expect about
twenty of them. `MARCH_BISECT_TIMEOUT` (seconds, default 60) bounds each run.

Two of the switches only save compile time and never change the program:
`dce-pre-mono` (the reachability prune before Mono) and `lazy-lower` (lower
only the stdlib fn bodies that prune can reach; the rest stay stubs). A
compile that dies with `the pre-mono prune reached X, a standard-library
function whose body lazy lowering did not lower` or `lazy lowering: ...` is a
lazy-lowering bug: `--disable-pass lazy-lower` works around it, and
`scripts/lazy-lower-gate.sh FILE` shows whether the two modes emit different
IR (specs/progress/2026-11-26-lazy-stdlib-lowering.md).

A crash or refcount abort that needs a `kill` of an actor parked in `receive()`: build with
`MARCH_UNWIND=off`. If that fixes it, a cleanup pad (`lib/tir/unwind.ml`) released something its
frame did not own. `MARCH_DEBUG_UNWIND=2` prints what each pad releases. `MARCH_UNWIND_CHECK=1`
makes the pass also run its plain fixpoint loop and exit 3 if the fast one disagrees. Reproduce with
`MARCH_MALLOC=libc` or `MARCH_SANITIZE=1`: the bundled allocator hides these.

Outside the TIR passes: `MARCH_NO_UNBOX=1`, `MARCH_NO_INLINE_RC=1`, `--no-opt`
(triage.sh tries these). `MARCH_NO_TRMC` **does not exist** (removed
2026-09-21; TRMC is mandatory).

A dev `--compile` (below `-O2`) of a program of TIR weight 5,000 or more is split
into up to 8 LLVM units, compiled in parallel (`default_units` in `bin/stage_backend.ml`).
`MARCH_UNITS=1` builds one unit: try it when a dev build misbehaves and the
interpreter and a `--release` build do not. The split build's IR is `<file>.ll`
plus `<file>.u<k>.ll`; `--emit-llvm` alone writes one file unless `MARCH_UNITS`
is set. `scripts/units-oracle.sh --units "auto 8"` compares split builds with
the one-unit build over `bench/` and `test/native/`.

A split build links stored objects for the units whose IR text did not change
(`~/.march/cas/objects-v1/`, `lib/cas/object_store.ml`). `MARCH_NO_OBJECT_STORE=1`
compiles every unit: try it when a dev build misbehaves only after an edit, or
only on one machine. If that fixes it, `MARCH_OBJECT_STORE_VERIFY=1` on the same
build names the unit whose stored object differs from a fresh compile (exit 1,
both objects kept beside the output). `MARCH_ECHO_CC=1` shows which units were
hits (`MARCH_OBJ_HIT`) and which went through clang.

A unit whose record the store has is not emitted either (`MARCH_EMIT_SKIP: unit K of N`,
`emit-skip(n/m)` under `--timings`; it has no `<file>.u<k>.ll`). The record's key is
computed before emission (`lib/cas/unit_key.ml`). `MARCH_NO_EMIT_SKIP=1` emits every
unit and keeps the store: if that fixes a build that `MARCH_NO_OBJECT_STORE=1` also
fixes, the pre-emit key missed an input. `MARCH_OBJECT_STORE_VERIFY=1` then names the
unit (`its pre-emit record names the text ..., and emitting the unit gives ...`).
To see why a unit was NOT left out: `MARCH_EMIT_SKIP_DEBUG=<file>` writes one line per
hashed input (diff two builds' files to find the input that changed) and prints, per
unit, the key's three parts, `no record`, or how many traced reads changed.
`scripts/check-emit-state.sh` fails when the emitter reads process state the key does
not cover.

A program that misbehaves at `--opt 0`/`--opt 1` and not at `--opt 2`, or the
reverse: besides clang's level, the TIR passes number their fresh names per
function below `-O2` and in one sequence over the module from `-O2` up
(`Tir_names.fn_local_counters`). `MARCH_FN_LOCAL_COUNTERS=0` or `=1` forces
either numbering at any level (in the CAS key), which tells the two causes
apart; `scripts/ir-canon-diff.sh` shows whether anything but names differs
(specs/progress/2026-12-21-tir-counters-per-function.md).

**Shrink the program first** when it is large:
```bash
./_build/default/bin/main.exe --reduce FILE --oracle 'sh oracle.sh {}'
```
The oracle exits 0 while the candidate still shows the bug. Make it check that
the candidate still compiles and runs, or the reducer will "find" a syntax
error. The reducer removes declarations, then lines, and writes
`FILE.reduced.march`.

**Don't:** compare an A/B with a switch on a warm cache without checking the
switch is in the CAS key (`MARCH_DEBUG_CASFLAGS=1`, below). A switch missing from
the key reuses whichever variant was cached first.

## Crash, memory corruption, use-after-free

**First command:** `MARCH_SANITIZE=1` (ASan + UBSan build of the program).
```bash
MARCH_SANITIZE=1 ./_build/default/bin/main.exe --compile FILE -o /tmp/x_asan && /tmp/x_asan
```
`MARCH_SANITIZE=1` builds also abort on `march_free` of a shared object and on a
TRMC hole fill that finds the slot non-null.

On macOS the driver first checks that the C compiler's sanitizer runtime starts
at all: Apple clang 17 (Xcode 26) and LLVM 21 deadlock in ASAN init on macOS 26
(every binary, even C hello-world, hangs silently before `main`). It falls back
to Homebrew LLVM (`brew install llvm`, 22+ works) with a note, or exits with an
explanation; `MARCH_SANITIZE_CC=/path/to/clang` picks the compiler.

`--debug-info` emits per-function DWARF (a `DISubprogram` per March fn plus
`!march.provenance`) and links with `-g`, so `lldb`, ASan reports and `perf`
name March functions. `--dump-provenance` prints the fn-name → origin table
(which specialisation or lambda a mangled name came from).

**Don't:** park, `lldb`-attach and `kill -9` a wedged compiled March process
(it has kernel-panicked a Mac). On macOS, ASan binaries can hang under endpoint
security; reproduce in a Linux container.

## Wrong value, ASan-clean

**First command:** `MARCH_REPR_AUDIT=1` on the compile. It records every
representation decision codegen makes and reports a type encoded or decoded by
mixed families (boxed vs unboxed, niche vs tag). ASan-clean wrong values are
usually a repr mismatch, not a use-after-free.

## Leak: who took the unreleased reference?

**First command:**
```bash
./_build/default/bin/main.exe --rc-trace --compile -o prog FILE    # or MARCH_RC_TRACE=1
MARCH_TRACE_GC=1 ./prog
scripts/gc-trace-report.py trace/gc            # --site PATTERN, --addr HEX, --top N
```
**Read it:** every object live at exit with its type, allocation site and full
inc/dec history, each step named `<fn>#<ordinal>:<runtime callee>`. Exit 1 while
anything is live. `kill -USR2 PID` flushes a live process's trace first.

**Don't:** treat an RC unit test asserting a mechanism ("has `EIncRC`") as proof
of no leak; one has pinned a leak before. A leak fix can unmask a use-after-free
elsewhere: run the sanitizer after it. Release IR is byte-identical with
`--rc-trace` off.

## Cache looks wrong (stale binary, flag ignored)

```bash
MARCH_DEBUG_CASFLAGS=1 ./_build/default/bin/main.exe --compile FILE -o /tmp/x   # key: target, flags, src=, ch=
MARCH_DEBUG_CASFLAGS=2 ...                                                      # + per-SCC hash lines
rm -rf .march/cas/artifacts-v2 ~/.march/cas/artifacts-v2                       # BOTH: builds write through to ~/.march; NOT artifacts/ (inert v1)
```
`march query why-miss FILE` answers "why did this rebuild?" directly: it diffs
every key input (compiler, runtime, stdlib, flags, each keyed file) against the
last successful build's record. `march query key FILE` prints the inputs.
`src=` digests only the source/TIR input and is comparable across compiler
builds; `ch=` folds in the compiler executable. After editing `runtime/*.c`, a
targeted `dune build bin/main.exe` does **not** restage the runtime; build
something that does (`dune build --root .`) or the edit is not in the build.

**A dependency typecheck layer** (`~/.march/cas/tclayers-v1/`, `specs/features/typecheck-layer.md`)
holds the typechecked dependencies of a project with a `MARCH_LIB_PATH` directory outside its own.
`MARCH_TYPECHECK_LAYERS_DEBUG=1` prints what became of it (`hit`, `built`, `off: <why>`).
`MARCH_TYPECHECK_LAYERS=0` checks the whole program: try it when a diagnostic or a type looks wrong
only in a project with dependencies. If that fixes it, `MARCH_TYPECHECK_LAYERS=verify` on the same
build runs both checks and exits 3 with the lines that differ (the two summaries are kept in the
temporary directory). `rm -rf ~/.march/cas/tclayers-v1` empties the store.

**Stored project modules** (`specs/features/typecheck-module-store.md`), only when
`MARCH_TYPECHECK_MODULES` is set. If a build misbehaves with it and not without, run the same build
with `MARCH_TYPECHECK_MODULES=verify`: exit 3 and the lines that differ name what went stale.
`MARCH_TYPECHECK_MODULES_DEBUG=1` says which modules were reused and why the others were not.
`rm -rf ~/.march/cas/tcmodules-v1` empties the store.

**The proofs run beside code generation** (`bin/proof_overlap.ml`, `specs/features/proof-overlap.md`)
in an ordinary `--compile`, and beside the capability check in `march check`.
`MARCH_PROOF_OVERLAP=0` proves first, as `--timings` does: try it when a build's text, exit status or side files look wrong. Until the proofs have passed,
everything the parent prints is held in a file, so a debug print shows late, or not at all if the
proofs reject the program. `scripts/proof-overlap-oracle.sh --only NAME` compares the two modes.

## Compile is slow

**First command:** `--timings` prints per-stage stamps to stderr (each TIR
pass's line also carries its counts: `fns allocs stack inc dec reuse jp`), including
`alloc-contract` (the `@[no_alloc]` analyses), `unwind` (cleanup pads,
`Unwind.plan`), `cas-hash` (SCC build + Merkle hashing before the post-TIR lookup) and
`hash-tables` (the RPC admission and hot-reload hash tables, `lib/cas/hash_tables.ml`;
near zero when the build reads none).
```bash
scripts/compile-time-bench.sh          # cold / warm / edit scenarios over a corpus, three buckets
```
**The `llvm-emit` stamp is large:** `MARCH_EMIT_PROF=1` breaks it down for a split build
(prepass, keys and lookups, units, shared unit, the driver's rewrites), and
`emit-skip(n/m)` says how many units were not emitted.

**The `infer` stamp is large:** `MARCH_TC_PROF=1` prints the typechecker's own table to stderr
(`lib/typecheck/tc_prof.ml`): CPU milliseconds per section of `check_module_core`
(`[tc-prof] section pass2 3954.9`) and, for pass 2, per source file a top-level module came from
(`[tc-prof] file <path> <ms> <decls>`). It works for `march check` too, which has no `--timings`.
With a dependency layer in use the dependency files have no line: `layer-read` and
`layer-install` are what they cost instead.

**The `refine` stamp is large:** `MARCH_REFINE_PROF=1` (with `--check` or a compile, or
`march check`) prints the stage's own table to stderr (`lib/refine/prof.ml`): wall time per
phase of each pass of `Refine_check.check_module_pass`, time and calls of the discharge path
(key, cache lookup, solver), the VC-cache hits and misses by stage, and `visit <file>` per
source file. Two passes in the table mean a late metric certificate
(`MARCH_REFLECT_DEBUG=1` names the functions). The switch only measures.
**A lemma is skipped with `reflect-budget`, or a recursive lemma is refused (`invalid_lemma`,
L4) although its recursion plainly ends:** `MARCH_REFLECT_DEBUG=budget` prints one
`reflect-budget:` line per query that ran out of its 32 unfoldings, with the count per
function (move the calls that dominate into a helper lemma, or give a small helper
`@[reflect(fuel: 1)]`). `MARCH_REFLECT_DEBUG=ih` prints one `reflect-ih:` line per recursive
lemma or function: `eligible`, or what keeps its induction hypothesis from being used (its
own certificate, or a recursive callee without one). Check the file as the entry
(`--check --stdlib-source stdlib/<m>.march`): the driver hides a stdlib file's diagnostics
from a program that only uses it.
A written metric the guards alone prove is decided before the encoder, which spares that second
pass (`Refine_check.early_metric_certs`, a `reflect-early:` line per function);
`MARCH_REFINE_EARLY_CERTS=0` puts every certificate back on the two-pass route, for an A/B.
`Refine_reflect.install` runs its analysis for two certificate tables and shares the part
that reads no certificate (`analyze_multi`); `MARCH_REFLECT_ANALYZE_CHECK=1` also runs the
two analyses separately and fails the check if the rows or an exported table differ.
`MARCH_REFINE_RESOLVE_CHECK=1` does the same for the call resolutions
`Refine_resolve.resolve_call` remembers.

**Don't:** use absolute-ms baselines as regression detectors. Only a same-box
A/B against a compiler built from the base commit means anything; check the load
average first. The two compilers must load the same stdlib: build the base in its own
worktree (a copied binary looks for the stdlib relative to itself and was seen to check a
different program), and set `MARCH_STDLIB=<tree>/stdlib` for each run, or restage with
`dune build --root . @stdlib/all`. A targeted `dune build bin/main.exe` leaves
`_build/default/stdlib` as it was, so after a merge that touched `stdlib/` the compiler
checks the old one and looks faster than it is. `MARCH_REFINE_PROF`'s discharge counts are
the tell: they must be equal on both sides.

## An unproven refinement obligation (`refinement_unverified`, `cap verified` error)

First command: `march --check --refine-report FILE`. It prints the user-code ledger (proved,
violated, trusted, skipped) and each skip's reason (`solver-undecided`,
`unconstrained-subject`, `partial-conjunct`, …).

Then let the checker propose the missing contract rather than writing one by hand:
`march --check --refine-infer FILE` (dry run), or `forge refine --infer --diff` for a project.
The project form checks every file as one unit, so a caller in another file counts. Apply with
`--refine-infer-apply` / `forge refine --infer --apply`.

- **No proposal:** the reason is in the output.
  - `refused (caller-violation)`: the contract would break a caller.
  - `external-callers`: a public function with no caller in the unit; add `--apply-public`.
  - `scc-unsupported`: mutually recursive functions.
  - Otherwise, no candidate the checker proves closes the site.
- **A skip no proposal can close is a checker gap.** Check `specs/todos/` for its reason before
  filing a new one.
- **`--refine-infer-apply` exit 3** ("the re-check did not match the prediction") is an
  inference bug and every edit has been reverted. Reduce it to a small fixture and add it to
  the `infer-apply` group of `test/test_refinecheck.ml`. Probe/real divergences seen so far:
  - global checker tables a probe forgot to patch;
  - a pass that re-registers the witness module.

## Prove a refactor changed no behaviour

Record a baseline on the base commit, check on yours. **Prove the oracle goes
RED on an intentional perturbation before trusting a GREEN** (two of these once
shipped broken and were certified "verified"). Run under a **private `HOME`**.

| Oracle | What it compares | Blind to |
|---|---|---|
| `scripts/ir-oracle.sh baseline\|check DIR` | `--emit-llvm` hashes over ~240 programs, as a dev build (`-O0`); `MARCH_ORACLE_FLAGS="--opt 2"` compares release IR instead | the interpreter (`lib/eval/`), `lsp/` |
| `scripts/refine-oracle.sh baseline\|check DIR` | refinement diagnostics over ~297 fixtures | its corpus has no violation programs: perturb a verdict, not a message |
| `scripts/types-oracle.sh baseline\|check DIR` | core-AST inference results + diagnostic text (two tiers) | programs it doesn't contain |
| `scripts/determinism-oracle.sh [--corpus small\|all] [--self-test]` | same source under cold/warm `HOME` × two cwds: `.ll` and `--dump-impl-hashes` identical | needs no baseline; proves environment-independence, not correctness |

None of them sees match-arm order, module-initialisation order, or behaviour the
corpus doesn't exercise. `--dump-impl-hashes` (with `--emit-llvm`/`--compile`)
writes `<file>.hashes`: symbol, impl hash, sig hash per post-TIR def.

`dune build @types-check` **without `--force`** is an empty check that exits 0.

## TIR shape changed on purpose

```bash
UPDATE_SNAPSHOTS=1 ./_build/default/test/run_snapshots.exe -e
git diff test/snapshots/                # this diff IS the review artifact
```

## Machine-readable diagnostics

`--check-json` emits diagnostics as NDJSON on stdout (what `forge fix` consumes).
`march --check-json F1 F2 ...` is the project form `forge fix` uses: F1 is the entry, and
one run reports every file, each file's fixes verified as `--check-json FILE` would verify
them (`Fix_verify.verify_files` in `bin/fix_verify.ml`; `MARCH_FIX_VERIFY_JOBS` caps the
parallel re-checks).

## A test or CI job is red

1. Reproduce with `scripts/run-tests.sh <suite>` (never a bare `dune runtest`
   inside a worktree; pass `--root .`).
2. Check `main`'s own recent runs for the same failure before blaming the diff.
3. A known timing flake gets **one** re-run and a PR comment naming it. A second
   red is real.
4. For CI log reading and flake policy, load the `steward` skill.

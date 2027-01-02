# March compiler

March is a statically-typed functional language (ML/Elixir hybrid) compiled with OCaml 5.5.1.

## Keeping specs up to date

**IMPORTANT:** When implementing a feature, always update `specs/todos/` and `specs/progress/` in the same commit:
- `specs/todos/` contains one open item per file, named `YYYY-MM-DD-slug.md` (date logged). See `specs/todos/README.md`.
- `specs/progress/` contains one completed item per file, same naming convention. See `specs/progress/README.md`.
- When an item is finished, `git mv` its file from `specs/todos/` to `specs/progress/` (or delete it and add a new
  dated file in `specs/progress/`) in the same commit that lands the fix; don't leave a stale open file behind.
- Don't hand-maintain a running "Current State" test count anywhere; run `scripts/run-tests.sh` for the live number.
- **Tree-sitter grammar.** A PR that changes `lib/parser/parser.mly` or `lib/lexer/lexer.mll` either extends
  `tree-sitter-march/grammar.js` or lists its new fixtures in `tree-sitter-march/known-failures.txt` (and a new
  keyword in `tree-sitter-march/keyword-allowlist.txt`) with a `specs/todos/` entry, in the same PR.
  `scripts/check-tree-sitter.sh` (CI job `tree-sitter`) enforces it.

These directories are the canonical record of what exists. Do not let them go stale. One item, one file; this
structure exists specifically so two PRs filing or closing different items never conflict with each other.

**Language reference: edit `specs/lang/`, never `docs/`.** `specs/lang/` is the canonical
language reference. The chapter pages the site serves (`docs/actors.md`, `docs/types.md`, …;
every `specs/lang/*.md` with Jekyll front matter) are GENERATED from it by
`scripts/gen-lang-docs.py` and committed. Edit the `specs/lang/` chapter, run
`scripts/gen-lang-docs.py`, and commit both; doc-lint Check F fails on a hand-edited or
un-regenerated `docs/` chapter. `docs/pagefind/` is still bot-owned: don't regenerate it in a PR.
The in-browser March (`docs/assets/march.js`, `march_compile.js`, `march_stdlib.js`,
`docs/assets/tetris/`) is bot-owned too: `gen-browser-repl.yml` rebuilds it with
`scripts/build-browser-repl.sh` after each merge and opens a PR from `bot/browser-repl`. A PR need not regenerate it; CI's
`browser-repl` job builds it fresh and runs `scripts/browser-repl-smoke.js`.

**Doc freshness lint.** `scripts/check-docs.sh` (run in CI) guards the current-truth docs
(root guides, `docs/`, `specs/features/`, the agent SKILL) against two kinds of rot: dead
compiler-source pointers (e.g. a path that moved) and stale stdlib module counts. It also
checks the conformance-corpus INDEX counts, the quarantine aliases against their inventory
todo (Check E), and, with `CHECK_STDLIB_HTML=1` where the generated pages are expected
fresh, that every public stdlib symbol is anchored on its generated page (Check D). A
sibling, `scripts/check-runtime-sources.sh`, polices every hand-maintained runtime C link
list (drivers, JIT, dune rules) against `runtime/sources.list`; adding a runtime `.c`
means adding one manifest line with a role. `scripts/check-actor-rc-stores.sh` (also CI)
forbids a plain store to an actor record's refcount word (word 0); change it only
through `march_incrc`/`march_decrc`. `scripts/check-emit-state.sh` pins the process state
LLVM emission reads (see "Units left out of emission" below). It does
**not** lint the historical corpus (`specs/plans/`, dated design specs, `specs/todos/`,
`specs/progress/`). If a current doc must reference a since-removed file or a frozen
count, say so in words ("no longer exists", "removed") or add a `doc-lint:ignore-count` /
`doc-lint:ignore-file` marker; don't silently let the pointer rot.

## Maintaining the changelog

`CHANGELOG.md` (repo root, [Keep a Changelog](https://keepachangelog.com/en/1.0.0/) format)
is the user-facing digest of what shipped, a different audience than `specs/progress/`
(implementer-level detail, one file per fix). When a user-visible fix, feature, or
behavior change lands, add a bullet under `## [Unreleased]` in the same commit (`### Added`
/ `### Fixed` / `### Changed` / `### Documentation` as appropriate; see existing entries).
Skip purely internal refactors with no observable effect. When a release is tagged, rename
`[Unreleased]` to the new version + date and start a fresh empty `[Unreleased]` above it;
don't backfill history for versions that predate the file.
Once a version is tagged and a later release supersedes it, move its section verbatim to
`changelog/X.Y.Z.md` (heading kept, so `scripts/changelog-section.sh` still finds it) and
add it to the "Past releases" list at the top of `CHANGELOG.md`.

## Build & test

What CI runs, and what each job is for: `.github/workflows/README.md`.

The opam switch is `march`. `opam` and `dune` are available directly in PATH; no wrapper needed.

**NEVER use `eval $(opam env ...)` or any opam env setup prefix.** Run `dune`, `opam`, etc. directly without any preamble.

**Worktree note:** a bare `dune build`/`dune runtest` run from inside a `.claude/worktrees/*`
checkout can silently target the WRONG tree. Dune resolves its workspace root by walking up
to the *outermost* ancestor directory containing a `dune-project` — since a worktree lives
nested inside the main checkout's directory tree, that's the main repo's root, not the
worktree's own `dune-project`. The main repo's root `dune` file excludes `.claude`
(`(dirs (:standard \ .claude))`), so the build resolves to `Error: No rule found for alias
.claude/worktrees/<name>/default` — an error easy to misread as "nothing to build" rather
than "wrong tree entirely." **Always pass `--root .` explicitly** when building/testing from
inside a worktree (`dune build --root .`, `dune runtest --root .`); `scripts/run-tests.sh`
already handles this correctly and is the preferred entry point regardless.

```
dune build          # build everything
dune runtest        # run all tests
dune exec march -- file.march   # run the compiler
```

### Parallel-agent / reliable test invocation

**Run only what your change can reach.** `scripts/affected.sh` maps the files changed since the
merge-base with `origin/main` (committed, uncommitted and untracked) to the suites, dune aliases,
oracles and checks that cover them, and `--run` runs that plan (`-q` unless `--full`). A path
with no rule selects everything, so an unknown change is never under-tested. It is for the edit
loop; the full suite still runs before merge. `scripts/test-affected.sh` pins its mapping (CI:
doc-lint); when you add a suite or a lib directory, add its rule there too.

```bash
scripts/affected.sh                    # print the plan and why each file selected what
scripts/affected.sh --run              # run it
scripts/affected.sh --run --no-oracles # suites and checks only
```

`dune runtest` uses a per-project RPC daemon. Stale zombie dune processes from prior sessions block new runs and prevent log files from updating. Use one of:

```bash
# 1. Agent-safe script — shuts down stale daemon, builds, runs binaries directly
scripts/run-tests.sh                   # full suite (~17s)
scripts/run-tests.sh -q                # quick only, skips Slow tests (~2s)
scripts/run-tests.sh compiler eval     # subset by name
scripts/run-tests.sh -q stdlib         # quick subset
scripts/run-tests.sh stdlib_march      # the .march test files under test/stdlib/
scripts/run-tests.sh test_jit          # REPL-JIT / --jit alcotest suite
scripts/run-tests.sh lsp               # the LSP analysis suite (lsp/test/)
scripts/run-tests.sh refinecheck       # z3-backed refinement-check suite (full-run only; groups run 4-way, MARCH_TEST_PROCS)

# Suites: compiler, eval, codegen, stdlib, stdlib_march, test_jit, lsp, utf16,
# jsonrpc, incremental, query_cli, refinecheck, errors, test_reports, captures
# (capture sets: test/run_captures.exe, goldens via UPDATE_CAPTURES=1). The five
# before refinecheck are the LSP suites and live under lsp/test/, not test/. An unknown
# name is a hard error listing the known suites, not a confusing dune build
# failure.

# 2. Direct binary invocation (no dune RPC at execution time)
dune build test/run_compiler.exe test/run_eval.exe test/run_codegen.exe test/run_stdlib.exe test/test_stdlib_march.exe test/test_jit.exe test/test_refinecheck.exe
./_build/default/test/run_compiler.exe -e
./_build/default/test/run_eval.exe -e
./_build/default/test/run_codegen.exe -e
./_build/default/test/run_stdlib.exe -e
./_build/default/test/test_stdlib_march.exe -e
# test_jit needs MARCH_BIN pointed at a freshly built compiler or its cases
# silently skip (reported as passing) — scripts/run-tests.sh sets this for
# you; direct invocation needs it explicitly:
MARCH_BIN="$PWD/_build/default/bin/main.exe" ./_build/default/test/test_jit.exe -e
# test_refinecheck needs z3 on PATH or its ~550 z3-gated cases all report
# [SKIP] while alcotest still exits 0 ("Test Successful") — scripts/run-tests.sh
# checks for z3 and fails loudly if it's missing; direct invocation does not,
# so check `command -v z3` yourself first.
./_build/default/test/test_refinecheck.exe -e
# One process unless MARCH_TEST_PROCS=N (groups in N children); one group:
# MARCH_TEST_GROUP=<group> ./_build/default/test/test_refinecheck.exe -e
# The LSP suites live under lsp/test/. test_jsonrpc drives a real march-lsp
# process over stdio, so lsp/bin/main.exe must be built or all 22 of its cases
# die with Unix.ENOENT; and they are cwd-sensitive -- run them from the repo
# root or test_lsp's "introduce pipe offered" case fails spuriously.
dune build lsp/bin/main.exe lsp/test/test_lsp.exe lsp/test/test_utf16.exe lsp/test/test_jsonrpc.exe lsp/test/test_incremental.exe lsp/test/test_query_cli.exe
./_build/default/lsp/test/test_lsp.exe -e

# 3. Standard dune flags for one-off runs
dune runtest --no-buffer   # real-time output (lines appear as they're written)
dune runtest --force       # re-run even if inputs are cached (avoids silent no-output)
```

To unstick a stale daemon: `dune shutdown` (dune 3.x).

**Shared dune cache.** Dune's build cache is enabled user-globally
(`~/.config/dune/config`), so identical compilation actions are reused across
all worktrees and sessions instead of recompiled; a fresh worktree's build is
mostly cache hits. If you suspect the cache during compiler debugging, bypass
it with `DUNE_CACHE=disabled dune build ...`. Bound its growth occasionally
with `dune cache trim --size 20GB`.

24 tests in `run_stdlib` are marked `Slow` and skipped by `-q`: 6 JIT/interpreter
parity tests (~5s), 15 compiled adversarial regression tests (~20s), 2 pbkdf2
key-derivation tests (~3s), and 1 vault concurrency test. Run the full suite
before merging to main.

After implementing or completing a feature, `git mv` its file from `specs/todos/` to `specs/progress/` (or file a new dated entry in `specs/progress/`) to keep them current.

After changing a feature, run the benchmark(s) that exercise it to catch regressions; see `specs/benchmarks.md` for the mapping. Quick reference: Perceus/FBIP changes → `bench/tree_transform.march`; closure/HOF changes → `bench/list_ops.march`; allocation/GC changes → `bench/binary_trees.march`. **Always run benchmarks compiled** (`march --compile --opt 2 bench/<name>.march -o /tmp/<name> && /tmp/<name>`), and always with `--opt 2` or `--release`: a plain `--compile` is a dev build, the program at clang `-O0`; interpreted (`dune exec march --`) can take hours on `fib`-shaped benchmarks.

**A new `bench/*.march` must be registered in `test/test_bench_gate.ml`** (gated with its expected output, or skip-listed with a reason), or the `bench-gate` CI job goes red for everyone.

### When something breaks

Run `scripts/triage.sh FILE` first. For everything else (stage dumps, pass switches, sanitizer, leak tracing, cache keys, slow compiles, the oracles, CI flakes), load the `march-debug` skill; for driving a PR to green, the `steward` skill. Never skip, disable or quarantine a test to get green.

Suspected miscompile: `scripts/triage.sh FILE [--fn NAME] [--deep]` runs interp-vs-compiled, the optional-pass switches, per-stage TIR dumps and an ASAN rebuild, one screen (`--help`).

Leak hunt (who took the unreleased reference): build with `march --rc-trace --compile -o prog FILE`
(or `MARCH_RC_TRACE=1`; own CAS tag), run `MARCH_TRACE_GC=1 ./prog`, then
`scripts/gc-trace-report.py trace/gc` prints every object live at exit with its type, allocation
site and full inc/dec history, each step named `<fn>#<ordinal>:<runtime callee>`
(`--site PATTERN`, `--addr HEX`, `--top N`; exit 1 while anything is live). `kill -USR2 PID` flushes
a live process's trace first. Release IR is byte-identical with the switch off (`scripts/ir-oracle.sh`);
`MARCH_SANITIZE=1` builds additionally abort on `march_free` of a shared object and on a TRMC hole fill
that finds the slot non-null.

### TIR golden-snapshot tests

`test/run_snapshots.exe` pins the pretty-printed TIR (`lib/tir/pp.ml`) for a small
hand-picked corpus (`test/snapshots/src/*.march`) at two pipeline stages,
post-lower (`test/snapshots/lower/*.expected`) and post-Perceus/RC-insertion
(`test/snapshots/perceus/*.expected`), so a lowering/monomorphization/
defunctionalization/Perceus refactor that changes the emitted IR shape shows up
as a readable diff instead of only surfacing later as a runtime regression.
Regenerate on purpose after an intentional TIR-shape change with
`UPDATE_SNAPSHOTS=1 ./_build/default/test/run_snapshots.exe -e`, then review
`git diff test/snapshots/` before committing; the diff IS the code review
artifact. See the workflow/design comment at the top of `test/test_snapshots.ml`
for the full detail (printer choice, prelude-noise filtering, fresh-name-counter
determinism).

### Golden rendered-diagnostic corpus

`test/run_errors.exe` (suite `errors`) runs `march --check` and `--check-json` on every
`test/errors/<slug>_<n>.march` and pins the full output in `.expected` (exit code, rendered
diagnostics with carets, labels, notes, `[slug]`, explain pointer, and each machine fix as a
diff) and `.json.expected`. A program carrying `-- EXPECT-ERROR:` must also still contain that
fragment. After an intentional message change: `UPDATE_ERRORS=1 ./_build/default/test/run_errors.exe -e`,
then review `git diff test/errors/`. `ERRORS_ONLY=cap_,type_mismatch_3` limits a run to cases whose
name starts with one of the prefixes (the edit loop; the full run still gates). The run also
lints each message for compiler-generated names the program never wrote (`$cb_arg`, `S_…`,
`…_Msg`, `Cons`); known leaks are listed in `test/errors/internals-allowlist.txt`, which may only
shrink. New reject programs and `--explain` pages are added by
`scripts/seed-error-corpus.sh` (idempotent; never renames an existing case).

### Golden test-failure reports

`test/run_test_reports.exe` (suite `test_reports`) runs every `test/test_reports/<name>.march`
(test modules whose tests all fail on purpose) with `march test`, compiled with
`--compile --test`, AND with `--target js --test` under node, and requires every run's failure
block to equal `<name>.expected` (a fixture the JS target can't build yet is listed, with its
reason, in `js_unsupported`). It pins the report text (`lib/errors/test_report.ml`) and that the
interpreter (OCaml), a compiled binary (`march_assert_fail` in `runtime/march_runtime.c`,
`stdlib/check.march`) and the JS runner (`runtime/march_runtime.mjs`) print it byte for byte
the same: the value differ exists three times, so change all three. After an intentional change:
`UPDATE_TEST_REPORTS=1 ./_build/default/test/run_test_reports.exe -e`, then review
`git diff test/test_reports/`.

### Refactor oracles: prove a change moved no behaviour

Three scripts exist to prove a refactor changed no observable behaviour. Each
records a baseline, then compares. A fourth, `determinism-oracle`, needs no
baseline: it compares one compiler against itself across environments. **Prove any oracle goes RED on an intentional
perturbation before you trust a GREEN**; two of these three shipped broken
(a `${1:?usage … {a|b} …}` bash expansion ends at the *first* `}`, so the mode
argument was mangled and every run crashed before touching a fixture), and one of
them was certified "verified" by a review while in that state.

```
scripts/ir-oracle.sh     baseline|check <dir>   # hashes --emit-llvm over ~240 programs
scripts/refine-oracle.sh baseline|check <dir>   # refinement diagnostics over ~297 fixtures
scripts/types-oracle.sh  baseline|check <dir>   # two-tier: core-AST inference results + diagnostic text
scripts/determinism-oracle.sh [--corpus small|all] [--split UNITS] [--self-test]  # same source, cold/warm HOME × two cwds: .ll + --dump-impl-hashes identical; --split: real split builds, cold and warm object store (unit IR, object keys, stored object = fresh compile)
scripts/units-oracle.sh [--units "2 4 module provenance auto"] [--corpus bench|native|all] [--stability]  # MARCH_UNITS split vs MARCH_UNITS=1: same exit status and stdout (`auto`: the dev default, unset); --stability: provenance units keep their functions after an edit
scripts/units-emit-oracle.sh [--units "4 module"] [--emit-jobs N]  # MARCH_UNITS units emitted in parallel vs serially: every unit file byte-identical
scripts/backend-oracle.sh baseline|check <dir> [--corpus bench|native|all] [--modes "dev units ..."]  # two compilers: same clang command lines (MARCH_ECHO_CC), cache behaviour and program output, per build mode
scripts/proof-overlap-oracle.sh [--corpus errors|native|refine|all] [--only REGEX]  # one compiler, proofs first vs beside code generation: same text, exit status and IR
```

The ir and refine oracles fan out over `MARCH_ORACLE_JOBS` processes (default: CPU count;
types-oracle uses 8) under a private `HOME`, so they finish in minutes, not most of an hour.
refine and types run each fixture from its own fresh cwd: the compile CAS and the VC cache
live under `<cwd>/.march/cas`, and a warm VC cache replays a stored z3 counterexample, which
changes diagnostic text. For the usual question ("did my branch move anything since it forked"),
skip the manual baseline dance:

```
scripts/oracle-base.sh ir refine       # baseline at merge-base(HEAD, origin/main), cached; then check this tree
scripts/oracle-base.sh all --base REF  # ir + refine + types against another base
```

`ir-oracle.sh` emits the default dev build (`-O0`), whose names are numbered per function and may
move on purpose. To prove a change left RELEASE IR alone, add `MARCH_ORACLE_FLAGS="--opt 2"`
(either script; a baseline and its check must use the same flags).

It exports the base commit with `git archive`, builds it, records the baseline with THIS tree's
oracle script, and caches only the manifests under `~/.cache/march-oracle-base/<sha>-<script-hash>/`.
Later runs on the same base only do the check. Editing an oracle script invalidates its cache
entry. A fixture your branch adds or edits shows up as a change; that is expected.

What they do **not** cover, which matters when choosing one:
- `ir-oracle` is blind to `lib/eval/` (the interpreter is never emitted as IR) and
  to `lsp/`; a green there proves no property of those trees. For interpreter
  changes use the test suite plus `bench/run_interp_bench.sh --modes interp`.
- `types-oracle` is two-tier because neither channel suffices on its own: `--check`
  prints no output on an accepting program, and `--emit-core-ast`'s JSON keeps only
  each diagnostic's first line, dropping provenance and hint text.
- `backend-oracle` is the only one that reaches the emit, clang and link region
  (`bin/stage_backend.ml`). It takes about three hours a side on four cores over the full
  corpus; `--corpus bench` or `--only REGEX` for the edit loop. Record the baseline with the
  OLD compiler (`MARCH_ORACLE_EXE=<a saved copy>`), then check the new one with
  `MARCH_ORACLE_BASE_EXE=<the same copy>`, so builds that differ only by parallel cache order are
  rebuilt alone with both. `MARCH_BACKEND_ORACLE_RESUME=1` continues an interrupted run. It does not see
  the post-TIR cache store (its second build is a source-level hit); `test/test_post_tir_cache.ml` does.
- No oracle sees **match-arm order**, **module-initialisation order**, or any
  behaviour the corpus does not exercise. A reordering refactor can be green and
  wrong; check those properties directly.
- Run oracles under a **private `HOME`**: `~/.cache/march` is shared across
  worktrees and its cached spans carry the populating worktree's absolute paths,
  which produces phantom diffs naming someone else's directory.

Related: `dune build @types-check` **without `--force` is an empty check**: it exits 0
with a zero-byte log. Assert on the log's contents, never on the exit code.

## Agent skills

The repo carries its own skills in `.claude/skills/<name>/SKILL.md` and slash commands in
`.claude/commands/`. Load the one that matches the task; each is checked into the repo, so keep
it current when the code it describes changes (doc-lint checks their source pointers).

| Skill | Use it for |
|---|---|
| `march-debug` | Any misbehaving program, failing test, compiled-vs-interpreted divergence, leak, slow compile or red CI: symptom → first command → how to read it. Covers `scripts/triage.sh`, `--verify-tir`, `march query`, `--bisect-pass`, `--reduce`, `--rc-trace`, the sanitizer and the oracles. |
| `compiler-rc` | Reference-counting bugs: Perceus, borrow inference, drop glue, runtime RC. |
| `compiler-builtin` | Adding a builtin: every table, runtime symbol and test that must agree. |
| `steward` | Driving a PR to green: known flaky checks, reading CI logs, what CI enforces. |
| `march-lang` | The language itself: syntax, builtins, stdlib API, pitfalls. |
| `spec-search` | Full-text search over the language reference, internals and feature designs. |
| `march-test` | Writing `.march` unit and property tests (`Check.all`), and running them here. |
| `march-docs` | `doc` annotations and `march>` doctests; `forge doc`. |
| `forge-search` | Finding March code by name, type or doc text, and every caller of a name. |
| `forge-ask` | Questions about a whole project, answered from the compiler's facts: dead code, who reaches what, why a capability is needed, what an upgrade breaks, affected tests, actor deadlocks, rules to keep. |
| `forge-add` | Adding a dependency to a March project. |
| `pulse`, `narratives`, `archaeology` | Decision-graph modes (see Decision Graph Workflow below). |

Slash commands (`.claude/commands/`): `/build-test` (build and test the compiler, or a forge
project) and the decision-graph commands listed under Decision Graph Workflow.

## Multi-file compilation (MARCH_LIB_PATH)

March accepts exactly ONE input file per invocation. Multi-file projects (apps + library deps) use the `MARCH_LIB_PATH` environment variable to auto-discover all `.march` files in dependency directories.

```bash
cd /Users/80197052/code/march
MARCH_LIB_PATH=/path/to/dep1/lib:/path/to/dep2/src \
  ./_build/default/bin/main.exe --compile -o output_binary entry.march
```

March walks ALL `.march` files in each `MARCH_LIB_PATH` directory recursively and loads their modules automatically. The entry file is the single `.march` file passed on the command line.

**CAS cache:** Compiled binaries are content-hash cached in `<project>/.march/cas/artifacts-v2/` (**not** `artifacts/`; that is the inert v1 pointer store; deleting only it clears no artifacts). The cache key includes digests of the compiler executable and the runtime C sources (`runtime/*.c`, `runtime/*.h`) **of the runtime directory the compiler actually compiles**; the driver resolves it once (exe-relative first, `MARCH_RUNTIME_DIR` overrides) and registers it with the CAS, so editing the runtime or rebuilding the compiler invalidates it automatically. Note that "the runtime the compiler compiles" is the *staged* one, `_build/default/runtime`, which a targeted `dune build bin/main.exe` does **not** refresh: after editing `runtime/*.c`, build a target that restages it (e.g. `dune build --root .` or any rule with a `runtime` dep) or the edit is simply not in the build at all. If a cache looks wrong anyway, clear it with:

```bash
rm -rf /Users/80197052/code/march/.march/cas/artifacts-v2/ ~/.march/cas/artifacts-v2/
```

Every build also writes its entry through to the global store `~/.march/cas/artifacts-v2/`, and a
project-local miss is served from there, so clearing only the project's tree does **not** force a
rebuild (a private `HOME`, as the oracles and `scripts/triage.sh` use, isolates both).

**Object store.** A split dev build (see `MARCH_UNITS`) also keeps each unit's compiled object in
`~/.march/cas/objects-v1/` (`lib/cas/object_store.ml`), keyed on the unit's exact IR text, the
compiler, the C compiler, the target, the build mode and the unit compile flags. A rebuild links
the stored object of every unit whose key it finds and runs `clang -c` on the rest;
`MARCH_ECHO_CC=1` prints `MARCH_OBJ_HIT: unit K of N <key>` for the first kind and the clang
command for the second, and `--timings` shows `object-store(<hits>/<units>)`. If a dev build
misbehaves and the same build with `MARCH_NO_OBJECT_STORE=1` (compile every unit) does not, the
store served a wrong object: keep `~/.march/cas/objects-v1/`, and run the build once more with
`MARCH_OBJECT_STORE_VERIFY=1`, which compiles every unit anyway and fails (exit 1, naming the
unit and keeping both objects) when a stored object is not byte-identical to the fresh one.
`rm -rf ~/.march/cas/objects-v1/` or `forge clean --cas` empties it. It trims itself to
`MARCH_OBJECT_STORE_MAX_MB` (default 2048), least recently used first.

**Units left out of emission.** The store also keeps, per unit, a record under a key computed
*before* the unit's IR is emitted (`lib/cas/unit_key.ml`: the unit's own functions, the program
without function bodies, the emitter's fact tables and the process state it reads). A rebuild
that finds a unit's record and object does not emit the unit at all: `--timings` shows
`emit-skip(<left out>/<units>)`, `MARCH_ECHO_CC=1` prints `MARCH_EMIT_SKIP: unit K of N`, and
the unit has no `<file>.u<k>.ll`. `MARCH_NO_EMIT_SKIP=1` emits every unit (the store then
matches IR texts, as before); try it when a dev build misbehaves and `MARCH_NO_OBJECT_STORE=1`
fixes it. `MARCH_OBJECT_STORE_VERIFY=1` also emits every unit a record was found for and fails
the build when the record names another text than emission gives. **When you add module-level
state the emitter reads, or call from an `llvm_*.ml` file into another pass's module,
`scripts/check-emit-state.sh` (CI: doc-lint) fails until the state is hashed in
`Unit_key.process_parts`, traced (`Emit_trace`), or listed with a reason in
`scripts/emit-state.list`.** A new field of `Llvm_ctx.ctx` or `Llvm_prepass.t` does not compile
until `Unit_key` classifies it.

**Typecheck layer.** A program with dependencies (a `MARCH_LIB_PATH` directory outside the project's
own directory) has its dependency modules typechecked once: the state that check ends in is kept in
`~/.march/cas/tclayers-v1/` and the next builds typecheck only the project's modules
(`specs/features/typecheck-layer.md`; `bin/stage_typecheck.ml`, `Typecheck.check_module_core ?layer`).
The second build with the same dependencies makes the layer and the third uses it.
`MARCH_TYPECHECK_LAYERS_DEBUG=1` prints `[tclayer] hit <key>`, `built <key>` or `off: <why>` per
typecheck. If a build misbehaves and the same build with `MARCH_TYPECHECK_LAYERS=0` does not, run
it once with `MARCH_TYPECHECK_LAYERS=verify`: it runs the whole-program typecheck too and exits 3,
naming the lines that differ, when the layered one disagrees. A new module-level `ref` or `Hashtbl`
in `lib/typecheck/` must be classified in `test/test_typecheck_layer.ml` (layer state, key input,
or neither), or the `typecheck-layer` group of the `compiler` suite fails.
`rm -rf ~/.march/cas/tclayers-v1/` or `forge clean --cas` empties the store.

**Module store (opt-in).** `MARCH_TYPECHECK_MODULES=1` also keeps the typecheck result of each of the
project's own modules, in `~/.march/cas/tcmodules-v1/`, and checks again only the modules an edit can
reach (`specs/features/typecheck-module-store.md`; `Typecheck.check_decls_stored`). A reused module
leaves the checker in the same state as a checked one, type-variable numbers included.
`MARCH_TYPECHECK_MODULES_DEBUG=1` prints `[tcmodule] reused M`, `checked M: <why>` or
`not stored M: <why>`; `=verify` also checks everything in a second process and exits 3 if anything
differs. **When the typechecker starts to read something another module left behind, put it in
`module_interface` or `module_global`** (and an edit that shows it in `needed`,
`test/test_typecheck_modules.ml`): a read that is in neither is a stale result.

**Proofs beside code generation.** On 4 or more CPUs a `--compile` forks after inference: the child
proves and prints the front end's diagnostics, the parent lowers and emits, and they join before the
link (`bin/proof_overlap.ml`, `specs/features/proof-overlap.md`; `march check` does the same with its
capability check). `MARCH_PROOF_OVERLAP=0` turns it off; `--timings` proves first unless it is `1`.
**When you write a file a user or a later build can see, or read a proof result after inference, in
`compile` or `Stage_backend`:** call `Proof_overlap.join ()` before the write, or add the reader's
switch to `refine_skip_stdlib_bodies`. The parent's tables of proof results are empty.

**Example (test_conduit_app):**
```bash
cd /Users/80197052/code/march && \
  MARCH_LIB_PATH=/Users/80197052/code/conduit/lib:/Users/80197052/code/test_conduit_app/src \
  ./_build/default/bin/main.exe --compile \
  -o /Users/80197052/code/test_conduit_app/bin/test_conduit_app \
  /Users/80197052/code/test_conduit_app/src/test_conduit_app.march
```

## Searching the codebase

**Use `forge search` to find modules, functions, types, and other code constructs.** This is the primary way to discover what exists in the codebase.

```
forge search "function_name"    # search for a function
forge search "ModuleName"       # search for a module
forge search "type_name"        # search for a type
forge search --callers NAME     # reverse-reference: find every resolved call/ctor/type-use of NAME
```

Always use `forge search` before grepping or manually reading files when looking for modules, functions, or types in March code. Use `--callers` before grepping when checking whether a declaration is still used anywhere.

**For a question about a whole March project, ask `forge` before you read its source.** These
commands answer from the typechecker's facts, so they see functions passed as values, impl
methods and calls through dependencies, which reading and grep miss. The `forge-ask` skill has
rule recipes and how to read the answers.

```
forge outdated                            # newer releases, and whose requirement holds each one back
forge impact PKG [--to V | --path DIR]    # what another version of a dependency would break or change
forge facts --why-cap IO.Network          # which code needs a capability, and how main reaches it
forge facts --rules FILE GOAL             # your own Datalog question: dead code, who reaches F
forge facts --actors                      # actors that may wait for each other for good
forge test --affected --explain           # only the tests a change can reach
forge audit --narrow                      # the least authority each dependency can work with
```

`march facts FILE` gives the same facts for one file without a `forge.toml`.

## Project layout

```
bin/main.ml                 compiler entry point (parse→desugar→typecheck→eval)
bin/proof_overlap.ml        the proofs in a forked child beside lowering and emission: held output, join, cancel
bin/stage_backend.ml        the back-end stage of `compile`: LLVM emission, the clang commands, the link
lib/ast/ast.ml              AST types (span, expr, pattern, decl, …)
lib/lexer/lexer.mll         ocamllex lexer
lib/parser/parser.mly       menhir parser
lib/parser/parse.ml         the ONE parse entry point (owns the token filter + parse-error → diagnostic)
lib/desugar/desugar.ml      pipe desugar, multi-head fn → single EMatch clause
                             (+desugar_derive: derive/satisfy expansion + span uniquification)
lib/typecheck/                bidirectional HM type inference: typecheck (inference core),
                             +typecheck_{env,types,builtins,exhaustive,caps,tailcall,unify,early,reorder,modcaps,session}
lib/eval/                     tree-walking interpreter: eval (evaluator),
                             +eval_{types,prim,builtins,runtime,net,session,simd}
lib/tir/                    typed IR: lower (+lower_state/types/match/decls/expr/actor/tests), mono, defun,
                             perceus (+perceus_core/liveness/elide/fbip/scrut), borrow, fusion,
                             provenance (fn_name -> origin side table; --debug-info / !march.provenance),
                             llvm_emit (+llvm_ctx/builtins/eq/data/case/calls/tco/toplevel/repl,
                             the program emitter llvm_{prepass,unit,shared} that emit_module composes
                             (llvm_units: the MARCH_UNITS split into several LLVM modules),
                             and the per-arm bodies in llvm_emit_{arith,alloc,call,data,html,task,tcoarm,simd,nmap}),
                             builtin_name (closed variant for builtin dispatch),
                             tir_names (cross-pass name contracts), kind (per-type table: needs_rc_of/borrowable_of, repr)
lib/refinecheck/            refinement/contract checking (SMT): refine_check (orchestrator),
                             +refine_{encode,scope,resolve,call,post} — the pipeline in
                             dependency order, each including the one before it; plus
                             division_safety, precond/postcond/return/cap_infer, obligation
lib/jit/                    REPL JIT compiler
lib/dlcheck/dl_check.ml     the compile-time check of a `~dl"..."` Datalog rule literal (syntax, widths, safety,
                             stratification, then the `derive Relation` types in scope); repeats the static stage of
                             stdlib/datalog.march, and test/test_dl_check.ml holds the two verdicts equal
lib/errors/errors.ml        diagnostic type (Error/Warning/Hint + span)
lib/wire/                   the AST wire format: how a tree (or a parse diagnostic) built by the March frontend reaches the compiler.
                             ast_wire.ml (writer + reader) and selfhost/ast_wire.march (writer) are GENERATED from lib/ast/ast.ml by
                             gen/gen_wire.ml: after changing ast.ml run `dune build @selfhost/gen/wire --auto-promote`
lib/search/search.ml        Hoogle-style type/name search engine
stdlib/datalog.march        Datalog engine (stratified negation, lattice columns, semi-naive, add/retract, demand,
                             provenance), a March module; client: forge/march/depgraph.march. Held to a recorded
                             transcript by forge/test/test_datalog_golden.ml (forge/test/datalog/, with theory.march:
                             its laws as lemmas about a model). There is no OCaml Datalog
lsp/lib/                    LSP analysis: analysis (+.mli) + analysis_{types,util},
                             code_actions_{ast,diag} (the two code-action engines)
lsp/test/                   test_lsp (Alcotest registration only) + the test bodies in
                             test_lsp_{harness,analysis,actions,perf,features,refactor,html,depot}
stdlib/                     150 March stdlib modules (list, map, enum, sort, crypto, http, json, distributed-OTP, …)
runtime/                    C runtime (GC, scheduler, HTTP, TLS, WASM)
forge/                      build tool (new, build, run, test, deps, search, publish subcommands)
forge/march/                the parts of forge already written in March: the forge.toml reader, the project loader, a build's library path and grants (build_paths.march),
                             and the commands `tree`, `why`, `licenses`, `clean`, `version`, `init`, `new`, `format`, `lint` (lint.march, with the rules in lint_rules.march; it asks `march lint-types`, lib/lint/lint.ml, and is held equal by test_lint_march.ml), `compile`, `toolchain`, `upgrade`, the archive commands (`install`, `uninstall`, `archives`, `update`, `verify`), `fix`, `query`, `outdated`, `deps`, `add`, `topology check`, `export` and `gen`, the plan of a topology app's `run` (topology_run.march), `release build`, `phases`, `cap inspect` and `cap run` (over `march cap-binary`), the plan of `deploy --plan` over ssh (deploy_plan.march, held equal by test_deploy_plan.ml), `observe REQUEST`, signed or not, `top`, `status` and `diagnose` (cmd_observe.march, held equal by test_observe_march.ml), `hot-reload keygen`, `show-pubkey`, `use-key` and `init` (cmd_hot_reload.march, held equal by test_hot_reload_march.ml), `cluster keygen`, `cert` and `revoke` (cmd_cluster.march, held equal by test_cluster_march.ml), `audit` (audit.march; it asks `march caps --declared` and `--grant-diff`, lib/caps/declared_caps.ml, and is held equal by test_audit_march.ml), and `check`, `build`, `test`, `interactive`, `bench` and the interpreted `run` (each after a first part that stays in OCaml: the search for zig, what kind of run it is) as a program (forge.march, built to forge/bin/forge-march,
                             which forge runs for those commands: forge/lib/march_program.ml). Each is held equal to its
                             OCaml module by forge/test/test_forge_march.ml. `forge audit --narrow` (narrow.march over `march caps --reach`; test_audit_narrow.ml) `forge audit --paths` (paths.march over `forge facts`; test_audit_paths.ml) `forge impact` (impact.march over `march facts --api --diagnostics`: lib/driver/api_facts.ml; test_impact.ml), the report of `forge outdated` (outdated.march; test_outdated.ml) and `forge audit --why` are answered there too (Datalog rules in
                             capgraph.march; test_audit_why.ml is its reference), and so are the rules of `forge facts`
                             (`march facts`: lib/typecheck/typecheck_facts.ml; cmd_facts.march; test_facts.ml), and the choice behind `forge test --affected`
                             (`--test-facts`: lib/driver/test_facts.ml; affected.march; test_affected.ml). forge/march/README.md says how a module moves
lsp/                        LSP server (diagnostics, hover, goto-def, completions, code actions)
selfhost/                   the compiler frontend written in March: the lexer (lexer.march, token.march),
                             the token filter (filter.march), the AST types (ast.march), the AST-to-JSON writer (ast_json.march), the parser (parser.march)
                             and its diagnostics (parse.march, over menhir's automaton in the generated parser_tables.march:
                             after a grammar change run `dune build @selfhost/gen/tables --auto-promote`).
                             The compiler runs it only when MARCH_FRONTEND names the built program (frontend.march,
                             selfhost/bin/march-frontend; the seam is lib/parser/selfhost_frontend.ml); the default is the OCaml frontend.
                             Also here, on the parser: the formatter (format.march, a port of lib/format; `forge format` runs it) and the
                             diagnostic renderer (render.march). Generated beside them: ast_shape.march, ast_spans.march (gen_wire, as above)
                             and codes.march (after a change to lib/errors/code.ml or specs/lang/errors/: `dune build @selfhost/gen/codes --auto-promote`).
                             Each piece is held equal to its OCaml module by selfhost/test/test_selfhost.ml. selfhost/README.md says how a piece moves
test/                       alcotest suites — run_{compiler,eval,codegen,stdlib}.ml drivers over test_*.ml
specs/                      design specs, progress tracking, feature plans
```

## Surface syntax notes

See [specs/lang/surface-syntax.md](specs/lang/surface-syntax.md) for a complete quick-reference of all March syntax.

- Module: `mod Name do ... end` (not `module`)
- Type variants: `type Foo = A | B(Int)`, with no leading `|`
- Conditionals: `if cond do ... else ... end`; `else` is MANDATORY (omitting it: "March `if` expressions always need an `else` branch"); `then` is rejected ("I don't recognize `then` here — March uses do/end blocks instead.")
- **`else if` chains need one `end` per `if`, not one for the chain.** A two-branch
  chain ends `end end`, a three-branch chain `end end end`. There is no
  `elif`/`elsif`, and `else if` is truly a nested `if` in the else position:
  ```march
  if a do 1 else if b do 2 else 3 end end          -- two ifs, two ends
  ```
  Getting this wrong gives a confusing "I got stuck here" pointing at the NEXT
  declaration, not at the `if`; the parser only notices when it runs out of
  input. See `stdlib/uri.march:62` (`else -1 end end end`) for a real one.
- Block lets: `let x = expr` with no `in`; subsequent block exprs see the binding
- Result propagation: `let? p = e` binds the `Ok` payload and returns `Err(e)` immediately; RHS must be `Result`; cannot be the last expr in a block
- No `;`: use newlines to separate block expressions
- Match arms use `block_body`; multi-expression arms with `let` bindings are supported:
  ```march
  match x do
    Some(v) ->
      let y = v + 1
      let z = y * 2
      z
    None -> 0
  end
  ```
  The token filter uses lookahead to distinguish arm boundaries from block continuations. A `do...end` wrapper also works: `Some(v) -> do ... end`

### Lambda syntax (critical, a common source of bugs)

Lambdas use `fn ... -> body` (arrow form only, NO `do...end` block form).
The body is a single expression, OR zero or more `let` bindings followed by a
final expression, identical to match arm block bodies:

```march
fn x -> x + 1                     -- single param, single expr
fn _ -> 42                        -- wildcard param
fn (a, b) -> a + b                -- multiple params (parenthesized)
fn () -> some_function()          -- zero-arg (explicit form)
fn -> some_function()             -- zero-arg (short form, identical)

-- Multi-expression bodies with let bindings:
fn x ->
  let y = x + 1
  let z = y * 2
  z

fn ->
  let result = compute()
  result + 1
```

**Common mistakes:**
- `fn _ -> expr` when you want zero-arg: WRONG. `_` is a 1-arg lambda; calling it with 0 args gives "arity mismatch: expected 1 args, got 0"
- `task_spawn(fn -> f())`: WRONG if `task_spawn` passes 1 arg to the callback. Use `fn _ -> f()` (1-arg discard).

### Visibility

- `fn name(...)`: public (default)
- `pfn name(...)`: private (module-internal)
- `type Foo = ...`: public type (no `pub` keyword needed)

## Pipeline

1. Parse (`March_parser.Parse.module_`: lexer → token filter → menhir, syntax errors returned as diagnostics)
2. Desugar (`March_desugar.Desugar.desugar_module`)
3. Typecheck (`March_typecheck.Typecheck.check_module`): prints diagnostics, exits 1 on errors
4. Eval (`March_eval.Eval.run_module`): calls `main()` if present

<!-- deciduous:start -->
## Decision Graph Workflow

**THIS IS MANDATORY. Log decisions IN REAL-TIME, not retroactively.**

### Available Slash Commands

| Command | Purpose |
|---------|---------|
| `/decision` | Manage decision graph - add nodes, link edges, sync |
| `/recover` | Recover context from decision graph on session start |
| `/work` | Start a work transaction - creates goal node before implementation |
| `/document` | Generate comprehensive documentation for a file or directory |
| `/build-test` | Build the project and run the test suite |
| `/serve-ui` | Start the decision graph web viewer |
| `/sync-graph` | Export decision graph to GitHub Pages |
| `/decision-graph` | Build a decision graph from commit history |
| `/sync` | Multi-user sync - pull events, rebuild, push |

### Available Skills

| Skill | Purpose |
|-------|---------|
| `/pulse` | Map current design as decisions (Now mode) |
| `/narratives` | Understand how the system evolved (History mode) |
| `/archaeology` | Transform narratives into queryable graph |

### The Node Flow Rule - CRITICAL

The canonical flow through the decision graph is:

```
goal -> options -> decision -> actions -> outcomes
```

- **Goals** lead to **options** (possible approaches to explore)
- **Options** lead to a **decision** (choosing which option to pursue)
- **Decisions** lead to **actions** (implementing the chosen approach)
- **Actions** lead to **outcomes** (results of the implementation)
- **Observations** attach anywhere relevant
- Goals do NOT lead directly to decisions -- there must be options first
- Options do NOT come after decisions -- options come BEFORE decisions
- Decision nodes should only be created when an option is actually chosen, not prematurely

### The Core Rule

```
BEFORE you do something -> Log what you're ABOUT to do
AFTER it succeeds/fails -> Log the outcome
CONNECT immediately -> Link every node to its parent
AUDIT regularly -> Check for missing connections
```

### Behavioral Triggers - MUST LOG WHEN:

| Trigger | Log Type | Example |
|---------|----------|---------|
| User asks for a new feature | `goal` **with -p** | "Add dark mode" |
| Exploring possible approaches | `option` | "Use Redux for state" |
| Choosing between approaches | `decision` | "Choose state management" |
| About to write/edit code | `action` | "Implementing Redux store" |
| Something worked or failed | `outcome` | "Redux integration successful" |
| Notice something interesting | `observation` | "Existing code uses hooks" |

### Document Attachments

Attach files (images, PDFs, diagrams, specs, screenshots) to decision graph nodes for rich context.

```bash
# Attach a file to a node
deciduous doc attach <node_id> <file_path>
deciduous doc attach <node_id> <file_path> -d "Architecture diagram"
deciduous doc attach <node_id> <file_path> --ai-describe

# List documents
deciduous doc list              # All documents
deciduous doc list <node_id>    # Documents for a specific node

# Manage documents
deciduous doc show <doc_id>     # Show document details
deciduous doc describe <doc_id> "Updated description"
deciduous doc describe <doc_id> --ai   # AI-generate description
deciduous doc open <doc_id>     # Open in default application
deciduous doc detach <doc_id>   # Soft-delete (recoverable)
deciduous doc gc                # Remove orphaned files from disk
```

**When to suggest document attachment:**

| Situation | Action |
|-----------|--------|
| User shares an image or screenshot | Ask: "Want me to attach this to the current goal/action node?" |
| User references an external document | Ask: "Should I attach a copy to the decision graph?" |
| Architecture diagram is discussed | Suggest attaching it to the relevant goal node |
| Files not in the project are dropped in | Attach to the most relevant active node |

**Do NOT aggressively prompt for documents.** Only suggest when files are directly relevant to a decision node. Files are stored in `.deciduous/documents/` with content-hash naming for deduplication.

### CRITICAL: Capture VERBATIM User Prompts

**Prompts must be the EXACT user message, not a summary.** When a user request triggers new work, capture their full message word-for-word.

**BAD - summaries are useless for context recovery:**
```bash
# DON'T DO THIS - this is a summary, not a prompt
deciduous add goal "Add auth" -p "User asked: add login to the app"
```

**GOOD - verbatim prompts enable full context recovery:**
```bash
# Use --prompt-stdin for multi-line prompts
deciduous add goal "Add auth" -c 90 --prompt-stdin << 'EOF'
I need to add user authentication to the app. Users should be able to sign up
with email/password, and we need OAuth support for Google and GitHub. The auth
should use JWT tokens with refresh token rotation.
EOF

# Or use the prompt command to update existing nodes
deciduous prompt 42 << 'EOF'
The full verbatim user message goes here...
EOF
```

**When to capture prompts:**
- Root `goal` nodes: YES - the FULL original request
- Major direction changes: YES - when user redirects the work
- Routine downstream nodes: NO - they inherit context via edges

**Updating prompts on existing nodes:**
```bash
deciduous prompt <node_id> "full verbatim prompt here"
cat prompt.txt | deciduous prompt <node_id>  # Multi-line from stdin
```

Prompts are viewable in the web viewer.

### CRITICAL: Maintain Connections

**The graph's value is in its CONNECTIONS, not just nodes.**

| When you create... | IMMEDIATELY link to... |
|-------------------|------------------------|
| `outcome` | The action that produced it |
| `action` | The decision that spawned it |
| `decision` | The option(s) it chose between |
| `option` | Its parent goal |
| `observation` | Related goal/action |
| `revisit` | The decision/outcome being reconsidered |

**Root `goal` nodes are the ONLY valid orphans.**

### Quick Commands

```bash
deciduous add goal "Title" -c 90 -p "User's original request"
deciduous add action "Title" -c 85
deciduous link FROM TO -r "reason"  # DO THIS IMMEDIATELY!
deciduous serve   # View live (auto-refreshes every 30s)
deciduous sync    # Export for static hosting

# Metadata flags
# -c, --confidence 0-100   Confidence level
# -p, --prompt "..."       Store the user prompt (use when semantically meaningful)
# -f, --files "a.rs,b.rs"  Associate files
# -b, --branch <name>      Git branch (auto-detected)
# --commit <hash|HEAD>     Link to git commit (use HEAD for current commit)
# --date "YYYY-MM-DD"      Backdate node (for archaeology)

# Branch filtering
deciduous nodes --branch main
deciduous nodes -b feature-auth
```

### CRITICAL: Link Commits to Actions/Outcomes

**After every git commit, link it to the decision graph!**

```bash
git commit -m "feat: add auth"
deciduous add action "Implemented auth" -c 90 --commit HEAD
deciduous link <goal_id> <action_id> -r "Implementation"
```

The `--commit HEAD` flag captures the commit hash and links it to the node. The web viewer will show commit messages, authors, and dates.

### Git History & Deployment

```bash
# Export graph AND git history for web viewer
deciduous sync

# This creates:
# - docs/graph-data.json (decision graph)
# - docs/git-history.json (commit info for linked nodes)
```

To deploy to GitHub Pages:
1. `deciduous sync` to export
2. Push to GitHub
3. Settings > Pages > Deploy from branch > /docs folder

Your graph will be live at `https://<user>.github.io/<repo>/`

### Branch-Based Grouping

Nodes are auto-tagged with the current git branch. Configure in `.deciduous/config.toml`:
```toml
[branch]
main_branches = ["main", "master"]
auto_detect = true
```

### Audit Checklist (Before Every Sync)

1. Does every **outcome** link back to what caused it?
2. Does every **action** link to why you did it?
3. Any **dangling outcomes** without parents?

### Git Staging Rules - CRITICAL

**NEVER use broad git add commands that stage everything:**
- ❌ `git add -A` - stages ALL changes including untracked files
- ❌ `git add .` - stages everything in current directory
- ❌ `git add -a` or `git commit -am` - auto-stages all tracked changes
- ❌ `git add *` - glob patterns can catch unintended files

**ALWAYS stage files explicitly by name:**
- ✅ `git add src/main.rs src/lib.rs`
- ✅ `git add Cargo.toml Cargo.lock`
- ✅ `git add .claude/commands/decision.md`

**Why this matters:**
- Prevents accidentally committing sensitive files (.env, credentials)
- Prevents committing large binaries or build artifacts
- Forces you to review exactly what you're committing
- Catches unintended changes before they enter git history

### Session Start Checklist

```bash
deciduous check-update    # Update needed? Run 'deciduous update' if yes
deciduous nodes           # What decisions exist?
deciduous edges           # How are they connected? Any gaps?
deciduous doc list        # Any attached documents to review?
git status                # Current state
```

### Multi-User Sync

Sync decisions with teammates via event logs:

```bash
# Check sync status
deciduous events status

# Apply teammate events (after git pull)
deciduous events rebuild

# Compact old events periodically
deciduous events checkpoint --clear-events
```

Events auto-emit on add/link/status commands. Git merges event files automatically.
<!-- deciduous:end -->

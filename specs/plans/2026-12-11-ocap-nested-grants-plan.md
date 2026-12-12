# Nested dependency grants: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A grant written in dependency A's own `forge.toml` for A's dependency B limits B's code
when A calls it, in the root project's build, and is a build error when broken.

**Architecture:** forge writes a new kind of line to the grants file naming both packages by
their installed roots. The compiler loads these as *edges* (A → B). The type checker proves each
edge or reports `dep_grant_exceeded` at A's manifest line. A new TIR pass, `Auth_rt.edges`,
rewrites calls and value uses written in A's code of B's functions to per-edge wrappers that
enter the edge's grant. The interpreter does the same at run time from the call's span.
`--jit`, the REPL and JS share the TIR pass.

**Tech Stack:** OCaml 5.5.1 (compiler, forge), March stdlib `Authority`, C runtime unchanged.

**Spec:** `specs/2026-12-10-ocap-nested-grants-design.md`. The decision there: a broken nested
grant is a build error.

## Global Constraints

- A grant only ever narrows: a call from A into B runs under the authority in force ∩ A's grant
  for B, and also under the app's grant for B if there is one (two layers).
- A's grant for B applies to calls *written in A* (lambdas count as their containing function),
  and to B function values *taken in A*. Not to the app's calls into B, not to A → C → B, not to
  a B value the app passes to A.
- Calls through an interface method get no run-time edge frame, in every mode; only the
  compile-time check covers them.
- Packages are identified by their installed library root (real path), never by name.
- A build with no nested lines produces byte-identical output (`scripts/ir-oracle.sh` green
  against the merge-base) and the same cache keys.
- Existing grants files (only four-field lines) parse and behave exactly as today.
- Broken nested grant: error `dep_grant_exceeded`, primary span at A's `forge.toml` line.
- Docs: edit `specs/lang/`, regenerate `docs/` with `scripts/gen-lang-docs.py`; CHANGELOG
  bullet under `[Unreleased]`; move `specs/todos/2026-11-22-ocap-nested-manifest-grants.md` to
  `specs/progress/` in the last task.
- Run suites with `scripts/run-tests.sh`; build with `dune build --root .` plus targets.

## Review Focus

1. The app and A depend on two *different installs* of a package both named `b`: A's grant must
   bind only the install A resolves, and the app's direct calls to its own `b` stay unlimited.
2. A lambda written in A that calls `B.f`, returned to the app and called there, must still run
   under A's grant (Task 4 test `test_edge_lambda_escapes`).
3. App grants B `IO.FileRead` and A grants B `IO.Console`: a call from A to a B function needing
   `IO.FileRead` is refused, and the refusal names A's grant, not the app's.
4. A nested line whose granting package is installed but not on `MARCH_LIB_PATH`, or whose
   callee is not installed: a forge error naming A's manifest line, never a silent skip.
5. Recursion and re-entry: B calling a function A passed to it keeps A's own authority (no edge
   frame), and B calling itself does not re-enter the edge frame on every call.

---

### Task 1: Grants file: edge lines

**Files:**
- Modify: `lib/caps/dep_grants.ml`, `lib/caps/dep_grants.mli`
- Test: `test/test_dep_grants.ml` (new unit tests near the existing parser tests)

**Interfaces:**
- Produces:
  - `type edge = { e_index : int; e_granter : string; e_granter_root : string; e_pkg : string;
    e_root : string; e_manifest : string; e_line : int; e_text : string;
    e_entries : (Ast.name list * string option) list; e_scoped : bool }`
  - `val edges : unit -> edge list` (active edges, `e_index` = position, from 0)
  - `val owner_of_file : string -> string option`: the library root (real path) of the
    package, granted or named by any edge, that contains the file; same spelled/real-path
    agreement rule as `package_of_file`, conflicts recorded the same way.
  - `val edge_of : granter_root:string -> callee_root:string -> edge option`
  - `val edge_proven : (int * string, unit) Hashtbl.t` (edge index, checker key), reset by
    `set_active`.
  - `parse_file` returns `(grant list * edge list, string * int option) result`; `load` and
    `set_active` take and store both. Every caller is updated.

Line format (tab-separated, six fields; four-field lines unchanged):
`<B name>\t<B root>\t<A manifest>:<line>\t<scope text>\t<A name>\t<A root>`.

- [ ] Step 1: tests `test_edge_line_parses` (fields, roots realpath'd, `e_index` 0 and 1 for two
  lines), `test_edge_line_errors` (five fields → error naming "six"; A root missing → error;
  same (A root, B root) twice → error "listed more than once"), `test_four_field_unchanged`
  (a file of only today's lines gives `edges () = []` and the same `digest ()` as before this
  change: hard-code the digest computed on `main` for one fixed line).
- [ ] Step 2: run them: `./_build/default/test/test_dep_grants.exe test 'grants file'`; expect
  compile failure / FAIL.
- [ ] Step 3: implement. `digest_of` appends edge lines only when there are edges, so a
  grant-only file's digest is unchanged. `owner_of_file` uses one root list: grant roots ∪
  edge roots (both sides).
- [ ] Step 4: run; PASS. Also `scripts/run-tests.sh -q compiler` stays green.
- [ ] Step 5: commit `feat(grants): load nested grants (edges) from the grants file`.

### Task 2: forge writes edge lines; audit reports them applied

**Files:**
- Modify: `forge/lib/cmd_build.ml` (`dep_grants_text`), `forge/lib/cmd_audit.ml`
  (`dc_nested_grants`, `describe_dep`), `forge/lib/project.ml` if a helper is needed
- Test: `forge/test/test_forge_grants.ml`, `forge/test/test_audit.ml`

**Interfaces:**
- Consumes: the line format from Task 1.
- Produces: `dep_grants_text` emits, for every installed package A in the transitive dep set
  (`collect_transitive_deps`) and every `grant` in A's own `[deps]`, one edge line. B's root is
  resolved as A sees it (`dep_lib_root ~root:<A's dir>`), A's root with `dep_lib_root` from the
  app. The file is written when there is any grant *or* edge line.
- `dc_nested_grants : (string * string list * bool) list` (granter, grant, applied).

- [ ] Step 1: tests. `test_collect_grants_and_nested`: flip "not applied" to "applied (alpha)".
  New `test_build_writes_edge_line`: fixture as in that test; `dep_grants_text` contains
  `beta\t<real beta root>\t<real alpha forge.toml>:6\tIO.Console\talpha\t<real alpha root>`.
  New `test_edge_callee_not_installed`: A grants `gamma` that isn't installed →
  `Grant_error` mentioning `alpha`'s forge.toml line and "not installed".
  New `test_edge_two_installs_same_name`: app's `beta` and alpha's `beta` at different paths →
  the edge line names alpha's `beta` root (Review Focus 1).
- [ ] Step 2: `scripts/run-tests.sh` has no forge suite; run `dune test --root . forge/test`
  (or the built exe under `_build/default/forge/test/`). Expect FAIL.
- [ ] Step 3: implement.
- [ ] Step 4: run; PASS. `test_check_cache_key_hashes_grants` still PASS.
- [ ] Step 5: commit `feat(forge): write nested grants to the grants file`.

### Task 3: Compile-time check per edge

**Files:**
- Modify: `lib/typecheck/typecheck.ml` (`check_dep_grants`, `pkg_of_key`),
  `lib/typecheck/typecheck_caps.ml` (`grant_module_pkgs` fill, ~785)
- Test: `test/test_dep_grants.ml`; fixtures `test/dep_grants/deps/{nest_a,nest_b}`,
  `test/dep_grants/apps/nested_*/main.march`; golden `test/errors/dep_grant_exceeded_5.*`
  (via `scripts/seed-error-corpus.sh` conventions)

**Interfaces:**
- Consumes: `Dep_grants.edges`, `owner_of_file`, `edge_proven`.
- Produces: `edge_proven` filled with (e_index, key) for every B key whose full reach fits the
  edge's grant with nothing unknown (same rule as `proven`). Module → owner root map
  `edge_module_roots` for every module whose file has an `owner_of_file`. The resolver's
  `Side_pkg` is left keyed to granted packages only (no new `dep_module_conflict`).

Roots of edge (A, B): every reference from a key whose owner is A's root to a key whose owner
is B's root, plus dispatch-node impls by `dispatch_head` (as today, against B's impls). Reach
uses `full_reach`. Message: "`<B>` is granted `<text>` by `<A>`, but `<fn>` needs `<cap>`
(`<chain>`)." Primary span: A's manifest line; note "granted at <A manifest>:<line>".

- [ ] Step 1: fixtures: `nest_b` has `Nb.read_it()` (needs `IO.FileRead`) and `Nb.say()`
  (needs `IO.Console`); `nest_a` has `Na.via_read()` calling `Nb.read_it()` and `Na.via_say()`.
  Tests: `test_edge_refuses_a_call` (edge grants `IO.Console`; app calls `Na.via_read` → exit 1,
  `[dep_grant_exceeded]`, "by `nest_a`"); `test_edge_allows_app_call` (app calls
  `Nb.read_it()` directly with the same edge → exit 0); `test_edge_and_app_grant`
  (app grants `nest_b` `IO.FileRead`, edge grants `IO.Console`; `Na.via_read` refused, message
  names `nest_a`: Review Focus 3); `test_edge_dispatch` (A calls an interface method whose B
  impl needs `IO.FileRead` → refused); `test_edge_no_lines_no_check` (same programs, no edge →
  exit 0).
- [ ] Step 2: run; FAIL.
- [ ] Step 3: implement.
- [ ] Step 4: run; PASS. `scripts/run-tests.sh compiler errors captures` green;
  `UPDATE_ERRORS=1` only for the new golden.
- [ ] Step 5: commit `feat(grants): check nested grants at compile time`.

### Task 4: Run time, compiled (also JIT and JS)

**Files:**
- Modify: `lib/tir/lower_state.ml` (`fn_owner_tbl`, `note_fn_owner`), `lib/tir/lower.ml` and
  `lib/tir/lower_decls.ml` (call `note_fn_owner` beside each `note_fn_grant`),
  `lib/tir/auth_rt.ml` (new `edges`; `captures` and `minted_callees` know edge wrappers),
  `lib/tir/tir_names.ml` (`edge_wrapper_name`, `edge_layer_fn`), `bin/main.ml` (~5320),
  `lib/jit/repl_jit.ml` (~606), `lib/driver/js_pipeline.ml` (~57)
- Test: `test/test_dep_grants.ml`

**Interfaces:**
- Produces:
  - `Lower_state.fn_owner_tbl : (string, string * string option) Hashtbl.t`: final TIR fn name →
    (owner root, checker key). Filled only when `Dep_grants.edges () <> []`.
  - `Auth_rt.edges : Tir.tir_module -> Tir.tir_module * bool`, run after `grants`, before
    `captures`, in all three pipelines; `has_frames` ORs its bool.
  - `Tir_names.edge_wrapper_name f i = f ^ "$edge" ^ string_of_int i`;
    `Tir_names.edge_layer_fn i = "$edge" ^ string_of_int i ^ "$grant$auth_layer"`.
  - The layer: `Authority.grant_layer(<B name> ^ " (granted by " ^ <A name> ^ ")", e_text)`.

`edges`: for each fn whose owner is A, walk its body including nested `ELetRec` lambdas;
for `EApp (v, args)` and atom uses of `v` where `v`'s owner is B, an edge (A, B) exists, and
`(e_index, key of v)` is not in `edge_proven`, replace `v` with the wrapper var. One wrapper
per (fn, edge): `frame_around` the call to `v`. Calls of unresolved interface methods are left
alone. `hop_tail_calls` must not hop through an edge wrapper.

- [ ] Step 1: tests (native and `--jit` and `--target js` each, via `build_in`/`run_built`/
  `run_interp ~jit:true`): `test_edge_frame_refuses` (the edge grants `IO.FileRead("/srv")`, a scoped
  grant the checker never proves, and `Nb.read_path(p)` reads a path computed at run time, so
  the build passes: A's call with `/etc/hosts` is refused at run time with a
  `ByGrant("nest_b (granted by nest_a)")` refusal, and the app's direct call with the same path
  reads the file); `test_edge_value_taken_in_a` (A returns `Nb.read_it`
  as a value, app calls it → refused); `test_edge_lambda_escapes` (A returns
  `fn () -> Nb.read_it()`, app calls it → refused: Review Focus 2); `test_edge_app_value_to_a`
  (app passes `Nb.read_it` to `Na.call(f)` → allowed); `test_edge_recursion` (B's recursive fn
  called from A, 10_000 deep → completes: Review Focus 5); `test_no_edges_ir_unchanged`
  (the `--emit-llvm` of an edge-free grants project equals the output without the new pass:
  compare against `Auth_rt.edges` returning `(m, false)` physically, assert `==`).
- [ ] Step 2: run; FAIL.
- [ ] Step 3: implement.
- [ ] Step 4: run; PASS. `scripts/run-tests.sh compiler codegen test_jit captures` green;
  `scripts/oracle-base.sh ir` green.
- [ ] Step 5: commit `feat(grants): enforce nested grants in compiled code`.

### Task 5: Run time, interpreter and REPL

**Files:**
- Modify: `lib/eval/eval.ml` (`grant_frame_of` keyed by (label, text); new
  `edge_frame_for ~caller_file ~callee`; `EApp` callee lookup ~2418; `capture_named_value`
  takes the reading span), REPL fragment handling in `bin/main.ml` if `fn_owner_tbl` must
  persist across fragments
- Test: `test/test_dep_grants.ml`, `test/cap_conformance/nested_grant_*.march`,
  `test/run_cap_conformance.ml` (header)

**Interfaces:**
- Consumes: `Dep_grants.owner_of_file`, `edge_of`, the layer label from Task 4.
- Produces: header `-- NESTED: <A package> <A dir> <B package> <B dir> <scope text>` in the
  conformance runner (A and B must also appear as `-- DEP:` lines, `none` for ungranted); it
  writes the six-field line.
- The callee's package: the definition file of the closure being called (record it when a
  package fn's closure is made, in a physical-identity table, only when `edges () <> []`).
  Interface-method calls: no edge frame.

- [ ] Step 1: tests: run Task 4's five tests in the interpreter (`run_interp`) and REPL
  (`repl_in`). Conformance fixtures `nested_grant_edge.march` (A's call refused, app's call
  runs) and `nested_grant_value.march` (B fn taken in A refused when the app calls it), with
  `.expected` identical across all five modes.
- [ ] Step 2: run; FAIL.
- [ ] Step 3: implement.
- [ ] Step 4: run; PASS. `scripts/run-tests.sh eval compiler` and
  `./_build/default/test/run_cap_conformance.exe -e` green.
- [ ] Step 5: commit `feat(grants): enforce nested grants in the interpreter and REPL`.

### Task 6: Docs, changelog, todo

**Files:**
- Modify: the `specs/lang/` chapter that documents dependency grants (find with
  `grep -rln 'grant = \[' specs/lang`), regenerate with `scripts/gen-lang-docs.py`;
  `CHANGELOG.md` (`### Added`); `git mv specs/todos/2026-11-22-ocap-nested-manifest-grants.md
  specs/progress/`, updated to say what shipped; `docs/errors/dep_grant_exceeded` source page
  in `specs/lang/errors/` gains the nested message.
- [ ] Step 1: write them. Step 2: `scripts/check-docs.sh` → "doc-lint passed". Step 3: commit
  `docs(grants): nested grants`.

Full suite before the PR: `scripts/run-tests.sh` and `scripts/oracle-base.sh ir refine`.

# Object capabilities: seven enforcement holes — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the seven capability holes ranked first on 2026-12-10. In each, authority gets
past a check, or the check refuses correct code:

1. stdlib cluster Vault tables can be opened by name;
2. topology roles are never checked against their grant;
3. the compiled ceiling misses a function passed as a value;
4. a module-level extern value in a granted package skips the guard;
5. the grant check picks an impl from the first argument only;
6. grants in a dependency's own `forge.toml` are ignored;
7. a user function named like a Prelude function shares its capability row.

**Architecture:** The tasks are independent: no task consumes another's output.

- Tasks 1–5 and 7 are each a contained fix in one checker or one pass, pinned by a reject
  (or accept) case that fails today.
- Task 6 is a new mechanism: per-edge grant frames, keyed by the calling package as well as
  the callee's. This plan settles its design and gives coarser tasks. It ships last, as its
  own PR.

**Tech stack:** OCaml 5.5.1 (type checker, TIR, interpreter, forge, driver) and March
(`stdlib/vault.march` and the cluster modules). No C changes are expected.

**Spec:** the seven todos are the spec. Each task names its todo, and the executor reads it first.

| # | Todo (`specs/todos/`) | Task |
|---|---|---|
| 1 | `2026-11-13-reserved-stdlib-vault-names.md` | 3 |
| 2 | `2026-11-05-topology-role-grant-unenforced.md` | 5 |
| 3 | `2026-11-17-ocap-tir-ceiling-misses-function-values.md` | 2 |
| 4 | `2026-11-24-grant-extern-guard-follow-ups.md` (item 1 only) | 4 |
| 5 | `2026-11-23-grant-dispatch-type-first-arg-only.md` | 6 |
| 6 | `2026-11-22-ocap-nested-manifest-grants.md` | 7 |
| 7 | `2026-11-21-cap-row-key-collides-with-prelude-fn.md` | 1 |

Background: `specs/2026-11-10-object-capability-design.md` and
`specs/plans/2026-11-22-ocap-p6-grants-plan.md` (decisions 3, 6, 7 and 14, and Q1).

**PRs.** Four, in this order. Each passes CI before the next is opened.

| PR | Tasks | What it changes |
|---|---|---|
| A | 1, 2, 6 | static-check precision |
| B | 3, 4 | run-time authority |
| C | 5 | topology roles; touches the two-node suite |
| D | 7 | nested grants |

## Global Constraints

- Every task moves its todo with `git mv specs/todos/<file> specs/progress/<file>` in the commit
  that lands the fix. For a todo closed only in part (Task 4 closes item 1 of three), the todo is
  edited to drop the closed item and stays open.
- A user-visible fix adds a bullet under `## [Unreleased]` → `### Fixed` in `CHANGELOG.md`, in the
  same commit.
- Build and test from the worktree only: `dune build --root .` and `scripts/run-tests.sh <suites>`.
  Never use a bare `dune build`.
- Never skip, disable or quarantine a test. A golden file changed on purpose is regenerated with
  its `UPDATE_*=1` switch and the diff reviewed before commit.
- Stage files by name: no `git add -A`, `git add .` or `-am`, and no bare `git stash`. No
  attribution or Co-Authored-By lines.
- A build with no grants and no `--cap-strict` must emit byte-identical IR. Check with
  `scripts/oracle-base.sh ir` after Tasks 2, 4 and 7.
- Error messages say what happened in plain words, as the existing `cap_*` / `dep_grant_*`
  messages do. A new message gets a `test/errors/` case via `scripts/seed-error-corpus.sh`.

## Review Focus

These are failure modes no task's tests exercise. Each line names its owning task, and that
task carries the test.

1. **A user function and a Prelude function of the same name, and the program's output.** With a
   user `fn map` in scope, `println([1, 2])` must still print `[1, 2]`: the Prelude's
   `impl Show(List)` must keep calling the Prelude's `map`. If it doesn't, the bug is in name
   resolution, not capability rows. File it as a new todo rather than fix it here. Owner: Task 1,
   Step 6.
2. **`Config.new_store(name)` forwards a user's name to `Vault.open`.** A user must not reach a
   reserved table through it. The reserved check is on the name, so it must refuse there too.
   Owner: Task 3, test `config_store_reserved_name`.
3. **A role that calls a closure stored in its topology environment.** Task 5 treats the
   environment as carrying no authority. Such a role is still bounded by its module's `needs`
   and the pool's derived capabilities, but not by its own `role ... needs` line. This is
   deliberate, and the plan records it. Owner: Task 5, test
   `topology_env_closure_not_charged_to_role`, which pins today's behaviour.
4. **A method used as a value** (`List.map(xs, peek)`), where `peek` is a granted package's
   interface method. Owner: Task 6, test `method_as_value_counts_package_impl`.
5. **A function value of B created inside A and called from the app** (nested grants). It runs
   under A's grant for B. Owner: Task 7, fixture `grant_nested_value.march`.

---

### Task 1: Key the Prelude's capability rows apart from the user's functions (item 7)

**Files:**
- Modify: `lib/typecheck/typecheck_caps.ml`. Change `cap_qname` in `check_module_needs`
  (~764–773) and `record_body_caps` (~1108–1113).
- Modify: `lib/caps/cap_rows.ml`. Change `resolve_ref` (~249–253).
- Modify: `lib/driver/cap_static.ml`. In `cap_attribution` (~445–465), exclude user
  entry-level names from `transparent_fns`, as `host_scope_findings` (~307–363) already does.
- Test: `test/test_compiler.ml`, alongside `name_scope_check` (~4297), which runs the real
  compiler with the Prelude.
- Test: `test/test_cap_ceiling.ml`.

**Interfaces:**
- Produces: a Prelude function's row key is `Prelude.<name>`. `Cap_rows.resolve_ref` tries
  `<owner prefix>.<r>`, then `<r>`, then `Prelude.<r>`.

**Why.** `bin/toolchain.ml` unwraps the Prelude's `DMod` into the entry module, so a user
entry-level `fn map` and the Prelude's `map` both key to `"map"`. The three recorders then union
them, and `stdlib_fns["map"]` makes the user's `map` transparent to the `--cap-strict` ceiling.
The second resolver fallback keeps a user's own `map` winning over the Prelude's. The third keeps
bare Prelude calls from user code resolving.

- [ ] **Step 1: Write the failing tests.** Run them through the real compiler with the Prelude.
  The in-process `scope_typecheck` and `test_cap_fn_bounds` helpers load no Prelude and cannot
  reproduce this.
  - `prelude_name_restrict_accepts`. Source:
    `fn map() : String needs IO.FileRead do ...File.read... end` at top level, plus
    `fn main() needs IO.Console, IO.FileRead do restrict IO.Console do println("x") end end`.
    Assert exit 0 and no `cap_restrict`. Today it fails with ``println` needs `IO.FileRead``.
  - `prelude_name_fn_bound_accepts`. The same user `map`, plus
    `fn say() : () needs IO.Console do println("x") end`. Assert exit 0 and no `cap_bound`.
  - `prelude_name_ceiling_still_holds` (in `test_cap_ceiling.ml`). The source has a module with
    no `needs` and a user `fn map() do println("x") end`. Assert both of these reject:
    `rejects_at_typecheck ~expect:"cap_needs"` (the `--check` path) and `rejects` (the
    `--compile` path).
- [ ] **Step 2: Run them.** `scripts/run-tests.sh compiler` and the ceiling cases. Expected: the
  first two FAIL with the messages above. The third may already pass on `--check` (the todo saw
  that) but must be confirmed on `--compile`.
- [ ] **Step 3: Implement.**
  - When a `DFn`'s span is in `stdlib/prelude.march`, `cap_qname` uses prefix `Prelude`.
    Apply the same to its arity-mangled base alias (~1980–1985).
  - `record_body_caps` then files `Prelude.map` in `stdlib_fns`.
  - `resolve_ref` gains the `Prelude.<r>` fallback.
  - `ref_prefix` of a `Prelude.f` owner is `Prelude`.
  - Grep the consumers listed for `Cap_rows`/`stdlib_fns`: typecheck.ml `check_restrict_reach`
    ~10535, `check_fn_bounds` ~10603, `cap_reach_chain` ~10484, `check_dep_grants` ~11441/11511,
    `check_role_grants` ~12213; typecheck_modcaps.ml ~400; capture.ml ~577/2151/2405. Look for
    any literal bare Prelude name (`"println"`, `"show"`, …) used as a key, and route each
    through `resolve_ref`.
- [ ] **Step 4: Run the tests.** `scripts/run-tests.sh compiler errors refinecheck`, then the
  `test_cap_ceiling` and `test_cap_mode_parity` suites. Expected: PASS, with
  `test/errors/cap_*` unchanged. Any golden diff is a regression to explain, not to regenerate.
- [ ] **Step 5: Check the IR.** Run `MARCH_DUMP_CAP_ROWS=1` on the Step 1 program and confirm two
  rows, `map` and `Prelude.map`. Then `scripts/oracle-base.sh ir`. Expected: green.
- [ ] **Step 6: Review Focus 1.** Compile and run `fn map() ...` plus `println(show([1, 2]))`,
  interpreted and compiled. Expected: `[1, 2]`. If not, file
  `specs/todos/2026-12-10-user-fn-shadows-prelude-in-impl.md` and leave it.
- [ ] **Step 7: Commit.**
  - Stage: the three source files, the two test files, the `git mv` of the todo, and
    CHANGELOG.md.
  - Message: `fix(caps): key Prelude capability rows apart from same-named user functions`.

### Task 2: Charge a function passed as a value in the compiled ceiling (item 3)

**Files:**
- Modify: `lib/tir/cap_attrib.ml`, in `walk` (70) and `add_atoms` (73–80).
- Test: `test/test_cap_ceiling.ml`.

**Interfaces:** none shared.

**Correction to the todo.** The todo says to add `ADefRef`, but nothing produces `ADefRef`
before LLVM emission. A top-level function used as a value is an `AVar` whose `v_name`
`is_defined`, and `atom_cap` returns `None` for it.

- [ ] **Step 1: Write the failing test.** Add `test_stdlib_fn_value_charged` to
  `test_cap_ceiling.ml`, using the todo's `CeilValue` program verbatim:
  `rejects_naming ~expect:"Module `Inner` uses `IO.FileRead` but does not declare `needs IO.FileRead`"`.
  Register it in `tests` as `Slow`.
- [ ] **Step 2: Run it.** Expected: FAIL (the build succeeds).
- [ ] **Step 3: Implement.** In `add_atoms`, return the callee set as well as the caps.
  - For `AVar v`, add `v.v_name` to `callees` when `is_defined v.v_name` and it is not in
    `bound`.
  - For `ADefRef d`, add `d.did_name` the same way.
  - Keep `atom_cap` as it is.
  - If the Step 1 program shows an `EAlloc` closure wrapper instead of a bare atom
    (`MARCH_DUMP_TXT=tir-lower`), add the wrapper's target name the same way in the `EAlloc`
    arm.
- [ ] **Step 4: Run the tests.** The whole `test_cap_ceiling` suite, then
  `scripts/run-tests.sh codegen`. Expected: PASS. A new ceiling violation in an existing case is
  a real over-approximation. Report each one in the ledger with a ruling; do not loosen the
  rule.
- [ ] **Step 5: Commit.** `fix(cap-ceiling): charge a function passed as a value to the module that passes it`,
  with the todo moved and a CHANGELOG bullet.

### Task 3: Reserve the stdlib's Vault names (item 1)

**Files:**
- Modify: `stdlib/vault.march`:
  - `acquire` (92–103) gains the reserved check;
  - add `@[stdlib_internal]` entry points `reserved_open`, `reserved_new` and `reserved_whereis`;
  - `ns_drop` (665–670) gains the same check.
- Modify: every stdlib table listed below.
- Modify: `lib/typecheck/typecheck_caps.ml`, in `check_name_scopes` (609–745). A literal
  reserved name is a compile-time error.
- Modify: `test/two_node/cluster_stop_loopback/node_a.march:43`, which opens `node_queue_sinks`
  from user code.
- Test: `test/cap_conformance/vault_reserved_name.march` and `.expected`; `test/errors/`
  (seeded); `test/test_compiler.ml` near `test_mut_lookup_scope` (~4384).

**Interfaces:**
- Produces: the prefix `__march.`.
  - `Vault.reserved_open(name : String) : Result(Vault(v), CapError)`, `reserved_new` and
    `reserved_whereis`, with the same shapes as `open`, `new` and `whereis`, all
    `@[stdlib_internal]`.
  - The run-time refusal is `CapError("IO.Mut", name, ByVaultType, "the name is reserved for the standard library")`.

**Decisions.**
- The check is on the name, not on the caller. Nothing at run time can tell stdlib code from user
  code, and the `Vault_dispatch` rewrite sends stdlib and user calls to the same `typed_open`. A
  name-based check also covers `Config.new_store` (Review Focus 2).
- The stdlib's own tables skip it by calling the internal `reserved_*` functions directly. These
  are not names the `Vault_dispatch` rewrite matches, so they pass stamp `""`, the same as
  `new`/`open` do today.
- The refusal reuses `ByVaultType`. A new `CapLimit` constructor would make every user's
  exhaustive match on `CapLimit` non-exhaustive.

Every stdlib-opened name moves under `__march.`, the computed ones included. That covers:
- `cluster_conn_certs`;
- `node_send_seq`, `node_queue`, `node_queue_sinks`, `node_send_pending`;
- `net_kernel_mac*`, `net_kernel_raw`, `net_kernel_binding`;
- `session_node_*`, `session_ap_*`;
- `cluster_node_unset_*` and `cluster_node_*_<tag>`;
- `session_node_initiated_*`, `session_node_slot_*`, `session_ap_budget_*`;
- control `agent`, session `trace`.

`Vault.fresh_table` (mode 2, never registered) is unchanged. Doctest-only names are unchanged.
Find the full list with `grep -nE 'Vault\.(open|new|whereis|ns_)' stdlib/*.march`.

- [ ] **Step 1: Write the failing tests.**
  - Conformance fixture `vault_reserved_name.march`:
    - `Vault.open("__march.node_queue_sinks")` prints
      `IO.Mut __march.node_queue_sinks: the name is reserved for the standard library`.
    - `Config.new_store("__march.x")` prints the same refusal (test name
      `config_store_reserved_name`).
    - `Vault.open("user.table")` prints `opened`.
    - Then `exit 0`.
    - It runs in all modes except JS; add it to `js_unsupported` with the existing Vault reason.
  - `test_compiler.ml` case `vault_reserved_literal_rejected`: `march --check` on
    `Vault.open("__march.anything")` exits 1 with `[cap_reserved_name]`.
- [ ] **Step 2: Run them.** `scripts/run-tests.sh` for the cap_conformance runner and the
  compiler suite. Expected: FAIL. The table opens, and there is no diagnostic.
- [ ] **Step 3: Implement.**
  - `acquire` takes `reserved_ok : Bool`. The public paths (`typed_open`, `typed_whereis`, the
    `ns_*` paths) pass `false`, and the `reserved_*` functions pass `true`.
  - The prefix test runs before `table_name`'s mock namespacing.
  - Add `cap_reserved_name` to `lib/errors/code.ml`. Emit it from `check_name_scopes` for a
    literal first argument to a `name_arg_fns` entry that starts with `__march.`, when the call
    span is not stdlib (`span_is_stdlib`). Message:
    `` `__march.` names are reserved for the standard library's own tables; choose another name.``
  - Seed `test/errors/cap_reserved_name_1` with `scripts/seed-error-corpus.sh`, and add an
    `--explain` page.
  - Move the stdlib tables to `reserved_*` with prefixed names.
  - Grep `lib/tir/hot_reload.ml`, `runtime/march_reload.c` and `stdlib/*migrate*` for any of the
    old names used as strings, and update them.
- [ ] **Step 4: Fix the two-node test.** Read `cluster_stop_loopback/node_a.march` to see what it
  does with the sinks table, and replace it with the public `NodeQueue` API that covers the same
  thing. **If there is no public API, stop and ask**; don't widen the stdlib's surface on the
  plan's authority.
- [ ] **Step 5: Run the tests.**
  - `scripts/run-tests.sh compiler errors stdlib stdlib_march`, the cap_conformance runner, and
    `test_jit`.
  - Then the two-node scenarios that use clusters, starting with `cluster_stop_loopback` and
    `hcr_role_policy`, compiled.
  - Expected: PASS.
- [ ] **Step 6: Commit.** `fix(vault): reserve __march. table names for the standard library`,
  with the todo moved and a CHANGELOG bullet under `### Fixed`.
  - It is also a behaviour change for any program that opened those names, so add a
    `### Changed` bullet as well.

### Task 4: Eta-wrap a module-level extern value in a granted package (item 4, todo item 1)

**Files:**
- Modify: `lib/tir/auth_rt.ml`, in `named_value` (898–915) inside `grants`, and its "kept in
  step" twin in `captures` (1287–1301).
- Modify: `lib/eval/eval.ml`, in the module-level case of `capture_named_value` (686–713): add a
  `VForeign` arm.
- Test: `test/test_dep_grants.ml`; a new dep `test/dep_grants/deps/pidval/` and a new app
  `test/dep_grants/apps/extern_value/`.

**Interfaces:** none shared.

**Decision: how to observe it.** The package-wide static rule already refuses a granted package
that holds an extern unless its grant names `IO.Foreign`, so the gap is defense in depth. The
test is in two layers.

- (a) The shape, compiled: a TIR assertion.
- (b) The behaviour: the executor first checks whether `Authority.foreign_guard` consults
  `restrict` layers.
  - If it does, the app calls `restrict IO.Console do Pidval.p() end`. Today that is refused,
    because the restrict layer is in force with no grant frame. After the fix it runs, because
    the package's frame admits `IO.Foreign`. Assert that on the interpreter, native and JS.
  - If it doesn't, (a) is the whole test. Record a ruling.

- [ ] **Step 1: Write the failing tests.**
  - Dep `pidval` (granted `"IO.Foreign"`):
    `extern "c" : Cap(IO.Foreign) do fn getpid() : Int = "getpid"; fn labs(Int) : Int = "labs" end`,
    `let p = getpid` and `let a = labs`.
  - App `extern_value` calls `p()` and `a(-3)`.
  - Test `test_module_extern_value_framed`: `MARCH_DUMP_TXT=tir-lower` of the build shows `p` and
    `a` each bound to a `$grantlam` whose body calls `getpid$foreign` / `labs$foreign`.
  - Behaviour test (b), if it applies.
- [ ] **Step 2: Run them.** `scripts/run-tests.sh` on the dep_grants suite. Expected: FAIL. `p`
  is bound to the bare extern.
- [ ] **Step 3: Implement.**
  - Build an extern table from `m.tm_externs`, keyed by `ed_march_name`.
  - In `named_value`, an extern name returns its `(ed_params, ed_ret)`, **including zero
    parameters**. That is why `getpid` is in the test.
  - Only the defined-fn branch keeps its `fn_params = []` exclusion.
  - Mirror the change in `captures`.
  - In `eval.ml`, a module-level `VForeign` read under `init_grant` is wrapped in
    `!grant_enter_hook g`, as a builtin is.
- [ ] **Step 4: Run the tests.** The dep_grants suite (all modes), `scripts/run-tests.sh codegen`,
  then `scripts/oracle-base.sh ir`. Expected: PASS, and the IR is green, since programs with no
  grants are untouched.
- [ ] **Step 5: Commit.** `fix(grants): frame a module-level extern value in a granted package`.
  - Edit the todo to remove item 1, and keep it open for items 2 and 3.
  - No CHANGELOG entry: nothing is observable without a static bypass.

### Task 5: Check a topology role against its grant (item 2)

**Files:**
- Modify: `lib/typecheck/typecheck.ml`:
  - `role_front_of` (12094): add `offer_work_hosted_` → `Hosted 3` and `offer_work_` → `Body`,
    both tried before `offer_`;
  - `resolve_root_value` / `charge_local` (12232, 12378): stop the parameter chase;
  - the span of `role_grant_exceeded` (12560–12592).
- Test: `test/test_topology_flag.ml`, using `entry_src`, `digest` and `run`.
- Test: `test/errors/` (a seeded `role_grant_exceeded_3`), `examples/lab_app`, and
  `test/two_node/hcr_role_policy`.

**Interfaces:** none shared.

**Correction to the todo.** Most of the setup hook's reach is not a captured closure. The
adapter `__topology_entry_<hex>_open(topology_env, …)` takes the environment as parameter 0.
`call_site_args` follows it to `main`'s `Topology.hook(...)`, and `charge_local` adds
`RVName "Topology.hook"` as a plain ref (12396, 12405). Separating `closures` from `reaches`
does not remove it.

**Decisions.**
- **The topology environment carries no authority for role grants.** When the chase reaches
  parameter 0 of a function whose name starts with `__topology_entry_`, resolve it to nothing:
  no ref and no closure. The hook and the pool's start function are charged to the pool and
  `main`, as today.
  - Cost: a role that calls a closure stored in its environment escapes its per-role line. It is
    still bounded by its module's `needs` and the pool (Review Focus 3).
- **The error's span is in the author's file.** For `body = "M.f"`, use the name span of `M.f`'s
  `DFn` in `decls`. For an actor role, use the actor declaration's span. Labels: "the body of
  role `R`, bound in the topology to `M.f`" and the grant line's label, unchanged.
  - The `[roles]` TOML line is not available under `--topology` (`read_digest` sets line 0).
  - With a real span, `user_diag` keeps the error with no change to its filter.

- [ ] **Step 1: Write the failing tests** in `test_topology_flag.ml`.
  - `topology_role_grant_exceeded`: `entry_src`'s `role Ledger needs IO.Console`, with a role
    body that calls `File.write` (its module declares `needs IO.FileWrite`).
    `expect_error ~code:"role_grant_exceeded"`. The output names the body function's file and
    line, not `<topology>`.
  - `topology_role_grant_ok`: the same, without the write. `expect_ok`.
  - `topology_env_closure_not_charged_to_role`: the pool start function writes a file, and the
    role body only reads the environment. `expect_ok`. This pins the decision.
  - `topology_dump_role_authority_lists_role`: `--dump-role-authority` prints a line for
    `Checkout.Ledger` with `reaches`.
- [ ] **Step 2: Run them.** Expected: the first and fourth FAIL (exit 0, and an empty role line).
- [ ] **Step 3: Implement.** Add the two prefixes, stop the chase, and set the span.
  - Update the comment at `test/test_endpoints.ml` ~1915–1920 that points at the todo.
  - Seed `role_grant_exceeded_3` from the first test's program.
- [ ] **Step 4: Check the example.**
  `march --check --topology examples/lab_app/.forge/topology.json examples/lab_app/src/lab_app.march`
  (build the digest with forge first). Expected: exit 0, since `Order.Stock` only needs
  `IO.Mut`. Then repeat the todo's reproduction: add `File.write` to `Work.stock`. Expected:
  exit 1, `role_grant_exceeded`, pointing at `src/lab_app.march`.
- [ ] **Step 5: Check the hot-deploy manifest.** `ROLE` lines for topology roles are now
  non-empty.
  - Read how `$HCR policy` (in `test/two_node/hcr_role_policy/scenario.sh`) builds the policy,
    and whether it reads `ROLE` lines.
  - Run that scenario compiled. Expected: it passes unchanged, with the policy still listing only
    `IO.Console` and `IO.Mut`.
  - If the policy widens, the environment cut is incomplete: debug it. Never edit the scenario's
    expectations to match.
- [ ] **Step 6: Check hosted roles.** If actor handlers are not charged (agent finding: `rr_host`
  is `None`, because `topology_a` is a lambda parameter), file
  `specs/todos/2026-12-10-topology-hosted-role-handlers-uncharged.md` with a reproduction.
  Don't fix it here.
- [ ] **Step 7: Run the tests.** `scripts/run-tests.sh compiler errors`, the `test_endpoints` and
  `test_topology_flag` suites, and the two-node HCR scenarios. Expected: PASS.
- [ ] **Step 8: Commit.** `fix(roles): check a role served through a topology against its grant`,
  with the todo moved and a CHANGELOG bullet.

### Task 6: Find the package impl a call reaches from the interface's type, not the first argument (item 5)

**Files:**
- Modify: `lib/typecheck/typecheck.ml`, in `check_dep_grants`: `typed_calls` (11639–11672),
  `outside_impls` (11677–11682) and matching (11726–11741).
- Test: `test/test_dep_grants.ml`, with new apps under `test/dep_grants/apps/`; `test/errors/`.

**Interfaces:** none shared. **Row keys do not change.** The `<Mod>.<Iface>$<Ty>.<m>` format
stays as it is, because lowering's `note_fn_grant` key (lower.ml:948) must match it.

**Decisions.**
- **The dispatch type comes from `env.inst_witnesses`** at the method's use span. That is the
  solved type of the interface's type variable, whatever position it sits in. It covers `EVar`
  uses, so a method used as a value is handled the same way, and no positional reasoning from
  `md_ty` is needed.
- **Matching uses the full type path.** Solved `TCon` qualified name = the impl's
  `head_type_module` (from `env.impls`) plus its short name. Short-name equality alone no longer
  matches across modules. That also replaces the `outside_impls` short-name collision exclusion.
- **An unknown dispatch type** (a type variable, or no witness) counts **every** impl of that
  method in every granted package. That is sound, at the price of false positives, which the
  run-time frame would have refused anyway.
- Run time is out of scope. The interpreter and mono both dispatch on the first argument at run
  time (eval.ml ~4565, mono.ml 1078–1100). If `tag(1, x)` misdispatches at run time, file a
  todo; this task makes only the static check sound.

- [ ] **Step 1: Write the failing tests**, each a `check_in` against the `loud` dep (or a new dep
  whose interface puts the type variable second):
  - `generic_call_counts_package_impl`: the app's `fn go(x) do announce(x) end` called with
    `Loud.make()`. Expect `dep_grant_exceeded`.
  - `method_as_value_counts_package_impl`: `List.map([Loud.make()], announce)`. Expect
    `dep_grant_exceeded` (Review Focus 4).
  - `second_position_dispatch_counts_impl`: `tag(1, Loud.make())`, where the interface declares
    `fn tag(Int, a) : String`. Expect `dep_grant_exceeded`.
  - `same_short_name_other_module_not_counted`: the app's own `type Box` with its own
    `impl Announce(Box)`, called with the app's `Box`. Expect a pass, even though `loud` also has
    an `impl Announce(Box)`.
- [ ] **Step 2: Run them.** Expected: the first three FAIL (the check passes). The fourth passes
  today only through the `outside_impls` exclusion; keep it passing.
- [ ] **Step 3: Implement** the three decisions in `typed_calls` and the matching.
- [ ] **Step 4: Expect fallout.** `test_extern_refused_under_grant_at_run_time` asserts
  `expect_pass "the static reach does not see the extern"` on `extern_backstop`. With this fix
  the static reach may see it.
  - If so, change that assertion to `expect_fail ~code:"dep_grant_exceeded"`. That is the
    intended behaviour now.
  - Keep the run-time assertion by finding a route the static check still treats as unknown and
    therefore refuses only at run time. If none remains, record a ruling: the static check now
    covers what the backstop tested, and the backstop stays tested by
    `test/cap_conformance/grant_*`.
  - Regenerate `test/errors/dep_grant_exceeded_*` with `UPDATE_ERRORS=1` and review the diff;
    `_4` is the `gopeek` case.
- [ ] **Step 5: Run the tests.** The dep_grants suite (all modes), `scripts/run-tests.sh compiler errors`,
  and the cap_conformance runner. Expected: PASS.
- [ ] **Step 6: Commit.** `fix(grants): judge every package impl a call can reach`, with the todo
  moved and a CHANGELOG bullet (a stricter check: `### Changed`).

### Task 7: Apply grants written in a dependency's own `forge.toml` (item 6) — separate PR

This is about five to eight times the size of Tasks 1–6. Its design is settled here, and the
tasks are coarser. Before Step 7.1, the executor writes the design into
`specs/2026-12-10-ocap-nested-grants-design.md` from the decisions below and asks the human to
review it. **Nothing is built until that review.**

**Decisions.**

- **Meaning.** A grant in package A's manifest for its dependency B holds on calls from A into B
  only. The app's own direct calls into B are not limited by it.
- **Who the caller is.**
  - For a direct call: the package of the lexically enclosing top-level function. Lambdas count
    as their host function, and lifted names keep `<host>$lam<k>`.
  - For a function value of B taken inside A (a named-fn value or a partial application): the
    value is wrapped at creation with A's frame for B, as `captures` wraps values today. So it
    stays limited wherever it is called (Review Focus 5).
  - For a generic or indirect call from A that may reach B: no run-time edge frame. The static
    check covers it with Task 6's sound rule, and B's own root grant (if any) still frames it.
- **Static check.** One bound point per edge, `<A>-><B>$grant`, alongside `<B>$grant` in
  `check_dep_grants` (`grant_owners` ~11591, `go_refs` ~11721). It is pushed when the caller
  key's package is A and the callee's is B.
- **Grants file.** It keeps its four-field grant lines for root grants. New lines:
  - `grant\t<granter>\t<package>\t<lib root>\t<manifest>:<line>\t<scope>` for a nested grant;
  - `root\t<package>\t<lib root>`, so an ungranted granter's code has a package.
  - The parser allows the same package twice when the granters differ.
  - `package_of_file` keeps its one-grant answer for root grants, and a new
    `edge_grant ~caller ~callee` answers for nested ones.
  - `digest_of` serialises both kinds.
  - Old four-field files parse as before.
- **forge.** `dep_grants_text` walks transitive dependencies (as `Cmd_audit.collect` already
  does) and writes a nested line for each `grant` in a dependency's manifest. `forge audit`
  prints those grants as applied, not "not applied".
- **Out of scope:** the root project granting a transitive dependency directly.
- **Runtimes.**
  - Compiled, `--jit`, REPL and JS share `Auth_rt.grants`. A call in A's functions to
    `B.f` is retargeted to an edge wrapper `B.f$edge$A`, which enters A's grant for B and then
    calls `B.f`. B's own root wrapper, if any, still runs inside.
  - The interpreter: in the `EApp` arm (eval.ml ~2411), the call-site span's package and the
    callee definition's package select an edge grant, which is entered around the call.
  - A build with no nested lines emits byte-identical IR.

**Tasks** (each one is RED → GREEN → commit, run as in Tasks 1–6):

- [ ] **7.1 Grants-file format.** Edit `lib/caps/dep_grants.ml` and `.mli`: the `root`/`grant`
  records, `edge_grant`, and the digest. Unit tests in `test/test_dep_grants.ml`: parse and
  round-trip, duplicate package with different granters, and an old file unchanged.
- [ ] **7.2 forge writer and audit.** Change `forge/lib/cmd_build.ml` `dep_grants_text` (354–394)
  and `forge/lib/cmd_audit.ml` (168, 330–370, 689–694). Tests: `forge/test/test_forge_grants.ml`
  `test_collect_grants_and_nested` now expects "applied", and a `dep_grants_text` golden with a
  nested line.
- [ ] **7.3 Static edge bound points** in `check_dep_grants`. Test: an A→B call beyond A's grant
  for B gives `dep_grant_exceeded` naming A's `forge.toml` line, and the app's direct call to B
  passes.
- [ ] **7.4 Interpreter edge frames.** Conformance fixtures, with a new header
  `-- DEP: <pkg> deps/<dir> <scope> granted-by <granter>` parsed by
  `test/run_cap_conformance.ml` `setup_deps` (207–230):
  - `grant_nested_refuses_edge.march`: A's grant refuses A's call into B, and the app's direct
    call into B runs.
  - `grant_nested_value.march`: B's function taken as a value in A and called by the app is
    refused.
- [ ] **7.5 Compiled, JIT, REPL and JS edge wrappers** in `lib/tir/auth_rt.ml`. The same two
  fixtures pass in all five modes. Then run `scripts/oracle-base.sh ir`.
- [ ] **7.6 Docs.** Update the grants section of the language reference in `specs/lang/` and run
  `scripts/gen-lang-docs.py`. Move the todo and add a CHANGELOG bullet.

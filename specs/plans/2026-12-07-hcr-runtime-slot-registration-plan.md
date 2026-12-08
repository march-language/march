# Hot Deploy: Register New Functions Without a Restart — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Revision 2 (2026-12-07).** Revision 1 was reviewed by an independent reader against the code and
had six blockers. The design below changes in four places because of it: registration happens at
the point of no return inside the activation (no vacant slots), the feature ships behind an HCR ABI
bump (no mixed-fleet protocol), only `ACTIVATE7` may register and only names the patch declares,
and errors pass through `COMMIT_BATCH`. "Review findings and where they went" at the end maps each
finding to its fix.

**Revision 3 (2026-12-07).** A second independent review of revision 2 found no blockers and
twenty smaller problems; they are folded in, and listed in a second table at the end. The design is
unchanged; the main additions are that forge registers only names the patch image itself declares
and only when it sends `ACTIVATE7`, the registration step does the same per-unit setup as staging,
and the cluster backend's behaviour on a full table is stated.

**Goal:** A function that is new since a node's last restart gets its own dispatch slot at
hot-deploy time, the table it lives in never realistically fills, and an operator can see how far
a node is from needing its next restart.

**Architecture:** The dispatch table keeps its base array (same per-call path for every slot the
base image declared) and gains on-demand overflow chunks that are never moved or freed. An
activation registers its new functions after its last step that can fail: it reserves an id,
commits the function's first version, and only then publishes the name, so a named slot always has
live code. The patch image then resolves its slot ids again and the rest of the batch commits. The
change ships as HCR ABI 6, so a patch that relies on registration can only reach a runtime that
has it.

**Tech Stack:** C runtime (`runtime/march_dispatch.c`, `runtime/march_reload.c`,
`runtime/march_runtime.c`, `runtime/march_observe_snapshot.c`), OCaml (compiler `lib/tir/`, forge
`forge/lib/`), March (`lib/desugar/control_wiring.march`), Alcotest, the C runners under `test/`,
`scripts/two-node.sh`.

**Spec:** this document's "Design" section, on top of `specs/hot-code-reload.md` (Parts 2-3) and
`specs/plans/2026-09-21-distributed-authority-and-deploys-plan.md` (II.4, 6.5). There is no
separate design doc.

---

## Design

### What exists today (each line re-checked against the tree after the review)

- The base image calls `march_dispatch_init(n + 1)` once (`lib/tir/llvm_toplevel.ml:1759`); id 0 is
  a sentinel. The table is one `calloc`'d array; about 40 accessors bounds-check against
  `g_n_slots`, and "cold" ones use relaxed loads on the argument that the table is written once at
  startup (`runtime/march_dispatch.c:93-100`). `g_id_to_name` is a parallel array.
- A patch `.so` holds one plain `i32` cell per slot it calls. Its `__march_init` fills each with
  `march_dispatch_name_to_id`, which leaves the cell alone for an unknown name
  (`lib/tir/llvm_toplevel.ml:2218-2225`); a 0 cell makes `enter` return NULL and an ordinary call
  site falls back to a direct call of the patch's own copy (`lib/tir/llvm_emit_call.ml:431-470`).
  Two consumers have no fallback: the actor loop calls the entered pointer unchecked
  (`runtime/march_runtime.c:7283-7287`), and a work-entry call site panics on NULL.
- `activate_items` (`runtime/march_reload.c:1028`) resolves each name (`ERR unknown_name`, `:1040`),
  loads and checks the image, runs every image's `__march_init` (`:1182`), runs the live-data
  migration check, then calls `march_hcr_activate` (`runtime/march_runtime.c:9274`). That function
  can return `WAIT` or an error only before or during staging; after every unit is staged, nothing
  returns an error. The log append and the actor snapshot can still end the process on an
  allocation or pin failure (`exit(1)` / `abort()`, `:6232`, `:6245`, `:9116`); those are
  fail-stops, after which replay sees only what the state file holds. Every refusal in
  `activate_items` comes before `march_hcr_activate`, and its fail path rolls back the stack and
  digest.
- `forge deploy hot` always sends a batch, and `COMMIT_BATCH` rewrites every error except
  `ERR migration_check` to `ERR commit_partial_failure` (`runtime/march_reload.c:3139-3148`). A
  batch holds at most `MARCH_MAX_BATCH = 256` items (`:2223`).
- Requests are handled one at a time under `g_req_lock`, on the socket thread or on a scheduler
  thread through the `reload_request` builtin (`runtime/march_reload.c:3273`, `:3309`). Replay runs
  on the main thread before the server thread starts.
- Replay validates every stack entry, including `march_dispatch_name_to_id`
  (`err_restore_unknown_name`, `runtime/march_reload.c:1754-1779`), before replaying any batch, and
  rewrites the state file with what replayed.
- Four loops walk the table as `for i in 1..65535` and stop at the first id with no name:
  `slots_digest` (`runtime/march_reload.c:464`), `VERSIONS` (`:2410`), `VERSIONS_DETAIL` (`:2430`)
  and the observe snapshot (`runtime/march_observe_snapshot.c:695`). `ABI_QUERY` (`:2381`) stops
  only on an out-of-range id.
- `march_dispatch_enter_gen` falls back to the slot's current version when no live version has an
  epoch at or below the caller's (`runtime/march_dispatch.c:670-671`).
- A patch's `__march_hcr_sigs` table has one `<name> <sig hash>` line for each slot function of the
  patch's own build (`lib/tir/llvm_toplevel.ml:2242-2259`); `Hot_reload.is_slot_fn` excludes the
  stdlib and program entries; the table also holds work entries and `<Actor>_on_stop`, which may be
  slots. The manifest's `# slots` line is a different set (`is_slot_fn` over the pre-optimisation
  hash map, `bin/main.ml:6005-6012`), which can include generated functions with no emitted
  definition (`bin/main.ml:2006-2008`). Only `ACTIVATE7` carries the artifact digest
  (`so_blake3`); the cap root arrives with `ACTIVATE4` and later. A staged batch item does not
  record its verb (`struct march_staged`, `runtime/march_reload.c:2224-2240`); a non-empty
  `so_digest` is the only sign it came from `ACTIVATE7`. Forge sends `ACTIVATE3` instead of a
  capability-carrying verb for a legacy manifest or under `--no-cap-gate`
  (`forge/lib/cmd_deploy_hot.ml:2133`).
- Staging a unit also records its image handle, its ring `on_stop_fn` (copied forward from the
  current version when the deploy does not supply one) and, for a migration, `keep_for_older`
  (`runtime/march_runtime.c:9318-9338`). The actor stop path falls back to the ring `on_stop_fn`
  when the actor has no `<Actor>_on_stop` slot (`:7353-7360`).
- `march_dispatch_retained_images` counts handle releases (one per slot reference, on reclaim or a
  failed deploy), not images in use (`runtime/march_dispatch.c:31-41`).
- `declare i32 @march_dispatch_name_to_id` is in the preamble of every program
  (`lib/tir/llvm_builtins.ml`, `core_items`); declarations used only by patch images go through
  `ctx.preamble` (as `@__march_hcr_epoch` does, `lib/tir/llvm_toplevel.ml:1729-1731`).
- Each call site loads its slot cell once into an SSA value used for both enter and leave
  (`lib/tir/llvm_emit_call.ml:436-437`, `:500-501`). An actor's dispatch id is read from the cell
  when the actor is allocated and kept (`lib/tir/llvm_emit_alloc.ml:409-427`).
- The HCR ABI is a hand-bumped number, `runtime_abi = 5` (`lib/tir/hcr_abi.ml:29`, and
  `"march-hcr-v5"` at `runtime/march_reload.c:203`). Forge's `HCR_INFO` preflight and the runtime's
  identity check after `dlopen` refuse a patch whose ABI differs, and the planner classifies an ABI
  change as a restart.
- Forge prints `NOTE: N function(s) are new and require a server restart to register` and never
  sends them (`forge/lib/cmd_deploy_hot.ml:1630`). A changed unslotted function is delivered by
  redeploying its slotted callers (`unslotted_carriers`, `:251`); one with no slotted caller is
  `undeliverable`, a restart (`forge/lib/deploy_plan.ml:301`).
- The capability monotonicity gate compares the union of the activated functions' new caps with
  the union of their previous caps; a function absent from the previous build contributes nothing
  to the previous side (`compute_scoped_caps`, `forge/lib/cmd_deploy_hot.ml:349`).
- On the in-cluster control-plane path forge runs `Cmd_deploy_hot.run` once against a recorder that
  answers `ABI_QUERY` from the previous manifest restricted to the nodes' slots
  (`forge/lib/control_release.ml:143-196`, `forge/lib/cluster_deploy.ml:348-372`), and the recorded
  signed lines are relayed to every node. The control API passes nine read verbs through
  (`lib/desugar/control_wiring.march:1285`), and the planner has no live reload data on this path.
- Patch images are never unloaded. `forge deploy --compact` / `compact_after = N` rebuilds the base
  image and restarts a pool's hosts (`forge/lib/cmd_deploy.ml:596`), decided only inside a
  `forge deploy` run from the stack length.

### Decisions

**D1. The table grows in chunks.** Ids `< base_count` live in the existing array; `slot_at` tests
`id < base_count` first, against a value written once at init, so the per-call path for a base
slot is today's. Ids from `base_count` up live in chunks of `MARCH_DISPATCH_CHUNK_SLOTS = 1024`,
reached through a fixed directory of atomic pointers sized for
`MARCH_DISPATCH_MAX_SLOTS = 1048576` ids. A chunk is `calloc`'d on demand and never moved or
freed.

**D2. Writers hold `g_req_lock`; readers are on any thread.** Registration is called from the
reload request path (socket thread, or a scheduler thread through `reload_request`) and from
replay; `g_req_lock` serialises them. Every accessor acquire-loads the total count before touching
an id at or above `base_count`; the comment at `march_dispatch.c:93-100` is rewritten to say so.
Registered names are copied, because the caller's string lives in a request buffer.

**D3. A named slot is never vacant.** Registration is three calls, made by `march_hcr_activate`
after every known unit is staged (nothing after that returns an error; the remaining fail-stops end
the process):
`march_dispatch_reserve_slot` (bump the count; nobody knows the id), then stage the first version
with the same per-unit setup as any staged unit (handle, ring `on_stop_fn`, `keep_for_older`) and
commit it, then `march_dispatch_publish_name`. The pre-checks that run before staging (the
`on_stop` coverage loop and `can_stage`) skip born units, whose `slot` is still 0: `hcr_snapshot(0)`
would return every actor that has no dispatch slot. Capacity is checked and the needed chunks are
allocated in step 0, alongside `can_stage`, so a refusal (`WAIT`, limit, allocation) happens before
anything changes and leaves nothing behind. A retried deploy finds the name unknown again and takes
the same path.

**D4. The first version is staged at ring epoch 0.** At epoch 0 it serves every epoch below the
next version's, as a base slot's baseline does, and the existing reclaim condition keeps it while
such an epoch is pinned. Otherwise a unit older than the slot would fall through `enter_gen`'s
"use current" and cross to a later version. The deploy epoch is kept as `born_epoch`, and the
reported epoch of that version is `born_epoch` everywhere an epoch is shown (status, snapshot,
`SOURCE`, trace hits), so no view shows 0. Cost: a long-running `main` keeps epoch 1 pinned, so the
first version is kept for the process's life and the slot rotates through the other two ring
entries, exactly as a base slot does around its baseline.

**D5. Only `ACTIVATE7` registers, and only a name the patch declares.** An `ACTIVATE7` naming an
unknown name is accepted when the image has a line for it in `__march_hcr_sigs` and exports the
symbol; every other verb, and a name outside the table, still answers `ERR unknown_name`. In a
batch, "came from `ACTIVATE7`" means the staged item has a non-empty `so_digest`, the same test
replay applies. A born unit with any migrate flag set is refused (`ERR bad_migrate <name>`: it has
no earlier state or messages), and so is a batch naming the same unknown name twice
(`ERR duplicate_name <name>`). So the
operator's signature covers the bytes and the cap root, a patch cannot create a slot for a stdlib
function or a program entry, and the persisted stack replays registrations in order. A born slot's
`baseline_impl_hash` stays empty.

**D6. HCR ABI 6; no feature negotiation.** `runtime_abi` goes 5 to 6. A patch from this toolchain
cannot load into an older runtime and an older forge cannot deploy to this one: both are refused
by the existing identity check with the existing "restart on a current base build" plan, with a
version-6 line added to forge's `abi_change_note`. Upgrading
the toolchain is already a restart-class deploy (the stdlib hash changes), so the bump costs
nothing extra and removes every mixed-version case. A node restarted onto an ABI-6 base with an
ABI-5 persisted stack and the same base digest fails replay as `err_restore_publish` and drops the
stack, which is the right outcome. `forge deploy hot --no-new-slots` remains as the operator's
switch back to the carrier path.

**D7. The patch re-resolves after registration, and forge redeploys the callers.** The image
exports `__march_hcr_resolve` (cell resolution only; `__march_init` calls it too). After
publishing the batch's names, `march_hcr_activate` calls each distinct image's resolve function, so
the new image's calls go through the new slot. Cells become atomic (`load atomic ... unordered`,
stored through `march_dispatch_resolve_cell`), because an image can already be running when its
cells change; a call site loads its cell once, so one call cannot enter with one id and leave with
another. Images loaded by earlier deploys are not touched: their units keep their private copy, as
today. Forge therefore activates, with every function it registers, the running slots that reach
it through unslotted code (`unslotted_carriers`, with the function counted as changed).

**D7a. Forge registers only what the image declares, and only with `ACTIVATE7`.** `registered_now`
is the manifest's `# slots` names that have a line in the `.so`'s own `__march_hcr_sigs` table
(forge reads it from the artifact, as it already checks exported symbols), and is empty whenever
forge will not send `ACTIVATE7` (a legacy manifest, `--no-cap-gate`, `--no-new-slots`). Every other
new function goes the carrier path.

**D8. Capabilities need no new rule.** A registered function's callers are in the same batch, so
its caps are a widening only when no activated function had them before, which is a real widening.
Task 6 pins this with a test. The node policy applies to its own caps like any activated
function's.

**D9. Digests.** `slots_digest(0, ...)` (the base digest) stops at `base_count`; it is computed
once before replay, so this only makes the rule explicit. The running-code digest
(`slots_digest(2, ...)`, `runtime/march_reload.c:1161`) is computed before `march_hcr_activate`
and would leave out a batch's new names until the next restart; it is recomputed after a
successful activation.

**D10. Limits fail before anything changes and reach the operator.** `march_hcr_activate` returns
`MARCH_HCR_SLOT_LIMIT` or `MARCH_HCR_SLOT_ALLOC`; the server answers `ERR slot_limit <used> <max>`
or `ERR slot_alloc`, and `COMMIT_BATCH` passes any `ERR slot_` line through unchanged. On the ssh
backend forge prints the remedy and retries that node on the carrier path. On the cluster
(control-plane) backend the signed lines are recorded once and relayed, so there is nothing to
retry per node: the release step fails on that node, and forge's message tells the operator to
redeploy with `--no-new-slots` or compact.

**Known limitations, stated in the docs.**
- On the control-plane path forge's view of which names are slots is the union over all nodes. If
  one node of a build lacks a slot the others have (it replayed a shorter stack), that node
  registers the function when it is next activated, but forge does not know to redeploy that
  node's callers. Nodes of one build are already assumed to hold the same patch stack.
- Code built by an earlier image keeps calling that image's private copy of a function registered
  later: closures it created that are still held (actor state, a Vault, timers), and actors it
  spawned while the function had no slot (their dispatch id was read as 0 at allocation and is
  kept). They reach the slot after the next restart. Redeploying carriers updates slotted callers
  only.

### UX of a filling table

A slot is about 0.72 KiB (Task 2 asserts the `sizeof`), so a chunk is about 0.7 MiB, allocated only
when the previous one is used up. At 100 new functions a day the id space lasts about 28 years, and
a compaction returns every added slot. The table is not the resource that runs out first: the
persisted patch stack and the mapped images grow with every deploy.

| Moment | What the operator sees |
|---|---|
| A deploy with new functions | `registering 3 new function(s): Back.retry, Back.backoff, Back.jitter` |
| `forge hot-reload status`; `forge deploy --plan` on the ssh backend | `Slots: 412 base, 37 added; 90 patch images mapped` under the existing "Patch stack:" line (`images` counts distinct images the server has loaded and committed, Task 5) |
| Added slots reach 90% of the id space | `forge deploy` plans a compaction for that build by itself, with the reason `the slot table is nearly full` (the same mechanism as `compact_after`) |
| `ERR slot_limit` (ssh backend) | `node back-1 cannot register Back.retry: all 1048576 function slots are in use. Nothing was changed. Retrying without new slots (the function ships inside its callers); run forge deploy --compact --env prod to free them.` |
| `ERR slot_limit` (cluster backend) | the release step fails on that node with `... Nothing was changed. Redeploy with --no-new-slots, or run forge deploy --compact --env prod.` |
| `ERR slot_alloc` | `node back-1 is out of memory for new function slots. Nothing was changed.` and the same retry or advice |
| More than 256 functions to activate | `this deploy activates 300 functions; one batch holds 256.` then `Deploy with --no-new-slots, or by restart.` when registrations and their carriers are what pass 256, and only `Deploy by restart.` otherwise (refused before anything is sent) |

### Zero-downtime deploys

"Never restart" is not reachable: a toolchain, stdlib or C-runtime change is a different base
image. The target is that no deploy takes the service down. That needs hot patches that cover
ordinary code changes, and a restart path that keeps the service up. What forces a restart today,
as the planner and the docs have it (Task 10 re-verifies each row against the code before it goes
into the docs):

| Cause | After this plan |
|---|---|
| A changed function that is new since the last restart and has no slotted caller chain | Hot |
| `main`, or a start hook, changed | Restart |
| Stdlib, toolchain, C runtime, HCR ABI or target changed | Restart (inherent) |
| Generated protocol endpoint code or the control-plane wiring changed | Restart |
| A parameter's borrow mode changed, or a reflected body changed (`cmd_deploy_hot.ml:1718-1747`) | Restart |
| A placement change marked `Needs_restart`; a new pool; a changed process layout | Restart of that pool |
| A changed function that is not a slot function and has no changed slotted caller | Restart |
| Patch stack longer than `compact_after`; slot table nearly full | Restart (compaction) |
| Replay cannot retain the stack within the version and epoch bounds | The node exits at start with a diagnostic |

Not a restart, but not unbounded either: a deploy that needs a fourth live version of a function,
or a ninth pinned epoch, waits. There is no hard drain deadline by default
(`MARCH_HCR_HARD_DRAIN_MS` is 0), a hard deadline kills the actors still on the old code, and forge
gives up after `MARCH_DEPLOY_WAIT_S` (600 s).

A restart keeps the service up only when all of these hold: the pool has two or more hosts, the
deploy uses the default rolling strategy (not `simultaneous`), and it runs on the ssh backend (the
cluster backend prints `NEEDS SSH` for a restart step). This plan does not change any of that.
Follow-ups, each its own plan, filed as todos in Task 10:

1. A pool with one host has downtime on any restart. Not investigated here.
2. A restart loses in-memory actor state.
3. Restart steps on the cluster backend.
4. Unloading unreachable patch images (existing todo), the largest per-deploy growth.
5. A compaction trigger that does not need a `forge deploy` run to notice.

---

## Global Constraints

- `runtime/march_dispatch.c` must still build standalone with `test/test_dispatch.c`: no calls
  into `march_runtime.c` or `march_reload.c`.
- The per-call path for a base slot gains no load, branch or atomic. Task 2 measures it before
  anything else builds on it; a regression over run-to-run noise stops the work.
- A build without `--hot-reload` emits byte-identical IR (`scripts/oracle-base.sh ir`).
- After editing `runtime/*.c`, build with `dune build --root .` (a targeted `bin/main.exe` build
  does not restage the runtime). Run suites with a private `TMPDIR`. Check dune's exit code; never
  pipe a build into `grep` and read silence as green.
- No plain store to an actor record's refcount word (`scripts/check-actor-rc-stores.sh`).
- Never skip, disable or quarantine a test to get green.
- Each task's commit carries its `CHANGELOG.md` bullet when the change is user-visible. Task 1
  files the open item in `specs/todos/`; Task 10 moves it to `specs/progress/`.
- Log the goal, options, decision, each action and its outcome in the decision graph
  (`deciduous`), linking each commit with `--commit HEAD`. Goal node 3231 and decision node 3235
  already exist for this work.
- Stage files by name. No attribution lines in commits or PR text.

## Review Focus

1. **A deploy that waits, or fails, and is retried.** Nothing may be left registered, and the
   retry must register and stage at epoch 0 exactly as a first attempt. Tasks 3 and 5.
2. **A unit older than a born slot, after the slot's second version.** It keeps the first version.
   Task 3.
3. **An actor whose dispatch function is new in the patch.** Its dispatch id must name a slot with
   live code from the first message, and its stop callback must survive a later deploy. Tasks 3
   and 9.
4. **Restart of a node whose stack registered slots.** Replay registers them in order and the base
   digest is unchanged. Task 5.
5. **A function shipped with `--no-new-slots`, registered by a later deploy, whose callers did not
   change.** Forge redeploys the callers; an actor spawned before registration keeps its private
   copy until restart, as documented. Tasks 6 and 9.

---

### Task 1: One accessor for a slot (no behaviour change)

**Files:**
- Create: `specs/todos/2026-12-07-hcr-register-new-slots-at-deploy.md` (the open item; points here)
- Modify: `runtime/march_dispatch.c`, `runtime/march_dispatch.h`
- Test: `test/test_dispatch.c`

**Interfaces:**
- Produces: `static inline MarchDispatchSlot *slot_at(uint32_t id)` (NULL out of range; the only
  code that knows the layout; tests `id < g_base_count` first); `const char *name` in
  `MarchDispatchSlot`, replacing `g_id_to_name`; `uint32_t march_dispatch_count(void)` (ids in use
  including the sentinel: 4 after `march_dispatch_init(4)`); `uint32_t
  march_dispatch_base_count(void)` (the same value until Task 2).

- [ ] **Step 1: Write the failing test** `test_count_and_names`: after `march_dispatch_init(4)`,
  `count() == 4` and `base_count() == 4`; after `register_name(2, "A.f")`, `id_to_name(2)` is
  `"A.f"`, `id_to_name(3) == NULL`, `id_to_name(4) == NULL`.
- [ ] **Step 2: Run it.**
  `dune build --root . test/test_dispatch_runner && ./_build/default/test/test_dispatch_runner`
  (the dispatch-test command for every later step). Expected: link error,
  `march_dispatch_count` undefined.
- [ ] **Step 3: Implement.** Route every accessor through `slot_at`. Delete `g_id_to_name`.
- [ ] **Step 4: Run** the dispatch-test command, then
  `dune build --root . @test/runtest --force; echo "exit=$?"`. Expected: the runner prints no
  FAIL; `exit=0`.
- [ ] **Step 5: Commit** the three source files and the todo, message
  `hcr: route dispatch-table access through one accessor`.

### Task 2: The table can grow

**Files:**
- Modify: `runtime/march_dispatch.c`, `runtime/march_dispatch.h`
- Test: `test/test_dispatch.c`

**Interfaces:**
- Consumes: `slot_at`, `march_dispatch_count`, `march_dispatch_base_count`.
- Produces:

```c
#define MARCH_DISPATCH_CHUNK_SLOTS 1024u
#define MARCH_DISPATCH_MAX_SLOTS   (1u << 20)
#define MARCH_DISPATCH_CAP_LIMIT  (-1)   /* id space spent */
#define MARCH_DISPATCH_CAP_ALLOC  (-2)   /* chunk calloc failed */
/* Make room for [n] more slots: allocate the chunks they need.  0, or a
 * negative code with nothing changed.  Idempotent. */
int      march_dispatch_ensure_capacity(uint32_t n);
/* Take the next id.  Only after ensure_capacity said 0 for it: cannot
 * fail.  The slot has no name and no version; no reader knows the id. */
uint32_t march_dispatch_reserve_slot(void);
/* Give a reserved slot its name (copied) and make it findable by name. */
void     march_dispatch_publish_name(uint32_t id, const char *name);
/* Store [name]'s id into [cell] if the name is known; else leave it. */
void     march_dispatch_resolve_cell(const char *name, _Atomic(uint32_t) *cell);
size_t   march_dispatch_slot_bytes(void);
void     march_dispatch_set_max_slots_for_test(uint32_t max);  /* 0 restores */
```

  `march_dispatch_init` also reads `MARCH_TEST_DISPATCH_MAX_SLOTS` (a test-only variable, used by
  Task 9) and applies it as the limit.

  Callers hold the writer lock (D2); the header says so.

- [ ] **Step 1: Write the failing tests:**
  - `test_reserve_and_publish`: `init(4)`; `ensure_capacity(1) == 0`; `reserve_slot() == 4`;
    `count() == 5`, `base_count() == 4`; `name_to_id("New.f", &id)` is 0 (not found) before
    `publish_name(4, "New.f")` and finds 4 after; `id_to_name(4)` is `"New.f"` and is a different
    pointer from the argument.
  - `test_unpublished_slot_is_inert`: after `reserve_slot`, `enter(4, &v)` and
    `enter_gen(4, 7, &v)` return NULL; `can_stage(4) == 1`; after `publish(4, FN1, ...)`,
    `enter(4, &v)` returns `FN1`.
  - `test_growth_crosses_chunks`: reserve and publish 2500 names; ids are consecutive; a slot
    pointer taken for id 5 before the loop still reads its name after it; publish/enter on the
    last id works.
  - `test_capacity_limit`: `init(4)`, `set_max_slots_for_test(6)`; `ensure_capacity(2) == 0`;
    `ensure_capacity(3) == MARCH_DISPATCH_CAP_LIMIT` with `count()` unchanged.
  - `test_resolve_cell`: a cell holding 0 becomes the id for a known name and stays 0 for an
    unknown one; a cell holding 7 stays 7 for an unknown name.
  - `test_growth_under_readers`: 4 reader threads loop `name_to_id` over a rotating set of names
    and `enter`/`leave` each hit; one writer reserves, publishes a version, then publishes the
    name, 4000 times. No reader gets a NULL from `enter` on an id it found by name. 20 repetitions.
  - `test_slot_size`: `march_dispatch_slot_bytes() <= 1024`.
- [ ] **Step 2: Run.** Expected: undefined symbols.
- [ ] **Step 3: Implement** per D1-D3. `MARCH_NAME_BUCKETS` becomes 1024 with
  `_Atomic(NameEntry *)` heads. `march_dispatch_shutdown` frees chunks and copied names.
- [ ] **Step 4: Run** the dispatch-test command, and once more built with
  `-fsanitize=thread` by hand, writing the binary to the session's scratchpad directory
  (`cc -std=gnu11 -fsanitize=thread -Iruntime -o "$SCRATCH/td" test/test_dispatch.c
  runtime/march_dispatch.c -lpthread && "$SCRATCH/td"`, with `SCRATCH` set to that directory).
  Expected: no FAIL, no data-race report.
- [ ] **Step 5: Measure the base path.** A scratch C program (not committed) that inits 64 slots,
  publishes one, and times 200 million `enter`/`leave` pairs on it, built `-O2` against the
  merge-base's `march_dispatch.c` and this one, 10 alternating runs each on an idle machine.
  Record both medians in the commit message. Expected: within noise. Stop if not.
- [ ] **Step 6: Commit**, message `hcr: the dispatch table grows in chunks`.

### Task 3: An activation registers its new functions

**Files:**
- Modify: `runtime/march_runtime.c` (`march_hcr_activate`, from `:9274`), `runtime/march_runtime.h`
  (`march_hcr_unit`, return codes), `runtime/march_dispatch.c`, `runtime/march_dispatch.h`
- Modify: `test/hcr_closure_pin/shim.c` (it redeclares `march_hcr_unit` and already lacks
  `on_stop_fn`, so its array stride is wrong for more than one unit: replace the redeclaration with
  `#include "march_runtime.h"`)
- Test: `test/test_hcr_migrate_order.c` (links `march_runtime.c`), `test/test_dispatch.c`

**Interfaces:**
- Consumes: Task 2's primitives.
- Produces:

```c
/* march_hcr_unit gains: */
const char *born_name;         /* non-NULL: this unit is a new function; [slot] is
                                  filled in by march_hcr_activate */
void      (*resolve_fn)(void); /* the image's __march_hcr_resolve, or NULL */
/* march_hcr_activate may also return: */
#define MARCH_HCR_SLOT_LIMIT (-3)
#define MARCH_HCR_SLOT_ALLOC (-4)
void     march_dispatch_set_born_epoch(uint32_t id, uint32_t epoch);
uint32_t march_dispatch_born_epoch(uint32_t id);     /* 0: a base slot */
/* The epoch to report for a version: its ring epoch, or the slot's
 * born_epoch for a born slot's epoch-0 version. */
uint32_t march_dispatch_display_epoch(uint32_t id, uint32_t version);
```

  Order inside `march_hcr_activate`: the `on_stop` coverage pre-check and step 0's `can_stage` loop
  skip born units; step 0 also calls `march_dispatch_ensure_capacity(#born)`; step 1 stages known
  units only; step 1b, for each born unit: `reserve_slot`, stage at epoch 0, the same
  `set_on_stop` / `set_handle` / `set_keep_for_older` calls step 1 makes, commit,
  `set_born_epoch`, `publish_name`; then each distinct non-NULL `resolve_fn` once; then the
  existing steps 2-6, where commit skips born units.

- [ ] **Step 1: Write the failing tests.**
  In `test/test_dispatch.c`:
  - `test_first_version_serves_older_epochs`: a reserved slot S with `FN1` staged at epoch 0 and
    committed; reserve and advance epoch 5; `FN2` staged at 5 and committed. `enter_gen(S, 3, &v)`
    returns `FN1`; `enter_gen(S, 5, &v)` returns `FN2`.
  - `test_first_version_reclaim`: with epoch 3 pinned, two more stages into S never reuse the
    index holding `FN1`; after `march_epoch_unpin(3)` one can.
  - `test_display_epoch`: `display_epoch(S, idx_of_FN1) == 5` after `set_born_epoch(S, 5)`;
    for a base slot it equals `march_dispatch_epoch`.
  In `test/test_hcr_migrate_order.c`:
  - `test_activate_registers_born_unit`: one known unit and one unit with
    `born_name = "New.f"`. After a successful `march_hcr_activate`: `name_to_id("New.f")` finds an
    id `>= base_count`; `march_dispatch_epoch(id, current) == 0`; `born_epoch(id)` equals the
    returned epoch; `baseline_hash(id)` is `""`; `enter(id, &v)` returns the unit's `fn`; a
    counter incremented by the unit's `resolve_fn` reads 1.
  - `test_born_unit_keeps_its_setup`: a born unit with `on_stop_fn = stop1` and a non-NULL
    `handle`. After activation, `march_dispatch_on_stop(id, current)` is `stop1`. A second
    activation of the same (now known) slot with `on_stop_fn = NULL` and no state change leaves
    `on_stop(id, new current)` equal to `stop1`.
  - `test_born_units_skip_prechecks`: a batch of only born units, with live non-HCR actors present
    (spawn one through the test seam `march_test_actor_bind_green_thread`), activates without
    `MARCH_HCR_ERROR` and without any marker sent to the non-HCR actor.
  - `test_wait_registers_nothing`: block the known unit's slot (pin all three ring versions);
    `march_hcr_activate` returns `MARCH_HCR_WAIT`; `count()` is unchanged and
    `name_to_id("New.f")` is 0. Unblock and call again: it registers, at epoch 0.
  - `test_slot_limit_registers_nothing`: `set_max_slots_for_test(base_count)`; the call returns
    `MARCH_HCR_SLOT_LIMIT`; the known unit's slot has no staged version; `count()` unchanged.
- [ ] **Step 2: Run** the dispatch-test command and
  `dune build --root . test/test_hcr_migrate_order_runner && ./_build/default/test/test_hcr_migrate_order_runner`.
  Expected: compile errors (`born_name` unknown).
- [ ] **Step 3: Implement.** The first publish of a slot at or above `base_count` does not set
  `baseline_impl_hash`.
- [ ] **Step 4: Run** both commands plus `test_hcr_frames`, `test_hcr_closure_epoch` runners and
  the `hcr_closure_pin` rule. Expected: no FAIL.
- [ ] **Step 5: Commit**, message `hcr: an activation registers the functions it introduces`.

### Task 4: Patch images resolve on request (HCR ABI 6)

**Files:**
- Modify: `lib/tir/llvm_toplevel.ml` (`:2207-2240`, the `__march_init` emission),
  `lib/tir/llvm_ctx.ml` (`hr_slot_id`, `:1391`), `lib/tir/hcr_abi.ml:29`,
  `runtime/march_reload.c:203`, `runtime/march_hcr_identity.c:18`, `test/dune` (the identity
  fallback strings near `:14639`, `:14645`), `forge/lib/cmd_deploy_hot.ml` (`abi_change_note`,
  `:883-889`: a version-6 line), and every other `hcr-v5` in the tree (`grep -rn "hcr-v5\|hcr_abi"
  test/ forge/ runtime/ lib/ scripts/`)
- Test: `test/test_hot_reload.ml` (`test_compile_so_resolves_slots_by_name`, `:316`),
  `test/test_hcr_abi.ml`, `forge/test/test_reconcile.ml` (`abi_change_note`, `:693-706`)

**Interfaces:**
- Consumes: `march_dispatch_resolve_cell` (Task 2).
- Produces: a `--compile-so --hot-reload` image exports `void __march_hcr_resolve(void)`, which
  calls `march_dispatch_resolve_cell(name, cell)` for each cell; `__march_init` calls it; a call
  site reads its cell with `load atomic i32, ptr <cell> unordered, align 4`. The declaration of
  `march_dispatch_resolve_cell` goes into `ctx.preamble` only for `--compile-so --hot-reload`
  output (as `@__march_hcr_epoch` does), never into `core_items`, so no other program's IR changes.
  `runtime_abi = 6` with a comment line saying why, in the style of the entries above it.

- [ ] **Step 1: Update the tests.** In `test_compile_so_resolves_slots_by_name` assert: the IR
  contains `define void @__march_hcr_resolve()`; that function contains
  `call void @march_dispatch_resolve_cell(ptr @.hr_slotname0, ptr @.hr_slot0)`;
  `__march_init` contains `call void @__march_hcr_resolve()`; the call site contains
  `load atomic i32, ptr @.hr_slot0 unordered`; the IR contains no
  `call i32 @march_dispatch_name_to_id(` (the declaration stays: it is in every program's
  preamble). Add `resolve_cell_only_in_patches`: the base binary's IR of the same module, and the
  IR of a module compiled without `--hot-reload`, contain no `march_dispatch_resolve_cell`. Add
  `new_slot_fn_is_exported`: a function absent from the base module is `define`d without
  `internal` or `private`, and has a line in `__march_hcr_sigs`. In `test/test_hcr_abi.ml` assert
  the id starts with `march-hcr-v6;`. In `forge/test/test_reconcile.ml` assert `abi_change_note`
  for a v5 node and a v6 patch names version 6.
- [ ] **Step 2: Run.**
  `dune build --root . test/test_hot_reload.exe test/test_hcr_abi.exe forge/test/test_reconcile.exe && ./_build/default/test/test_hot_reload.exe -e && ./_build/default/test/test_hcr_abi.exe -e && ./_build/default/forge/test/test_reconcile.exe -e`.
  Expected: the new assertions fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the same command, then `scripts/run-tests.sh codegen test_jit` and
  `scripts/oracle-base.sh ir`. Expected: pass; the oracle reports no change outside fixtures
  compiled with `--hot-reload`.
- [ ] **Step 5: Commit**, message `hcr: patch images re-resolve their slot ids; HCR ABI 6`, with
  a `CHANGELOG.md` `### Changed` bullet: nodes need one restart on a base built by this toolchain
  before they accept its hot patches.

### Task 5: The reload server

**Files:**
- Modify: `runtime/march_reload.c`: `activate_items` (`:1028-1260`), `COMMIT_BATCH` (`:3139`),
  replay validation (`:1754-1779`), `slots_digest` (`:464`), `VERSIONS` (`:2410`),
  `VERSIONS_DETAIL` (`:2430`), `handle_line` (new `SLOTS`)
- Modify: `runtime/march_observe_snapshot.c:695-760`, `runtime/march_observe_debug.c:629`
  (`SOURCE`), `runtime/march_dispatch.c` (`march_trace_hit` callers: pass the display epoch)
- Modify: `runtime/march_dispatch.c`, `runtime/march_dispatch.h` (a count of distinct committed
  images: `void march_dispatch_note_image(void *handle)` called once per successful activation per
  distinct handle, and `uint64_t march_dispatch_mapped_images(void)`)
- Modify: `test/hcr_stub_so.c` (add `int64_t added_fn(void)`, a `__march_hcr_sigs` table with lines
  for `added_fn` and the existing functions, and `__march_hcr_resolve` bumping a counter the stub
  also exports through a getter function)
- Modify: `test/dune` (a `new-slots` rule beside `restore`, `:1118`)
- Modify: `specs/progress/2026-10-04-dd12-security-review.md:103-111` (the "a patch cannot bind into
  a stdlib slot" note: now enforced by the sigs-table rule, not by `ERR unknown_name` alone)
- Test: `test/test_reload_activate4.c` (a `new-slots` mode; server lifetimes are forked children
  via `run_phase`, requests go over the real socket)

**Interfaces:**
- Consumes: `march_hcr_unit.born_name` / `.resolve_fn`, `MARCH_HCR_SLOT_LIMIT` / `_ALLOC`,
  `march_dispatch_count`, `march_dispatch_base_count`, `march_dispatch_display_epoch`,
  `march_dispatch_slot_bytes`.
- Produces (wire):
  - `ACTIVATE7 <unknown name> ...`: accepted when the image's `__march_hcr_sigs` has a line for
    the name and `dlsym` finds it; the unit goes to `march_hcr_activate` with `born_name` set.
    In a batch, an item counts as `ACTIVATE7` when its `so_digest` is non-empty. Audit result
    `ok_registered`.
  - `ERR unknown_name <name>`: unchanged for `ACTIVATE` through `ACTIVATE6`, for a name with no
    sigs line, and for a missing symbol.
  - `ERR bad_migrate <name>`: a born unit with a migrate flag. `ERR duplicate_name <name>`: one
    unknown name twice in a batch. Both before anything changes.
  - `ERR slot_limit <used> <max>`, `ERR slot_alloc`: from the direct form and, unchanged, from
    `COMMIT_BATCH`.
  - `SLOTS` → `SLOTS base:<n> added:<n> max:<n> slot_bytes:<n> images:<n>` (`base` excludes the
    sentinel; `max` is the number of ids that can still be added plus `added`; `images` is
    `march_dispatch_mapped_images()`, distinct images committed since start, replay included).
  - `VERSIONS`: a born slot prints `VERSION <name> baseline (none)` then
    `VERSION <name> hot <hash>` (today the `hot` line needs a non-empty baseline,
    `runtime/march_reload.c:2421`). `ABI_QUERY` and the `STACK` line of `COMPACT` are unchanged.
  - `VERSIONS_DETAIL`, the observe snapshot, `SOURCE` and trace hits report
    `march_dispatch_display_epoch`; the snapshot's `patched` is true for a born slot.
  - The running-code digest is recomputed after a successful activation (D9).
  - Replay: an unknown name is no longer refused in the validation pass; its batch registers it
    through the same path. A batch that fails for capacity is audited `err_restore_slot_limit` /
    `err_restore_slot_alloc` and, as today, it and every later batch are dropped.

- [ ] **Step 1: Write the failing tests** (mode `new-slots`):
  - `activate7_registers`: a batch with one `ACTIVATE7` for `added_fn` answers `OK 1`; `ABI_QUERY`
    lists `added_fn` with the stub's hash and sig; `VERSIONS` has its `baseline (none)` and `hot`
    lines; `SLOTS` reports `added:1`; the audit log has `ok_registered`.
  - `older_verbs_do_not_register`: `ACTIVATE4` and `ACTIVATE6` of `added_fn` answer
    `ERR unknown_name added_fn` (direct form) and `SLOTS` still reports `added:0`.
  - `undeclared_name_does_not_register`: `ACTIVATE7` of `main` and of a name with no sigs line
    answer `ERR unknown_name`.
  - `born_unit_refusals`: `ACTIVATE7` of `added_fn` with migrate flag 1 answers
    `ERR bad_migrate added_fn`; a batch with two `ACTIVATE7` lines for `added_fn` answers
    `ERR duplicate_name added_fn` from `COMMIT_BATCH`; `SLOTS` reports `added:0` after each.
  - `images_counts_distinct_images`: one batch of two functions from `hcr_stub.so` makes `SLOTS`
    report `images:1`; a second deploy of `hcr_evil.so`'s bytes under a new digest makes it 2; a
    batch that answers `WAIT` and is retried does not add.
  - `slot_limit_through_a_batch`: in a phase whose body calls
    `march_dispatch_set_max_slots_for_test(march_dispatch_count())` before starting the server, a
    batch with one known function and `added_fn` answers `ERR slot_limit ...` from `COMMIT_BATCH`;
    the known function's `ABI_QUERY` hash is unchanged.
  - `wait_then_retry_registers`: reuse `test_epoch_model_wait_pins_drain`'s way of forcing `WAIT`;
    the batch answers `WAIT`, `SLOTS` reports `added:0`; after the pin is released the same batch
    answers OK and `VERSIONS_DETAIL` shows the born epoch, not 0.
  - `listing_covers_every_slot`: after registering, `VERSIONS`, `VERSIONS_DETAIL` and the observe
    snapshot each include `added_fn` and every base name.
  - `replay_registers`: phase 1 activates `added_fn`; phase 2 (a fresh child, same state dir)
    reports `RESTORED ... mode:replayed`, `SLOTS added:1`, and the same `base:` field in its
    `NODE_STATE` answer as phase 1.
  - `replay_capacity_failure_drops_the_suffix`: phase 2 lowers the limit before starting; the
    audit log has `err_restore_slot_limit`; the rewritten state file has no entry for `added_fn`.
- [ ] **Step 2: Run.**
  `dune build --root . test/test_reload_activate4_runner test/hcr_stub.so test/hcr_evil.so && (cd _build/default/test && ./test_reload_activate4_runner reload_keys.txt new-slots)`.
  Expected: usage error or FAIL lines (unknown mode).
- [ ] **Step 3: Implement** per D5, D9, D10. The four `i < 65536 ... break` loops become
  `for (i = 1; i < march_dispatch_count(); i++)` with `continue` on an id without a name;
  `slots_digest(0, ...)` stops at `march_dispatch_base_count()`.
- [ ] **Step 4: Run** the `new-slots` mode and the six existing modes (none, `policy` and
  `policy-all` under their `MARCH_DEPLOY_POLICY`, `restore`, `schemas-restore`, `schemas-large`),
  then `scripts/run-tests.sh stdlib`. Expected: no FAIL.
- [ ] **Step 5: Commit**, message `hcr: the reload server registers a new function on ACTIVATE7`.

### Task 6: `forge deploy hot` registers new functions

**Files:**
- Modify: `forge/lib/cmd_deploy_hot.ml` (`run` near `:1630`, `unslotted_carriers` `:251`, the verb
  choice near `:2133`, error rendering), `forge/lib/control_release.ml` (`record_hot` takes
  `?new_slots` and passes it to `run`), `forge/lib/cluster_deploy.ml` (`build_release` passes it),
  the forge CLI's flag table for `deploy hot` and `deploy`
- Modify: `test/hcr_deploy.ml` (`NO_NEW_SLOTS=1` in the environment of `deploy` and `release`, the
  harness's twin of the flag)
- Test: `forge/test/test_deploy_plan.ml`, `forge/test/test_hcr_manifest_diff.ml`,
  `forge/test/test_cluster.ml`

**Interfaces:**
- Consumes: Task 5's wire.
- Produces:

```ocaml
type activation = {
  changed        : fn_manifest list;       (* the node has a slot; hash differs *)
  registered_now : fn_manifest list;       (* no slot on the node; in manifest.slots *)
  carriers       : (string * string) list; (* (carrier, via) *)
  unreachable    : fn_manifest list;       (* no slot, not registered: ships in callers *)
}
(** [new_slots] false: the carrier path (--no-new-slots, a retry after
    ERR slot_, or a deploy that will not send ACTIVATE7).  [declared n]: the
    image's __march_hcr_sigs has a line for [n]; only those are registered. *)
val activation_set :
  new_slots:bool -> declared:(string -> bool) -> registered:(string -> bool) ->
  slot_hash:(string -> string) -> prior:manifest option -> manifest -> activation
(** The names in an image's __march_hcr_sigs table, read from the .so file. *)
val so_declared_slots : string -> (string list, string) result
val max_batch : int   (* 256, the server's MARCH_MAX_BATCH *)
```

  `run` gains `?new_slots:bool` (default true); it is forced false when the verb chosen at `:2133`
  is not `ACTIVATE7` (legacy manifest, `--no-cap-gate`). `--no-new-slots` sets it false.

- [ ] **Step 1: Write the failing tests** in `forge/test/test_deploy_plan.ml`, on the `v2`
  manifest of `test_unslotted_carriers` (`may_choose_later` new; callers `shop`, `shop_phase`):
  - `registers a new slot function`: `registered_now = [may_choose_later]`; `carriers` is
    `[("shop", "may_choose_later"); ("shop_phase", "may_choose_later")]` even when `prior` has the
    same hash for it.
  - `once registered it is an ordinary slot`: with it registered and its hash changed,
    `changed = [may_choose_later]`, `carriers = []`, `registered_now = []`.
  - `--no-new-slots is today's behaviour`: `registered_now = []`,
    `unreachable = [may_choose_later]`, carriers equal to `unslotted_carriers`' answer.
  - `a function that is not a slot is never registered`: absent from `manifest.slots`, it is
    `unreachable`.
  - `a slot the image does not declare is not registered`: in `manifest.slots` but `declared`
    false (a generated function with no emitted definition), it is `unreachable` and its callers
    are carriers.
  - `no ACTIVATE7, no registration`: `run`'s verb choice with a legacy manifest, and with
    `no_cap_gate = true`, yields `new_slots = false` (test the helper that makes the choice;
    factor it out of `run` as `chooses_activate7 : no_cap_gate:bool -> manifest -> bool`).
  - `so_declared_slots` on `test/hcr_stub.so` (built by the reload test's rule) returns the stub's
    table, including `added_fn`.
  - `a new function's caps are a widening only when new to the batch`: `compute_scoped_caps` over
    `changed @ registered_now @ carriers`, where `shop` had `IO.Console` and the new function has
    `IO.Console`, gives equal prior and new sets; with `IO.FileWrite` on the new function the new
    set has it and the prior does not.
  - `renders slot_limit`: the message for `ERR slot_limit 1048576 1048576`, node `back-1`, env
    `prod` contains `cannot register`, `Nothing was changed`, `Retrying without new slots` and
    `forge deploy --compact --env prod`.
  - `too many for one batch`: 300 changed slot functions with no registrations is `Error` whose
    text contains `one batch holds 256` and not `--no-new-slots`; 200 changed plus 60
    registrations and carriers is `Error` whose text contains `--no-new-slots`.
  In `forge/test/test_cluster.ml`:
  - `a release registers through the recorder`: `Control_release.record_hot` over a previous
    manifest without `may_choose_later` records an `ACTIVATE7` line for it and one for each
    carrier, between `BEGIN_BATCH` and `COMMIT_BATCH`; with `~new_slots:false` it records no line
    for `may_choose_later`.
  - `a full table on the cluster path`: the message forge prints for a release step that failed
    with `ERR slot_limit` contains `--no-new-slots` and `forge deploy --compact`.
- [ ] **Step 2: Run.**
  `dune build --root . forge/test/test_deploy_plan.exe forge/test/test_cluster.exe && ./_build/default/forge/test/test_deploy_plan.exe -e && ./_build/default/forge/test/test_cluster.exe -e`.
  Expected: compile error, `activation_set` unbound.
- [ ] **Step 3: Implement.** `run` builds the set with `activation_set` (with `declared` from
  `so_declared_slots` on the artifact), refuses up front past `max_batch`, prints
  `registering N new function(s): ...`, and sends items with the verb it chooses today (always
  `ACTIVATE7` when anything is registered). On an answer starting `ERR slot_` it prints the message
  and runs the node again with `new_slots = false`. With `new_slots = false` the old note is reworded:
  `N function(s) are new; they ship inside their callers (--no-new-slots)`.
- [ ] **Step 4: Run** the two executables plus `test_hcr_manifest_diff`, `test_reconcile`,
  `test_deploy_e2e`. Expected: pass.
- [ ] **Step 5: Commit**, message `forge: hot deploy registers functions new since the last
  restart`, with the `CHANGELOG.md` `### Added` bullet.

### Task 7: The planner

**Files:**
- Modify: `forge/lib/deploy_plan.ml` (`undeliverable` `:301`, `classify` `:473`, the restart
  reasons `:622-647`, `render` `:761-779`), `forge/lib/cmd_deploy.ml` (thread `--no-new-slots`,
  on both backends: the ssh path to `Cmd_deploy_hot.run`, the cluster path to
  `Cluster_deploy.build_release`)
- Modify: the existing callers of `undeliverable` without the new argument,
  `forge/test/test_deploy_plan.ml:198-201` and `forge/test/test_hcr_manifest_diff.ml:102`
- Test: `forge/test/test_deploy_plan.ml`

**Interfaces:**
- Consumes: `Cmd_deploy_hot.max_batch`.
- Produces: `undeliverable ~new_slots:bool ~slots ~changed m`; `i_new_slots : bool` in the planner
  input (false under `--no-new-slots`).

- [ ] **Step 1: Write the failing tests:**
  - `a new slot function with no slotted caller is hot`: `undeliverable ~new_slots:true
    ~slots:["host_tick"] ~changed:["orphan"]`, `orphan` in `m.slots`, is `[]`; with
    `~new_slots:false` it is `["orphan"]`.
  - `a function that is not a slot is still a restart`: `orphan` absent from `m.slots` is
    undeliverable under both.
  - `render`: the `added:` line ends `(registered at deploy)` with `i_new_slots`, and keeps today's
    text without it.
  - `more than one batch is a restart`: a build with 300 changed slot functions classifies
    `Restart` with a reason containing `one batch holds 256`.
- [ ] **Step 2: Run** `test_deploy_plan`. Expected: FAIL (label unknown).
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `test_deploy_plan`, `test_deploy_e2e`. Expected: pass.
- [ ] **Step 5: Commit**, message `forge: the deploy plan treats a new function as a hot patch`.

### Task 8: Slot usage in status, and compaction before the table fills

**Files:**
- Modify: `forge/lib/reconcile.ml:284-296` (`query_conn`, `reload_info`),
  `forge/lib/cmd_deploy_hot.ml` (status near `:2420`, `:2520`),
  `forge/lib/deploy_plan.ml` (compaction decision `:578-590`, `render` section 6). The control
  API's passthrough list is not changed: the cluster backend has no use for `SLOTS` yet, and
  changing `control_wiring.march` would change every topology app's IR.
- Test: `forge/test/test_deploy_plan.ml`, `forge/test/test_reconcile.ml`

**Interfaces:**
- Consumes: `SLOTS`.
- Produces:

```ocaml
type slot_usage = { base : int; added : int; max : int; slot_bytes : int; images : int }
val parse_slots : string -> slot_usage option
val render_slot_usage : slot_usage -> string      (* one line *)
(** added * 10 >= max * 9 *)
val slots_nearly_full : slot_usage -> bool
```

  `slots : slot_usage option` in `Reconcile.reload_info`; `l_slots` in `Deploy_plan.live`.

- [ ] **Step 1: Write the failing tests:**
  - `parse_slots "SLOTS base:412 added:37 max:1048164 slot_bytes:736 images:90"` gives the record;
    `"ERR unknown_command"` gives `None`.
  - `render_slot_usage` on it is `Slots: 412 base, 37 added; 90 patch images mapped`.
  - `slots_nearly_full` is false for it and true for `{ added = 950000; max = 1048164; ... }`.
  - `a nearly full table plans a compaction`: `classify` with one live node reporting such usage
    puts the build in `plan.compact` with a reason containing `the slot table is nearly full`.
  - `query_conn` against the test server of `test_reconcile` returns `slots = Some _` when the
    server answers `SLOTS`, `None` when it answers `ERR unknown_command`.
- [ ] **Step 2: Run** the two test executables. Expected: unbound `parse_slots`.
- [ ] **Step 3: Implement.** `forge hot-reload status` prints the line under "Patch stack:" for
  each node; `forge deploy --plan` prints it per build in section 6 when live data is available
  (the ssh backend). The cluster backend prints nothing new.
- [ ] **Step 4: Run** both executables. Expected: pass.
- [ ] **Step 5: Commit**, message `forge: status shows slot usage; a nearly full table compacts`.

### Task 9: End to end

**Files:**
- Create: `test/two_node/hot_new_slot/` (`scenario.sh`, `node_a.march`, `node_b.march`,
  `app_v2.march`, `app_v3.march`, `app_v4.march`, `node_a.expected`, `node_b.expected`), modelled
  on `test/two_node/protocol_expand_contract/`; scenarios are discovered by listing the directory
- Modify: the expected output of `test/two_node/protocol_expand_contract/`,
  `test/two_node/hcr_new_code_session/` and the `forge test --upgrade-from` fixture
  (`forge/test/fixtures/upgrade/`), wherever a deploy that adds a function now prints
  `registering` in place of the old note or a carrier line
- Test: the scenario

**Interfaces:**
- Consumes: everything above; `NO_NEW_SLOTS=1` for `hcr_deploy` (Task 6).

- [ ] **Step 1: Write the scenario**, four builds deployed in order with no restart:
  1. base: `Back.serve` answers `"v1"`; an actor `Greeter` does not exist.
  2. adds `Back.tag() = "a"` and an actor `Greeter` whose handler answers `"hi"`; `Back.serve`
     answers `"v2:" ++ Back.tag() ++ ":" ++ <Greeter's answer>`.
  3. changes only `Back.tag` to `"b"`.
  4. changes only `Greeter`'s handler to answer `"yo"`.
  Assertions: after 2 the answer is `v2:a:hi` and the deploy printed
  `registering` with `Back.tag` and `Greeter_dispatch` in the list; after 3 it is `v2:b:hi` and
  the deploy printed no `redeploying` line; after 4 it is `v2:b:yo` (a `Greeter` spawned by build
  2's code is swapped: its dispatch id named a real slot). Then kill and restart node A with no
  redeploy: the answer is still `v2:b:yo`.
- [ ] **Step 2: The carrier leg.** A second run of builds 1-4 where build 2 is deployed with
  `NO_NEW_SLOTS=1`, and node A's code spawns one long-lived `Greeter` right after deploy 2. Build
  3's deploy prints `registering` for `Back.tag` and `Greeter_dispatch` and
  `redeploying Back.serve: it carries Back.tag`, and the answer is `v2:b:hi`. After deploy 4, a
  `Greeter` spawned after deploy 3 answers `yo` and the one spawned after deploy 2 still answers
  `hi` (the documented limitation: its dispatch id was 0 at allocation). After a restart of node A
  both answer `yo`.
- [ ] **Step 3: The control-plane leg.** Builds 1-3 through `hcr_deploy release` on two nodes; both
  answer `v2:b:hi`. Then a release of build 4 to a node started with its slot limit lowered (the
  test-only `MARCH_TEST_DISPATCH_MAX_SLOTS` environment variable, read once at init, wired in Task
  2 to `march_dispatch_set_max_slots_for_test`) fails that step with a message containing
  `--no-new-slots`, and the node still answers `v2:b:hi`.
- [ ] **Step 4: Run** `scripts/two-node.sh hot_new_slot` three times, then the three scenarios
  whose expectations changed. Expected: pass each time.
- [ ] **Step 5: Sanitizers.** Run `scripts/two-node.sh hot_new_slot` with `MARCH_SANITIZE=1` in
  the Linux container recipe of the `march-debug` skill. If the harness refuses sanitizer runs for
  this scenario class (the model scenario exits 3 under `MARCH_SANITIZE`), say so in the PR and
  run instead: `test_dispatch.c` under `-fsanitize=address` and `-fsanitize=thread`, and the
  `new-slots` mode of `test_reload_activate4` built with `-fsanitize=address`. Expected: no report.
- [ ] **Step 6: Commit**, message `hcr: end-to-end scenario for functions registered at deploy`.

### Task 10: Docs, records, follow-ups

**Files:**
- Modify: `docs/hot-code-reload.md` (hand-maintained): the "When to use it" table (new row: a new
  function is a hot patch), the dispatch-slot and `undeliverable` paragraphs under "Multi-host
  deploys", "Restart durability" (replay registers; `SLOTS`), "Current limitations" (one-host
  pools; state across a restart; the control-plane limitation from the Design section), and a new
  section "What still needs a restart" carrying the cause table. Before writing each row, open the
  code it cites and confirm it. Both known limitations from the Design section go under "Current
  limitations", and the cluster backend's full-table behaviour goes beside `--no-new-slots`.
- Modify: `docs/observe.md:673` (`baseline_hash` is null for a function registered at deploy).
- Modify: `specs/hot-code-reload.md` Part 3 (D1-D7), `CHANGELOG.md`.
- Move: `specs/todos/2026-12-07-hcr-register-new-slots-at-deploy.md` to `specs/progress/` with
  `git mv`, rewritten as the completed record.
- Create: `specs/todos/2026-12-07-zero-downtime-restart-for-one-host-pools.md`,
  `specs/todos/2026-12-07-actor-state-across-a-base-image-restart.md`,
  `specs/todos/2026-12-07-restart-steps-on-the-cluster-backend.md`,
  `specs/todos/2026-12-07-compaction-trigger-without-a-deploy.md`.
- Modify: `specs/todos/2026-10-13-hcr-unload-unreachable-patch-images.md` (`SLOTS` reports
  `images:`), `.claude/skills/march-debug/SKILL.md` if it lists reload-server verbs.

- [ ] **Step 1: Write** the docs and records.
- [ ] **Step 2: Run** `scripts/check-docs.sh` and `scripts/gen-lang-docs.py`. Expected: doc-lint
  green, no diff from the generator.
- [ ] **Step 3: Run the full gate:** `scripts/run-tests.sh`, the forge test executables touched
  in Tasks 6-8, `scripts/check-runtime-sources.sh`, `scripts/check-actor-rc-stores.sh`,
  `scripts/oracle-base.sh ir`. Put the pass counts in the PR description.
- [ ] **Step 4: Commit**, message `docs: functions new since the last restart deploy hot`.

---

## Review findings and where they went

| Finding (revision 1) | Resolution |
|---|---|
| Extending `COMPACT`'s `STACK` line breaks forge's parser | `STACK` unchanged; images are reported by `SLOTS` (Task 5, 8) |
| Control-plane path cannot discover features per node | No discovery: ABI 6 (D6). The recorder path is tested in Task 6 and Task 9 |
| `ERR slot_*` rewritten by `COMMIT_BATCH` | Passed through (D10, Task 5) |
| A vacant slot reaches the actor loop and work entries as NULL | No vacant named slot exists (D3, Task 3) |
| "Born in this batch" lost on a retry | Registration happens only on success, so a retry is a first attempt (D3; tests in Tasks 3, 5) |
| Replay's validation pass refuses born names; env switch and downgrade truncate the stack | Validation no longer refuses them (Task 5); the env switch is gone; a runtime of another ABI already refuses the stack by identity |
| Capability text contradicted `compute_scoped_caps` | D8 rewritten to match the code; pinned in Task 6 |
| Registration on verbs with no digest or cap root | `ACTIVATE7` only (D5) |
| A patch could create a slot for a stdlib name | Only names in the patch's sigs table (D5); review note updated (Task 5) |
| Writer model wrong | D2 rewritten around `g_req_lock` |
| Observe snapshot iterator missed; epoch 0 and `patched` shown for born slots | Task 5; `march_dispatch_display_epoch` (Task 3) |
| ` born:` suffix and vacant `SLOT` lines misparsed | `ABI_QUERY` unchanged; no vacant slots |
| `MARCH_MAX_BATCH` | Refused up front by forge, a restart in the planner (Tasks 6, 7) |
| `__march_init` mutates cells in a live image | Atomic cells and a separate resolve entry point (D7, Task 4) |
| Zero-downtime and UX sections overstated | Both rewritten from the code |
| Tests that pass without the feature; wrong commands; missing files | Tasks 3, 4, 5, 9 rewritten; commands run the binaries directly |
| Base-path gate and late measurement | D1 states the gate; measured in Task 2 |

## Second review (revision 2) and where it went

| Finding | Resolution |
|---|---|
| `--no-cap-gate` and legacy manifests send `ACTIVATE3`, which would fail a registering batch | D7a; `chooses_activate7` and its test (Task 6) |
| Forge's `# slots` set is not the server's sigs-table set | D7a; `so_declared_slots`, `declared` in `activation_set` (Task 6) |
| `images:` counted handle releases, not images | `march_dispatch_mapped_images` and its test (Task 5) |
| Task 4 asserted the absence of a declaration every program has; a new core declaration would change all IR | Assertion narrowed to the call; declaration via `ctx.preamble` only; `resolve_cell_only_in_patches` (Task 4) |
| Step 1b skipped handle, `on_stop_fn`, `keep_for_older`; pre-checks would see slot 0 | D3; Task 3 order and two tests |
| No per-node carrier retry on the cluster backend; flag not threaded there | D10, UX table; `record_hot ?new_slots` (Task 6, 7); Task 9 step 3 |
| Earlier images' closures and actors keep private copies | Known limitations; Task 9 step 2 asserts it |
| Verb of a staged item; migrate flags on a born unit; duplicate names | D5; `ERR bad_migrate`, `ERR duplicate_name` (Task 5) |
| `undeliverable` callers in two test files | Task 7 file list |
| `abi_change_note` and identity fallback strings | D6; Task 4 file list and test |
| A forge `VERSIONS` test already passed | Dropped; the server-side `hot` line is tested in Task 5 |
| `max_batch` message suggested `--no-new-slots` when it cannot help | UX table; Task 6 test |
| D9 changed nothing; running-code digest goes stale | D9 rewritten; recomputed after activation (Task 5) |
| Base-digest test reinvented `NODE_STATE base:` | Task 5 uses `NODE_STATE` |
| `SOURCE` and trace showed epoch 0 | D4; Task 5 files |
| A born slot keeps one ring entry for life | Stated in D4 |
| `SLOTS` passthrough unused and changes topology IR | Dropped (Task 8) |
| `hcr_closure_pin` shim struct already stale | Task 3: include the header |
| "Nothing after staging can fail" overstated | "What exists today" and D3 reworded (fail-stops) |
| `/tmp` path in Task 2 | Scratchpad |

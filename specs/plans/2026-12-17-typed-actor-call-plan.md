# Typed `Actor.call` Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `Actor.call(pid, Add(5), 1000)` delivers its payload, returns `Result(T, String)` with `T` taken from the handler's `Reply(T)` parameter, and a caller whose reply will never come gets a prompt, specific error.

**Architecture:** A handler whose first parameter is `Reply(T)` registers a constructor of type `Request(<Actor>_Msg, T)` without that parameter; `Reply` and `Request` are builtin always-linear types, so the existing linearity checker enforces reply-exactly-once. The call message is the handler's own message with field 0 reserved for the reply channel. A runtime table of open calls, keyed by correlation id and recording which actor holds each channel, lets actor death, a dropped message and `Actor.abandon` answer the caller at once.

**Tech Stack:** OCaml 5.5.1 (typechecker, TIR lowering, interpreter), C runtime, March stdlib, Alcotest, golden fixtures.

**Spec:** `specs/2026-12-15-typed-actor-call-design.md`. Planning and an independent review (2026-12-17) found seven places where the code contradicts it; they are listed under "Deviations from the spec" and Task 1 writes them back into the spec.

## Global Constraints

- Build and test from the worktree with `--root .` and explicit targets (`dune build --root . bin/main.exe test/run_compiler.exe`); never a targetless `dune build`. Run suites through `scripts/run-tests.sh` with a private `HOME` and `TMPDIR`.
- After editing `runtime/*.c`, build a target that restages the runtime (add `runtime/march_runtime.c` to the `dune build` target list) and confirm with `cmp runtime/march_runtime.c _build/default/runtime/march_runtime.c`. Also build and run `test/test_scheduler_runner` (`test/dune:205`), which links `march_scheduler.c` without `march_runtime.c`: any new symbol the scheduler calls needs a `__attribute__((weak))` no-op beside the existing ones at `runtime/march_scheduler.c:2621`.
- Stage files by name. Never `git add -A` / `git add .`. No attribution lines in commits or PR bodies.
- Every commit that lands user-visible behaviour adds a `CHANGELOG.md` bullet under `## [Unreleased]`, and moves or files the matching `specs/todos/` / `specs/progress/` entry.
- Language reference edits go in `specs/lang/`, then `scripts/gen-lang-docs.py`, and both are committed. Never hand-edit `docs/actors.md`.
- A new `test/native/*.march` fixture needs: a `test/dune` rule with `(source_tree ../stdlib)` and `(glob_files ../runtime/*.c) (glob_files ../runtime/*.h)` deps, and a regenerated `test/refine_audit/corpus.baseline` (`UPDATE_SNAPSHOTS=1 ./_build/default/test/test_refinecheck.exe -e 'audit-baseline'`). Never run `march --compile` with cwd `test/native/`, and delete any `test/native/*.ll` a manual compile leaves.
- **Interpreter fixtures.** The interpreter runs `task_spawn` thunks eagerly (`lib/eval/eval.ml:3608`) and answers `Actor.call` after one synchronous scheduler pass, so it cannot park a caller while another task kills, sleeps or replies later. A fixture that needs concurrency is compiled-only, with a `test/dune` comment saying so. Interpreter coverage for the same behaviour comes from an in-pass variant: an actor handler, not a task, does the `kill`/`cast`.
- A new diagnostic slug needs three edits in `lib/errors/code.ml` (constant, `all`, `category_table` under "ACTOR"), a page `specs/lang/errors/<slug>.md` whose first ```` ```march ```` block reproduces it, then `scripts/seed-error-corpus.sh` and `UPDATE_ERRORS=1 ./_build/default/test/run_errors.exe -e`.
- Typing-corpus cases share one numbering pool across `accept/` and `reject/` (`specs/lang/types/INDEX.md` line 1); this plan uses t467-t480. Every new `reject/` case must be mirrored in march-language/march-lean after merge (INDEX "Two-repo rule").
- Exact caller-visible strings (asserted byte for byte; "both" means interpreter and compiled):
  - `Err("abandoned: <reason>")` after `Actor.abandon(reply_to, reason)` (both)
  - `Err("actor died")` when the actor holding the channel dies (both)
  - `Err("abandoned")` when a live actor's channel, or a message carrying it, is freed unanswered (compiled only; Deviation 5)
  - `Err("actor not alive")`, `Err("actor not found")`, and the two timeout strings (`"no reply (timeout or unhandled Call)"` compiled, `"call timed out"` interpreted) stay exactly as they are. Fixtures that hit a timeout print `timeout` for any `Err`, as `test/native/actor_call_late_reply.march` does.
- Names fixed by this plan: user-facing types `Reply(a)` and `Request(m, a)`, held internally as `Actor.Reply` and `Actor.Request` (Task 6); builtins `actor_call`, `actor_call_untyped`, `actor_reply`, `actor_reply_untyped`, `actor_abandon`, `actor_reply_retain`; stdlib `Actor.call`, `Actor.call_untyped`, `Actor.reply`, `Actor.reply_untyped`, `Actor.ack`, `Actor.abandon`; slugs `call_sent_as_cast`, `call_not_a_request`, `reply_misplaced`, `reply_untyped_rename`; runtime tag `MARCH_REPLY_REF_TAG` (-13), envelope tag `MARCH_CALL_ERR_TAG` (`0x00CA11EE`).

## Deviations from the spec

1. **The dropped-channel backstop is an open-call table, not a free hook alone.** A message freed from a dead actor's mailbox is freed without its fields (`march_actor_msg_dispose` → `march_decrc`, `runtime/march_runtime.c:9544`), a supervised actor that panics never releases its state or the message it was running (`:7738`, `:7774`), and the reply-ref's tag is positive so no free path inspects it (`:688`). The runtime keeps `corr → (caller pid, holder pid, tracked)` for every open call. Reply, abandon and timeout close the entry; the death sweep, the message-dispose path and a free hook fail it.
2. **A forwarded `Reply` goes in a non-first handler parameter** (`on Work(n : Int, r : Reply(Int))`), because a first `Reply(T)` parameter makes the handler a call handler.
3. **`Request(m, a)` is always-linear.** The runtime cannot copy a shared message (it does not know which fields are pointers), so a request is used exactly once.
4. **`check_send_target` runs only for the `send` keyword today** (`lib/typecheck/typecheck.ml:5425`). Task 7 calls it from the call check as well.
5. **`Err("abandoned")` exists only in compiled code.** The interpreter has no free event; there an untyped drop is today's timeout. Typed code cannot drop a channel.
6. **Untyped code needs a second rename, and `forge fix` does both.** Giving `actor_reply` the type `(Reply(a), a) -> Unit` makes an un-annotated `reply_to` infer `Reply(_)` and become linear, so an untyped handler that replies on only some paths, or captures the channel in a closure, stops compiling. Untyped handlers therefore call `Actor.reply_untyped` (unchanged behaviour). One `forge fix` run migrates a project with no hand edits: the call site's `call_not_a_request` error renames `Actor.call` to `Actor.call_untyped`, and every un-annotated handler parameter passed to `Actor.reply` gets a `reply_untyped_rename` diagnostic whose fix renames that handler's `Actor.reply` calls to `Actor.reply_untyped`. It is an error where the handler no longer compiles (linearity) and a hint where it still does, so a clean build stays quiet. The spec's staged warning applies to `reply_untyped` instead.
7. **A `Reply` may only travel as a direct field of a message sent with `send` or `Actor.cast`.** The runtime updates a channel's holder only on those paths, so the checker rejects a `Reply` anywhere else: inside a tuple, record, variant or nominal type, in a `send_after` message, a spawn argument, a call payload, or a reply value.

Two smaller corrections to the spec's examples: `{ state with waiter: Some(reply_to) }` is rejected unless the old `state.waiter` is consumed first (`specs/lang/linear-types.md:281`); and `LinearMap` has no pop-oldest and iterates in hash order (`stdlib/linear_map.march:46`), so a FIFO of waiters keeps `head` and `tail` counters next to the map.

## Review Focus

1. A caller times out, then the handler replies late: the late reply is dropped and the caller's next call gets its own answer (existing `test/native/actor_call_late_reply`, rerun after Task 2).
2. The actor holding a forwarded channel dies while the original target is alive: `Err("actor died")`, not a timeout (Task 10, `typed_call_forward_holder_dies`).
3. The original target dies after forwarding the channel to a live actor that then replies: `Ok`, not `Err("actor died")` (Task 10, `typed_call_forward_target_dies`).
4. An actor is killed while idle with a caller's channel stored in its state: `Err("actor died")`, not `Err("abandoned")` (Task 4, `call_died_held_in_state`).
5. `Actor.inspect_state`, which shares the reply path, keeps working (Task 2, the existing inspect tests).
6. A downstream project written against today's API is migrated by one `forge fix` run, across files, with no hand edits, and then builds and behaves as before (Task 11, `test_fix_migrates_untyped_actor_call`).

## File Structure

| File | Responsibility in this change |
|---|---|
| `runtime/march_runtime.c`, `.h` | Open-call table; error envelope; `march_actor_abandon`; `march_actor_call_req`; death sweep; teardown flag; reply-slot table; dispose fails carried channels |
| `runtime/march_scheduler.c` | Call the death sweep from `sched_reap_dead` (weak fallback) |
| `lib/eval/eval_runtime.ml`, `eval_builtins.ml`, `eval.ml`, `bin/main.ml` | Interpreter mirror; message-tag hook maps `Request(m, _)` to `m` |
| `lib/typecheck/typecheck_env.ml` | `ci_reply`; `Actor.Reply`, `Actor.Request` always-linear |
| `lib/typecheck/typecheck.ml` | `register_actor_ctors` (all three registration sites); call-site and placement checks |
| `lib/typecheck/typecheck_unify.ml` | `instantiate_ctor` returns `Request(m, T)` for a call constructor |
| `lib/typecheck/typecheck_builtins.ml` | Builtin types; `Reply` / `Request` names |
| `lib/tir/lower_actor.ml`, `lower_expr.ml`, `lower_types.ml`, `kind.ml` | Field-0 slot at construction; `Request` lowers as its message type; `Reply` is a boxed, counted pointer |
| `lib/tir/llvm_builtins.ml`, `llvm_emit.ml`, `llvm_emit_alloc.ml`, `borrow.ml`, `defun.ml`, `purity.ml`, `alloc_contract.ml`, `builtin_name.ml(i)`, `lib/typecheck/capture.ml`, `lib/refinecheck/refine_term.ml`, `lib/jit/shell_ident.ml` | Builtin tables for the new names |
| `stdlib/actor.march` | `call`, `call_untyped`, `reply`, `reply_untyped`, `ack`, `abandon`; header rewrite |
| `stdlib/node_queue.march`, `stdlib/session_node.march` | Waiters in `LinearMap` / `Option(Reply)` |
| `test/test_typecheck_send.ml`, `specs/lang/types/`, `test/errors/`, `test/native/`, `test/dune`, `test/test_codegen.ml`, `test/snapshots/` | Tests |
| `specs/lang/actors.md`, `specs/lang/linear-types.md`, `specs/lang/errors/*.md`, `docs/overload-resilience.md`, `docs/stdlib.md`, `.claude/skills/march-lang/SKILL.md` | Docs |

PR 1 and PR 2 ship in the same release, so `Actor.abandon` and `Actor.ack` never appear in released untyped code and the migration fix only has to rename `Actor.reply`. Four pull requests, each green on its own, and every commit green inside them: **PR 1** = Tasks 1-4 (runtime backstop, useful to today's calls), **PR 2** = Tasks 5-11 (untyped rename first, then the typed surface end to end), **PR 3** = Tasks 12-14 (stdlib rewrites, migration, docs), **PR 4** = Task 15 (hardening). Task 16 files the follow-up releases.

---

## PR 1: prompt errors for calls that will never be answered

### Task 1: Write the deviations into the spec

**Files:** Modify `specs/2026-12-15-typed-actor-call-design.md`

- [ ] **Step 1:** Rewrite "A channel that is dropped anyway" as Deviation 1 (keep the "What the caller sees" table; mark the `"abandoned"` row compiled-only per Deviation 5). Replace the forward example per Deviation 2. Replace "if the message is shared, it copies first" with Deviation 3. Rewrite "Compatibility" per Deviation 6, and add Deviation 7 to "The reply channel is linear". Fix the two examples under "smaller corrections". Add decision 9 under "Decisions": "Planning and review (2026-12-17) changed the backstop, the migration and the channel's allowed positions; see the plan."
- [ ] **Step 2:** Run `scripts/check-docs.sh`. Expected: no new failures.
- [ ] **Step 3:** Commit `specs: typed Actor.call design: open-call table, linear Request, reply_untyped, channel placement`.

### Task 2: Open-call table and error envelope (compiled runtime)

**Files:**
- Modify: `runtime/march_runtime.c` (`march_actor_call` `:11191`, `actor_call_wait` `:11084`, `march_actor_call_unwrap` `:11023`, `march_actor_reply` `:11317`, `march_actor_reply_retain` `:11310`, `march_actor_inspect` `:11555`, `march_actor_msg_dispose` `:9544`, `march_run_resource_dtor_slow` `:619`, `rc_mark` `:818`), `runtime/march_runtime.h`
- Test: `test/native/call_abandoned_untyped.march`, `test/native/call_dropped_by_mailbox_limit.march`, each with `.expected` and a compiled-only `test/dune` rule (Deviation 5)

**Interfaces (C, `static` unless noted):**
- `void open_call_add(int64_t corr, int64_t caller_pid, int64_t holder_pid);` holder is the target's **proc pid** (`gt->pid`), recorded inside the existing `march_reclaim_enter`/`exit` section before the send.
- `int open_call_close(int64_t corr, int64_t *caller_pid_out);` 1 and removes the entry if open, else 0.
- `void open_call_set_holder(int64_t corr, int64_t holder_pid);` no-op if closed.
- `void open_call_untrack(int64_t corr);` the death sweep skips an untracked entry.
- `void open_call_fail(int64_t corr, const char *reason);` closes the entry and, if it was open, sends the caller a `MARCH_CALL_ERR_TAG` envelope (field 0 = corr, field 1 = a march string) with `march_sched_send_unlimited`, never `march_sched_send` (a limited mailbox could drop it, and a BLOCK policy could park inside a free).
- `void march_open_calls_actor_died(int64_t pid);` (exported) fails every tracked entry held by `pid` with `"actor died"`. Returns at once when the table is empty.
- `void march_open_calls_reset(void);` (exported) cleared on scheduler re-init (REPL/JIT), where pids restart.
- The table is a mutex-protected open-addressed hash keyed by corr. `open_call_fail` copies what it needs, releases the mutex, then sends.

- [ ] **Step 1: Write the failing fixtures.**
  - `call_abandoned_untyped`: an actor with `on Ask(reply_to)` that returns `state` without replying; `main` calls `Actor.call(pid, AskReq, 5000)` and prints the `Err` text and `fast` if it took under 1000 ms. Expected: `abandoned` / `fast`.
  - `call_dropped_by_mailbox_limit`: an actor declared with a one-message `DROP_NEW` mailbox, busy in a 300 ms handler, with a second message already queued; the call is dropped at enqueue. Expected: `abandoned` / `fast`.
- [ ] **Step 2:** `dune build --root . --force test/native_call_abandoned_untyped.out test/native_call_dropped_by_mailbox_limit.out`. Expected: both diffs fail with the timeout string after 5 s.
- [ ] **Step 3: Implement.**
  - Reply-refs get `MARCH_REPLY_REF_TAG` (-13) in `march_actor_call` and `march_actor_inspect`; the ref's field 1 stores the corr tagged (`(corr << 1) | 1`). Update the tag tests at `:11312` and `:11319`; `:11024` stays on the envelope tag. Add the ref tag to `rc_mark`'s never-immortal list.
  - `march_actor_call` and `march_actor_inspect` call `open_call_add`. `march_actor_call` checks `march_sched_send`'s result: on a dead target, `open_call_close` and return `"actor not alive"`.
  - `march_actor_reply`: `if (!open_call_close(corr, &caller)) { march_decrc(result); march_decrc(ref_ptr); return; }` before building the envelope, so a second reply and a reply after timeout are dropped. Inspect answers pass because inspect registered its corr.
  - `march_actor_reply_retain`: `open_call_untrack(corr)` (the ref may now be sent anywhere; see Task 4).
  - `actor_call_wait`: every timeout exit calls `open_call_close(corr, NULL)`. `march_actor_call_unwrap` gains a result for a `MARCH_CALL_ERR_TAG` envelope with a matching corr, returned as `mk_err` of its string.
  - Free hook: a `MARCH_REPLY_REF_TAG` case in `march_run_resource_dtor_slow` calls `open_call_fail(corr, "abandoned")`.
  - Mark every message `march_actor_call` builds as carrying a reply channel in field 0, with a flag in the header's `pad` word (confirm first that `pad` is 0 and unread for message cells; an actor *struct* uses it for its shape id). `march_actor_msg_dispose`: before the shallow free, if the flag is set, `open_call_fail(corr of field 0, "abandoned")`. This covers DROP_NEW, DROP_OLD eviction and the death drain. Task 9 sets the same flag in `march_actor_call_req`; Task 10 adds the reply-slot mask to the same check.
- [ ] **Step 4:** Rebuild with the runtime restaged and rerun Step 2. Expected: both pass. (An unused untyped `reply_to` is released by Perceus: `--dump-tir` shows `dec_rc $Ask_reply_to`.)
- [ ] **Step 5:** Run `scripts/run-tests.sh codegen stdlib test_jit`, the existing `actor_call_late_reply`, `actor_call_timeout` and inspect fixtures, `test/test_scheduler_runner`, and `scripts/check-actor-rc-stores.sh`. Expected: all pass.
- [ ] **Step 6:** Regenerate the refine-audit baseline. Add a CHANGELOG `### Changed` bullet ("a call whose request is dropped returns at once instead of timing out"). Commit `runtime: open-call table; a dropped call request tells its caller`.

### Task 3: `Actor.abandon` (both backends)

**Files:**
- Modify: `runtime/march_runtime.c`, `.h`; `lib/eval/eval_runtime.ml`, `lib/eval/eval_builtins.ml:5345-5433`; `stdlib/actor.march`; builtin tables: `lib/typecheck/typecheck_builtins.ml:1559`, `lib/tir/llvm_builtins.ml:677` and `:1974`, `lib/tir/llvm_emit.ml:1049` and `:2187`, `lib/tir/defun.ml:176`, `lib/tir/purity.ml:51`, `lib/tir/borrow.ml:791`, `lib/tir/alloc_contract.ml:211`, `lib/tir/builtin_name.ml(i)`, `test/test_codegen.ml` (preamble golden near `:20458`)
- Test: `test/native/call_abandon_reason.march` + `.expected`, interpreter and compiled rules

**Interfaces:**
- C: `void march_actor_abandon(void *ref_ptr, void *reason);` consumes both; `open_call_fail(corr, "abandoned: " ++ reason)`, then releases the ref. Emitted like `actor_reply` (both arguments coerced to `ptr`).
- Builtin `actor_abandon : (a, String) -> Unit` (Task 6 tightens `a`).
- Stdlib: `fn abandon(reply_to, reason : String) do actor_abandon(reply_to, reason) end`, with a doc string and example.
- Interpreter (`eval_runtime.ml`): reply refs become `VCon ("$reply", [VInt id])`; `open_calls : (int, int * bool) Hashtbl.t` maps ref id to (holder pid, tracked); `call_failures : (int, string) Hashtbl.t`. `actor_call` adds to `open_calls` and, after its scheduler pass, returns `Err` of a `call_failures` entry before today's logic. `actor_reply` ignores a ref not in `open_calls`. `actor_reply_retain` sets tracked = false.

- [ ] **Step 1: Write the fixture** `call_abandon_reason`: handler `on Ask(reply_to)` does `Actor.abandon(reply_to, "busy")`; the caller prints the `Err`. Expected `abandoned: busy`.
- [ ] **Step 2:** Build both `.out` targets. Expected: typecheck failure (`abandon` unbound).
- [ ] **Step 3: Implement** the interfaces.
- [ ] **Step 4:** Rerun Step 2. Expected: both pass. Regenerate the refine-audit baseline and add `declare void @march_actor_abandon(ptr %ref, ptr %reason)` to the preamble golden.
- [ ] **Step 5:** Run `scripts/run-tests.sh eval codegen stdlib stdlib_march errors`. Expected: pass.
- [ ] **Step 6:** CHANGELOG `### Added` bullet. Commit `actors: Actor.abandon(reply_to, reason)`.

### Task 4: `Err("actor died")` (both backends)

**Files:**
- Modify: `runtime/march_scheduler.c` (`sched_reap_dead` `:3158`, weak fallback near `:2621`), `runtime/march_runtime.c` (`actor_green_thread`'s `stopped:` block near `:8066`; crash trap `:7708-7777`); `lib/eval/eval_runtime.ml` (`crash_actor_with_reason` `:1563`), `lib/eval/eval.ml` (`shutdown_actor_pid` `:4098`)
- Test: `test/native/call_died_killed.march`, `call_died_queued.march`, `call_died_held_in_state.march` (compiled-only); `call_died_in_pass.march`, `call_died_supervised_panic.march` (both backends)

**Interfaces:**
- `sched_reap_dead` calls `march_open_calls_actor_died(p->pid)` after the mailbox drain block (`march_scheduler.c:3251-3278`), only when `p->actor` is set. A weak no-op `march_open_calls_actor_died` in `march_scheduler.c` keeps `test_scheduler_runner` linking.
- Teardown flag: `static _Thread_local int64_t tl_dying_actor_pid;` set to the actor's proc pid around `drop(actor)` in the `stopped:` block and around the crash trap's release; `open_call_fail` called from the free hook reports `"actor died"` instead of `"abandoned"` when the entry's holder equals `tl_dying_actor_pid`.
- Interpreter: `crash_actor_with_reason` and `shutdown_actor_pid` call `open_calls_actor_died pid`, which moves every tracked `open_calls` entry held by `pid` to `call_failures` as `"actor died"`.

- [ ] **Step 1: Write the fixtures.**
  - `call_died_killed` (compiled-only): handler `on Ask(reply_to)` blocks in `receive()`; a task kills the actor after 50 ms; the caller (5 s timeout) prints the `Err`. Expected `actor died`.
  - `call_died_queued` (compiled-only): the actor is in a 300 ms handler, the call queued behind it, the actor killed at 50 ms. Expected `actor died`.
  - `call_died_held_in_state` (compiled-only): `on Ask(reply_to)` stores the untyped ref in a state field (`{ state with waiter: Some(reply_to) }`, no `actor_reply_retain`, so the call stays tracked) and returns; a task kills the idle actor at 50 ms. Expected `actor died`, not `abandoned`. This pins the teardown flag.
  - `call_died_in_pass` (both): actor `Target` whose `on Ask(reply_to)` stores the ref in state as above and casts `Die()` to a `Killer` actor; `Killer`'s `on Die()` kills `Target`. Expected `actor died` on both backends.
  - `call_died_supervised_panic` (both), shaped like `test/native/actor_registry_restart.march`: a supervised child; `main` casts `Arm()`, then calls `Ask` (the armed handler panics), prints the `Err`; after `run_until_idle()` it fetches the restarted child's pid with `get_actor_field(boss, …)` and `Actor.pid_from_int`, calls `Ask` again and prints the reply `7`. Expected `actor died` / `7`.
- [ ] **Step 2:** Build every `.out`. Expected: each shows a timeout string (or `abandoned` for `call_died_held_in_state`).
- [ ] **Step 3: Implement** the sweep, the weak fallback, the teardown flag and the interpreter mirror.
- [ ] **Step 4:** Rerun Step 2. Expected: all pass. If `call_died_supervised_panic` times out on compiled code only, the panic path did not reach `sched_reap_dead`: call the sweep from the crash trap as well.
- [ ] **Step 5:** Run `scripts/run-tests.sh codegen stdlib eval`, `test/test_scheduler_runner`, and every scenario from `scripts/two-node.sh --list`. Expected: pass.
- [ ] **Step 6:** CHANGELOG `### Changed` bullet: a call whose target dies returns `Err("actor died")` instead of timing out; a reply ref kept with `actor_reply_retain` still times out. Commit `actors: a call whose holder dies returns Err("actor died")`. Open PR 1.

---

## PR 2: the typed surface

### Task 5: Rename the untyped form at every site (no behaviour change)

**Files:**
- Modify: `stdlib/actor.march`; builtin tables (as Task 3's list) for `actor_call_untyped` and `actor_reply_untyped`; every untyped call and reply site: `stdlib/` 3, `share/march/actor.march`, `examples/gpu_spike/async_buffers.march`, `bench/` 7, `test/native/` 31, `test/stdlib/` 1, `test/cap_conformance/` 6, `test/cap_mock/` 1, `test/dep_grants/` 5, `test/two_node/hot_new_slot/` 3, `test/errors/linear_used_twice_{4,5}.march`, `specs/lang/types/{accept/t151,reject/t162,reject/t163}`, and the embedded sources in `test/test_auth_rt.ml:711`, `test_codegen.ml:14266`, `test_eval.ml:4086`, `test_jit.ml:1389`, `test_stdlib_suite.ml:6653`, `test_refine_two_state.ml:81,148`, `test_refinecheck.ml:26466`

**Interfaces:**
- Builtins `actor_call_untyped : (Pid(a), b, Int) -> Result(c, String)` and `actor_reply_untyped : (a, b) -> Unit`, identical in type and runtime symbol to today's `actor_call` / `actor_reply` (rows pointing at `march_actor_call` / `march_actor_reply`).
- Stdlib `fn call_untyped(pid, msg, timeout_ms)` and `fn reply_untyped(reply_to, result)`.

- [ ] **Step 1:** List the sites: `git grep -n -E 'Actor\.(call|reply)\(|actor_(call|reply)\(' -- '*.march' '*.ml' ':!stdlib/actor.march'`. Record the count in the commit message.
- [ ] **Step 2:** Add the builtins and wrappers. Rename every call site to `call_untyped` and every reply in a handler reached by an untyped call to `reply_untyped`. Leave `test_refine_two_state.ml`'s `reply_to : Pid(Int)` annotations for Task 11.
- [ ] **Step 3:** Run the full `scripts/run-tests.sh`, `scripts/run-tests.sh refinecheck lsp`, and the two-node scenarios. Expected: all green, no `.expected` file changed.
- [ ] **Step 4:** Commit `actors: add Actor.call_untyped / reply_untyped; use them at every existing site`.

### Task 6: `Reply` and `Request` types; call constructors

**Files:**
- Modify: `lib/typecheck/typecheck_env.ml:94` (`ctor_info`), `:939` (`always_linear_types`), `:1375` (`resolves_always_linear`); every `ctor_info` literal (23 sites in `typecheck.ml`, `typecheck_env.ml`, `typecheck_builtins.ml`, `lib/repl/repl.ml`); `lib/typecheck/typecheck.ml:8661` (`register_actor_ctors`) and the two inline copies of its body at `:14252-14275` and `:15079-15100`; `lib/typecheck/typecheck_unify.ml:1527`; `lib/typecheck/typecheck_builtins.ml:1553-1561`; `stdlib/actor.march`
- Test: `test/test_typecheck_send.ml`; `specs/lang/types/accept/` and `reject/` t467-t478; `INDEX.md` counts

**Interfaces:**
- Type identity: the builtin types are `TCon ("Actor.Reply", [a])` and `TCon ("Actor.Request", [m; a])`, printed `Reply(a)` / `Request(m, a)`. The surface name `Reply` resolves to `Actor.Reply` unless a type named `Reply` is declared or imported in scope, in which case `Actor.Reply(T)` is required. Users never write `Request`. `always_linear_types` gains the two qualified names only; check that `resolves_always_linear` never matches the bare `Request` (so `Http.Request` stays unrestricted).
- `ci_reply : Ast.ty option` on `ctor_info`: `Some t` iff the handler's first parameter is annotated `Reply(t)`.
- `register_actor_ctors`: for `Some t`, `ci_arg_tys` omits the first parameter; placeholders keep the original indices (`$p1_Add`). The two pre-pass sites call `register_actor_ctors` instead of repeating it.
- `instantiate_ctor`: for `ci_reply = Some t`, the result is `TCon ("Actor.Request", [TCon (ci.ci_type, []); <t instantiated>])`.
- Builtin types: `actor_call : (Pid(s), Request(m, a), Int) -> Result(a, String)`; `actor_reply : (Reply(a), a) -> Unit`; `actor_abandon : (Reply(a), String) -> Unit`. `actor_reply_retain` stays `a -> a` (untyped only).
- Stdlib: `Actor.call` now wraps the typed `actor_call`; `fn ack(reply_to) do actor_reply(reply_to, ()) end`.

- [ ] **Step 1: Write the failing tests** in `test/test_typecheck_send.ml` (the file's existing accept / expect-error helpers), with `actor Counter` declaring `on Add(reply_to : Reply(Int), n : Int)` and `on Get(reply_to : Reply(Int))`:

| Case | Source | Expect |
|---|---|---|
| `typed_call_ok` | `match Actor.call(pid, Add(5), 1000) do Ok(n) -> n + 1 Err(_) -> 0 end` | accepted |
| `typed_call_both_spellings` | `Actor.call(pid, Get, 1000)` and `Actor.call(pid, Get(), 1000)` | accepted |
| `typed_call_result_type` | `Ok(s) -> "x" ++ s` | error naming `Int` and `String` |
| `typed_call_payload_type` | `Actor.call(pid, Add("x"), 1000)` | error at the argument |
| `typed_call_arity` | `Actor.call(pid, Add, 1000)` | `constructor_arity` |
| `typed_reply_value_type` | `Actor.reply(reply_to, "five")` in `Add` | error naming `Int` and `String` |
| `typed_reply_swapped` | `Actor.reply(state.count, reply_to)` | error: `Int` is not a `Reply` |
| `reply_never_used` | one branch returns `state` without replying | `linear_never_used` naming `reply_to` |
| `reply_used_twice` | two `Actor.reply(reply_to, _)` | `linear_used_twice` naming `reply_to` |
| `reply_abandon_ok` | `Actor.abandon(reply_to, "no")` on the other branch | accepted |
| `reply_stored_ok` | state `{ waiter : Option(Reply(Int)) }`; the handler first consumes the old `state.waiter` with a helper that abandons a `Some`, then returns `{ state with waiter: Some(reply_to) }` | accepted |
| `reply_in_closure` | `fn v -> Actor.reply(reply_to, v)` | `linear_captured` |
| `request_never_used` | `let r = Add(5)` then nothing | `linear_never_used` naming `r` |
| `http_request_not_linear` | a function reading an `Http.Request` value three times | accepted |
| `user_type_named_reply` | a module declaring `type Reply = Reply(Int)`, using a value twice; and `channel.march`'s `Reply(...)` constructor in a match | accepted |
| `untyped_handler_unchanged` | `on Old(reply_to) do if c do Actor.reply_untyped(reply_to, 1) else () end state end`, called with `Actor.call_untyped` | accepted |
| `inferred_reply_has_fix` | the same handler using `Actor.reply` | one `reply_untyped_rename` error (not a separate linearity error) whose fix renames the call to `Actor.reply_untyped` |
| `inferred_reply_once_hint` | `on Old(reply_to) do Actor.reply(reply_to, 1) state end` | accepted, with one `reply_untyped_rename` hint and the same fix |

Add the accepted programs as `accept/` t467-t472 and the rejected ones as `reject/` t473-t478; update the INDEX counts.

- [ ] **Step 2:** `scripts/run-tests.sh compiler`. Expected: the new cases fail (`Reply` unknown).
- [ ] **Step 3: Implement** the interfaces, and the `reply_untyped_rename` diagnostic (new slug: `code.ml` entries, `specs/lang/errors/reply_untyped_rename.md`, seeded `test/errors/` cases). After a handler is checked, for each parameter with no annotation whose type resolved to `Actor.Reply`: emit one diagnostic at the parameter, carrying an `Err.FMulti` of `FReplace`s that turn every `Actor.reply(` / `actor_reply(` applied to that parameter into `Actor.reply_untyped(` / `actor_reply_untyped(`, tier `Machine_applicable`. Severity: `Error` if the checker raised a `linear_*` diagnostic on that parameter, which this one replaces (drop the linearity diagnostic so the user sees one message); otherwise `Hint`. The message: "`reply_to` has no type, so this handler is the untyped call form: reply with `Actor.reply_untyped`, or annotate it `Reply(T)`".
- [ ] **Step 4:** `scripts/run-tests.sh compiler errors stdlib stdlib_march`. Expected: green (Task 5 already moved every existing site off `Actor.call`/`Actor.reply`).
- [ ] **Step 5:** Commit `typecheck: Reply(a) and Request(m, a); a first Reply(T) parameter makes a call handler`.

### Task 7: Call-site and placement checks

**Files:**
- Modify: `lib/typecheck/typecheck.ml` (`ESend` arm `:5413`, `EApp` arm, `ECon` arm `:4826`, spawn-argument check), `lib/errors/code.ml`
- Create: `specs/lang/errors/call_sent_as_cast.md`, `call_not_a_request.md`, `reply_misplaced.md`
- Test: seeded `test/errors/` cases; `test/test_typecheck_send.ml`

**Interfaces (`typecheck.ml`):**
- `check_not_request : env -> span:Ast.span -> ty -> unit`: a message type resolving to `Actor.Request(_, _)` reports `call_sent_as_cast`: "`Add` is a call handler of `Counter`; use `Actor.call`". Called from the `ESend` arm and from `EApp` when the callee is `actor_cast`, `send_checked`, `actor_send_after`, `Actor.cast` or `Actor.send_after`.
- `check_call_site : env -> span:Ast.span -> callee_span:Ast.span -> pid_ty:ty -> msg:Ast.expr -> msg_ty:ty -> unit`, from `EApp` when the callee is `actor_call` or `Actor.call`, before unification. It acts only on a resolved `TCon`; a type variable (generic wrappers, `Actor.call`'s own body) passes.
  - `Actor.Request(m, _)`: run `check_send_target` with `m` (Deviation 4).
  - an actor message whose handler has no reply parameter: `call_not_a_request`, "`Inc` does not take a reply channel; use `Actor.cast`, or give it a `Reply(T)` first parameter".
  - any other concrete type: `call_not_a_request`, "this is the untyped call form; it is now `Actor.call_untyped`", with machine fix `FReplace { span = callee_span; text = "Actor.call_untyped" }` (or `actor_call_untyped`).
- Placement (`reply_misplaced`, Deviation 7): an `Actor.Reply` is allowed only as the whole type of a handler parameter, a `let`/match binding, a state field or `Option` in a state field, a `LinearMap` value, or a direct argument of an actor message constructor that is not a call constructor. Reject it in any other constructor argument (tuple, record, variant, nominal type: expand records and variants), in a call constructor's payload, in a `send_after` message, as a spawn argument, and as a reply value (`Reply(Reply(_))`).

- [ ] **Step 1:** Write the three `--explain` pages (each with a first ```` ```march ```` block triggering its slug) and the cases `cast_of_call_ctor` (expects both `linear_generic_param` and `call_sent_as_cast`, since `cast` is generic), `send_of_call_ctor`, `call_of_plain_handler`, `call_of_sentinel_has_fix`, `generic_call_wrapper_ok`, and one `reply_misplaced_*` per rejected position.
- [ ] **Step 2:** `scripts/run-tests.sh compiler`. Expected: the new cases fail.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** `scripts/seed-error-corpus.sh`, then `UPDATE_ERRORS=1 ERRORS_ONLY=call_sent,call_not,reply_misplaced ./_build/default/test/run_errors.exe -e`; read `git diff test/errors/` (carets on the constructor or callee; the fix shown as a diff).
- [ ] **Step 5:** `scripts/run-tests.sh compiler errors` and `scripts/check-docs.sh`. Expected: pass.
- [ ] **Step 6:** Commit `typecheck: call_sent_as_cast, call_not_a_request (with fix), reply_misplaced`.

### Task 8: Interpreter typed call

**Files:**
- Modify: `lib/eval/eval_builtins.ml:5345-5433`, `lib/eval/eval.ml` (`ESend` arm `:3052`), `lib/eval/eval_runtime.ml`, `bin/main.ml:7952` (`ctor_type_of_span`)
- Test: `test/native/typed_call_payload.march` + `.expected`, interpreter rule; `test/native/typed_call_shared_name.march` + `.expected`, interpreter rule

**Interfaces:**
- `actor_call` (typed): takes `VCon (name, args)` or `VAtom name`, enqueues `VCon (tag, VCon ("$reply", [VInt id]) :: args)` with the same tag qualification an ordinary send gets, and routes through `handler_for_msg` (`eval.ml:410`).
- `actor_call_untyped`: today's body.
- `ctor_type_of_span`: a type `Actor.Request(m, _)` returns `m`'s name.
- `set_reply_holders : int -> value -> unit`: every direct `VCon ("$reply", [VInt id])` argument of a message still open gets holder `pid`. Called from the `ESend` arm and `actor_cast` with the target pid.

- [ ] **Step 1: Write the fixtures.** `typed_call_payload`: the spec's `Counter` (`Inc`, `Get`, `Add`, with `Add` declared last); `main` prints the results of `Add(5)`, `Add(2)`, `Get`, `Get()`. Expected `5`, `7`, `7`, `7`. `typed_call_shared_name`: two actors that both declare `on Get(reply_to : Reply(Int))` returning 1 and 2; call each. Expected `1`, `2`.
- [ ] **Step 2:** Build the interpreter `.out` targets. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Rerun. Expected: PASS.
- [ ] **Step 5:** Commit `eval: typed Actor.call carries its payload and routes by constructor`.

### Task 9: Compiled typed call

**Files:**
- Modify: `lib/tir/lower_actor.ml:42-51` and `:367-413`, `lib/tir/lower_expr.ml` (constructor lowering), `lib/tir/lower_types.ml`, `lib/tir/kind.ml`, `lib/tir/llvm_builtins.ml:675`, `lib/tir/borrow.ml:119`, `lib/tir/defun.ml`, `lib/tir/purity.ml`, `lib/typecheck/capture.ml:1224`, `lib/refinecheck/refine_term.ml:1242`, `lib/jit/shell_ident.ml:568`; `runtime/march_runtime.c`, `.h`; `test/test_codegen.ml` preamble golden
- Test: the compiled rules for Task 8's two fixtures; `test/snapshots/src/typed_call.march` with `lower/` and `perceus/` goldens

**Interfaces:**
- `Actor.Request(m, a)` lowers to the TIR type of `m`. `Actor.Reply(a)` lowers to `TCon ("Reply", [...])`, which `Kind` reports Boxed, `needs_rc_of = true`, not unboxed-eligible, not droppable by deep drop glue (like `_Msg`).
- A call constructor is allocated with one extra leading field holding the null pointer: `Add(5)` is the `Add` cell with field 0 = null, field 1 = 5. Call constructors are those whose handler's first parameter is annotated `Reply(_)`, kept in lowering state beside the `_Msg` variant table.
- C: `void *march_actor_call_req(void *actor, void *msg, int64_t timeout_ms);` requires `msg` uniquely owned (abort under `MARCH_SANITIZE` if `rc != 1`); mints the reply-ref, `open_call_add`, stores the ref in `MARCH_FIELD(msg, 0)`, sends `msg` unchanged (already a global tag), checks the send result as in Task 2, then `actor_call_wait`.
- `march_actor_call_req` sets Task 2's "reply channel in field 0" header flag on the message, so `march_actor_msg_dispose` fails the call if the message is dropped.
- Builtin rows: `actor_call` → `march_actor_call_req`; `actor_call_untyped` → `march_actor_call`. Both `[true; false]` in `borrow.ml`.

- [ ] **Step 1:** Add compiled rules for both fixtures and the snapshot source. Build them. Expected: FAIL.
- [ ] **Step 2: Implement.** Regenerate snapshots (`UPDATE_SNAPSHOTS=1 ./_build/default/test/run_snapshots.exe -e`) and read the diff: the `Add` allocation has two fields; the dispatch arm binds `reply_to` from field 0; no `dec_rc` of the message precedes the uses of its fields in a way that frees field 0 early.
- [ ] **Step 3:** Rerun Step 1. Expected: PASS with the interpreter's output.
- [ ] **Step 4:** `scripts/triage.sh test/native/typed_call_payload.march --deep`. Expected: no divergence, no ASAN report.
- [ ] **Step 5:** With `$S` a scratch directory: `cd $S && march --rc-trace --compile -o $S/tcp <repo>/test/native/typed_call_payload.march && MARCH_TRACE_GC=1 $S/tcp && <repo>/scripts/gc-trace-report.py trace/gc`. Expected: exit 0, zero live objects.
- [ ] **Step 6:** Commit `codegen: typed Actor.call stores the reply channel in the message's field 0`.

### Task 10: Holding and forwarding a channel

**Files:**
- Modify: `runtime/march_runtime.c` (`march_send`, `march_send_checked`), `lib/tir/llvm_emit_alloc.ml:443-472`, `lib/tir/llvm_builtins.ml`; `lib/eval/eval.ml`
- Test: `typed_call_held`, `typed_call_abandon` (both backends); `typed_call_forward`, `typed_call_forward_holder_dies`, `typed_call_forward_target_dies`, `typed_call_panic` (compiled-only; `typed_call_forward` also gets an in-pass interpreter twin)

**Interfaces:**
- C: `void march_register_reply_slots(int32_t tag, int64_t field_mask);` replaces any previous mask for the tag (a hot patch may change a handler's layout). `static int64_t reply_slots_lookup(int32_t tag);` returns 0 without probing when the table is empty.
- One helper, `static void reply_slots_moved(void *msg, int64_t target_pid, int target_alive);`, called by `march_send` and `march_send_checked` after the target is resolved: for each masked field, `open_call_set_holder` if the target is alive, else `open_call_fail(corr, "actor died")`.
- Codegen: one `march_register_reply_slots` per handler with a `Reply(_)` parameter at index 1 or later, beside the call-tags emission.

- [ ] **Step 1: Write the fixtures.**

| Fixture | Program | `.expected` |
|---|---|---|
| `typed_call_held` | state `{ waiter : Option(Reply(Int)) }`; `on Wait(reply_to : Reply(Int))` stores it; `on Fire(v : Int)` replies to it. Compiled: a task calls `Wait`, `main` casts `Fire(9)`. Interpreter: `Wait`'s handler casts `Fire(9)` to itself | `9` |
| `typed_call_abandon` | `Actor.abandon(reply_to, "busy")` | `abandoned: busy` |
| `typed_call_forward` | `Front` does `send(back, Work(3, reply_to))`; `Back` has `on Work(n : Int, r : Reply(Int))` and replies `n * 2` | `6` |
| `typed_call_forward_holder_dies` | as above, `Back` blocks in `receive()` and a task kills it at 50 ms; `Front` stays alive | `actor died` |
| `typed_call_forward_target_dies` | `Back` replies after 150 ms; a task kills `Front` at 50 ms | `6` |
| `typed_call_panic` | as `call_died_supervised_panic`, typed | `actor died` / `7` |

- [ ] **Step 2:** Build every `.out`. Expected: `forward_holder_dies` times out; `forward_target_dies` prints `actor died`.
- [ ] **Step 3: Implement.**
- [ ] **Step 4:** Rerun. Expected: all pass.
- [ ] **Step 5:** `scripts/triage.sh --deep` on `typed_call_held` and `typed_call_forward`. Expected: clean.
- [ ] **Step 6:** Commit `actors: a stored or forwarded reply channel follows its holder`.

### Task 11: Typed tests, examples of the new form, and the PR 2 gate

**Files:** `test/test_refine_two_state.ml:81,148`; the five placeholder-payload sites (`test/native/idle_worker_leak_probe`, `pid_registry_bounded`, `pooled_actor_http`, `test/cap_mock/cap_mock_actor_many`, `test/test_codegen.ml:14266`)

- [ ] **Step 1:** Change `reply_to : Pid(Int)` in `test_refine_two_state.ml` to `Reply(Int)`. Convert the five placeholder-payload sites to typed calls (annotate the handler, drop the placeholder argument). No `.expected` may change.
- [ ] **Step 2:** Full `scripts/run-tests.sh`, `scripts/run-tests.sh refinecheck lsp`, `test/test_scheduler_runner`, every two-node scenario. Expected: green.
- [ ] **Step 3:** `scripts/oracle-base.sh refine types`. Expected: changes only in fixtures this branch edited or added. (The ir oracle hashes each whole `.ll`, and the new `declare` lines change every one; check a few by hand instead.)
- [ ] **Step 4: The `forge fix` acceptance test.** In `forge/test/test_build_check.ml`, modelled on `test_fix_contracts_inserts_and_is_idempotent`, add `test_fix_migrates_untyped_actor_call`: a temporary forge project, written against today's API, with the actor in `lib/counter.march` and its callers in `src/app.march`. It covers a sentinel call (shape A), a placeholder-payload call (shape B), a handler that replies on only one branch, a handler that keeps the channel with `actor_reply_retain` in a closure, and `actor_call`/`actor_reply` used directly. Assert: `forge fix` reports success; the files equal checked-in expected copies (only `call_untyped`/`reply_untyped` renames); `march --check` on the project prints no error and no `reply_untyped_rename` hint; the compiled program prints the same output as before the fix; a second `forge fix` applies nothing.
- [ ] **Step 5:** Rerun Task 5's site list on the repo with `forge fix`'s dry run (`forge fix --dry-run <dir>`) for one directory that Task 5 renamed by hand, after reverting it in a scratch copy: expected the same edits Task 5 made.
- [ ] **Step 6:** CHANGELOG: `### Added` (typed `Actor.call`, `Reply(T)`, `Actor.ack`) and `### Changed` (the untyped form is now `Actor.call_untyped` / `Actor.reply_untyped`; run `forge fix` to migrate, which renames both; until then a call with a sentinel and a handler that replies on only some paths fail to compile). Move `specs/todos/2026-12-13-actor-call-message-payload.md` to `specs/progress/`. Commit and open PR 2.

---

## PR 3: migration and documentation

### Task 12: `stdlib/node_queue.march` waiters in a `LinearMap`

**Files:** `stdlib/node_queue.march` (`WriterState` `:113`, `on Wait` `:134-155`, `admit_waiting` `:294-314`, `withdraw` `:331-342`, callers `:556`, `:656`, sentinel type `:350`); test `test/native/node_queue_waiters.march` (compiled-only; the interpreter cannot park a caller, `node_queue.march:75-78`)

**Interfaces:** `WriterState` gets `waiters : LinearMap(Int, Reply(Bool))`, `head : Int`, `tail : Int` in place of `waiters : Deque.Deque(Bool -> Unit)`. Push: `let (old, m) = LinearMap.put(m, tail, r)` (consume `old`, always `None`, with a helper that abandons a `Some`), `tail + 1`. Pop-oldest: `LinearMap.take(m, head)`, `head + 1`. Drain on a dead connection: `LinearMap.drain(m, (), fn _ -> fn _k -> fn r -> Actor.reply(r, false))`. Handlers become `on Wait(reply_to : Reply(Bool), ...)` and `on Evicted(reply_to : Reply(Bool))`; callers use `Actor.call(w, Wait(...), timeout_ms)` and `Actor.call(w, Evicted, 5000)`; `type WriterReq` is deleted.

- [ ] **Step 1:** Write the fixture: three tasks wait on a full queue, slots free one at a time; they are admitted in arrival order (`1`, `2`, `3`); closing the connection answers every remaining waiter `false`.
- [ ] **Step 2:** Run it against today's code. Expected: PASS (it pins behaviour before the rewrite; if it fails, fix the fixture).
- [ ] **Step 3: Rewrite** as specified.
- [ ] **Step 4:** `scripts/run-tests.sh stdlib stdlib_march` and the two-node scenarios. Expected: green, fixture still passing.
- [ ] **Step 5:** Commit `stdlib: NodeQueue holds waiting callers in a LinearMap`.

### Task 13: `stdlib/session_node.march` single waiter

**Files:** `stdlib/session_node.march` (`EndpointState` `:122`, `ep_state` `:770`, `on AwaitOutcome` `:786-797`, `on LinkEnded` `:803-808`, `await_outcome` `:1507`, sentinel `:891`); test `test/native/session_outcome_superseded.march` (compiled-only)

**Interfaces:** `waiter : Option(Reply(List((Int, String))))` in place of `waiters : List(... -> Unit)`. A new `AwaitOutcome` abandons the old waiter with `Actor.abandon(old, "superseded")`. `await_outcome` treats `Err("abandoned: superseded")` like its timeout arm (ask again). A settled endpoint answers immediately, so two askers cannot supersede each other indefinitely.

- [ ] **Step 1:** Find the public entry that reaches `await_outcome` (a `pfn`): `forge search --callers await_outcome`. Write the fixture through it: two overlapping askers; the first is answered (by its retry) without waiting out its full 1000 ms; both end with the outcome.
- [ ] **Step 2:** Run it. Expected: FAIL on timing (the first asker waits 1000 ms).
- [ ] **Step 3: Rewrite** as specified.
- [ ] **Step 4:** `scripts/run-tests.sh stdlib stdlib_march` and every two-node scenario. Expected: green.
- [ ] **Step 5:** `git grep -n actor_reply_retain stdlib/` prints nothing. Commit `stdlib: SessionNode keeps one outcome waiter as a linear reply channel`.

### Task 14: Remaining sites and docs

**Files:** `examples/gpu_spike/async_buffers.march`, `bench/actor_ping.march`, `bench/actors/*.march`, `bench/interp/actor_call_storm.march`, `bench/interp/actor_pingpong.march`, `test/native/` untyped fixtures, `stdlib/actor.march` (header `:1-55`, docs at `:176`, `:196`), `specs/lang/actors.md:432-536`, `:1248-1279`, `:1300-1335`, `specs/lang/linear-types.md` (after `:435`), `docs/overload-resilience.md:132-150`, `docs/stdlib.md:1085`, `.claude/skills/march-lang/SKILL.md:683`, `:1069-1083`; `share/march/actor.march` (delete only if `git grep share/march` shows nothing reads it)

- [ ] **Step 1:** Convert the example and benchmarks to the typed form.
- [ ] **Step 2:** Keep these fixtures untyped to pin the old form: `actor_call_canonical`, `actor_call_timeout`, `actor_call_late_reply`, `proc_reclaim_kill_respawn`. Convert the remaining `test/native` call fixtures; no `.expected` may change.
- [ ] **Step 3:** Rewrite `specs/lang/actors.md` "Synchronous Request-Reply" around the typed form with an "Older code" subsection; add Builtins Reference rows for `call`, `call_untyped`, `reply`, `reply_untyped`, `ack`, `abandon`; replace the "both backends tag-route the sentinel positionally" paragraph. Add "Reply channels" to `specs/lang/linear-types.md`: the four ways to consume one, the allowed positions (Deviation 7), and the `head`/`tail` `LinearMap` pattern. Run `scripts/gen-lang-docs.py`.
- [ ] **Step 4:** Update the `stdlib/actor.march` header example (a doctest), `docs/overload-resilience.md`, `docs/stdlib.md`, the march-lang SKILL table.
- [ ] **Step 5:** Benchmarks compiled (`march --compile --opt 2 bench/<name>.march -o <scratch>/<name>`): `bench/actors/call_storm` and `bench/actor_ping` against an `origin/main` build, three alternating runs each. Expected: within noise; more than 5% slower on `call_storm` goes to Task 15.
- [ ] **Step 6:** Full `scripts/run-tests.sh`, `scripts/check-docs.sh`, `scripts/check-tree-sitter.sh`. Expected: green, no grammar change.
- [ ] **Step 7:** Commit `docs, examples: the typed Actor.call form`. Edit `specs/todos/2026-11-04-actor-call-reply-untyped.md` to leave only its reply-covariance and refinement items. Open PR 3.

---

## PR 4: hardening

### Task 15: Sanitizer, leak and load passes

- [ ] **Step 1:** `specs/lang/golden/sanitize.sh` over the fixtures from Tasks 2-10 (ASAN needs Docker locally; see the `march-debug` skill). Expected: no report.
- [ ] **Step 2:** `--rc-trace` builds of `typed_call_held`, `typed_call_forward`, `typed_call_abandon`, `call_died_killed`, run with `MARCH_TRACE_GC=1` from a scratch directory, then `scripts/gc-trace-report.py`. Expected: zero live objects for the first three. `call_died_killed` may show the killed actor's state and queued messages live (Deviation 1, existing behaviour): record the count in the progress entry and file a todo.
- [ ] **Step 3:** Add `bench/actors/call_abandon_storm.march` (10,000 calls, each abandoned), registered in `test/test_bench_gate.ml` with its expected output, which ends by printing the open-call table's size (0) through a debug builtin.
- [ ] **Step 4:** Death-sweep cost: `bench/actors/crash_loop` and `spawn_churn` against `origin/main`. Expected: within noise; otherwise index the table by holder pid.
- [ ] **Step 5:** Commit fixes with their own regression fixtures. Open PR 4.

### Task 16: File the follow-up releases

- [ ] **Step 1:** `specs/todos/2026-12-17-actor-call-untyped-deprecation.md`: next release, `@[deprecated]` on `Actor.call_untyped` and `Actor.reply_untyped`, and a warning (slug `reply_param_unannotated`, machine fix inserting `: Reply(T)` with the inferred `T`) on an un-annotated handler parameter passed to `Actor.reply_untyped`. Like the first release, `forge fix` must migrate this one with no hand edits; where `T` cannot be inferred the fix is `Has_placeholders` and the todo says so.
- [ ] **Step 2:** `specs/todos/2026-12-17-actor-call-untyped-removal.md`: the release after, the warning becomes an error; remove `actor_call_untyped`, `actor_reply_untyped`, `actor_reply_retain`, `march_actor_call`, `march_actor_set_call_tags` and `call_tags` (`runtime/march_runtime.c:5263-5274`, `:9710-9747`, `lib/tir/llvm_emit_alloc.ml:443-472`), and the interpreter's positional routing (`lib/eval/eval_builtins.ml:5362-5387`).
- [ ] **Step 3:** `specs/todos/2026-12-17-call-error-type.md`: replace the `String` error with a `CallError` variant.
- [ ] **Step 4:** Commit `specs: follow-up todos for the untyped call form`.

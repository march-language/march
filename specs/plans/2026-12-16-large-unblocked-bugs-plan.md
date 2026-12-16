# Fix plan: the nine large, unblocked bug todos

**Date:** 2026-12-16 (tree at e591fe34f)
**Status:** plan only; nothing here is implemented.

Nine open todos were investigated against the code, most of them with repros run on a fresh
build of this tree. Each section says what was confirmed and how (run or read), what in the
todo is stale, and the fix split into PR-sized steps. Three bugs that are not in the nine
turned up on the way and should go first; each has its own todo.

| # | Todo | State of the todo | Fix | Size |
|---|---|---|---|---|
| 1 | `2026-10-12-function-arity-not-in-types.md` | accurate | interim trap, then design note and n-ary arrow | M, then L |
| 2 | `2026-10-11-to-string-erased-newtype.md` | accurate; the boxing decision has two hidden constraints | mono lookup fix, then a transparent box carrying a type descriptor | M (L if the boundary is invisible) |
| 3 | `2026-11-11-cap-attrib-indirect-calls.md` | mostly stale | three remaining routes to the entry-module fallback | M |
| 4 | `2026-11-11-channel-socket-join-is-a-stub.md` | understated | crash fix, then handler values and one actor per join | S, then 5 PRs |
| 5 | `2026-11-17-repl-jit-runs-no-conformance-fixture.md` | count is 29; mostly not capture bugs | four generic REPL JIT fixes, the capture fix, then flip the runner | 5 PRs, S-M each |
| 6 | `2026-11-16-ocap-p4-capture-gaps.md` | two of four items open | item 5's capture PR plus two separate PRs | M |
| 7 | `2026-11-26-grant-frame-tail-calls.md` | goal unreachable as written | narrow to the sketch's shape, new fixture | S-M |
| 8 | `2026-11-13-handle-stranded-in-flight-after-panic.md` (b) | fix sketch is more than needed | box adopts the descriptor at close | S-M, 2 PRs |
| 9 | `2026-12-04-check-json-multi-file-vs-march-check.md` | accurate, with gaps | eight ordered PRs ending in one pipeline | M-L |

## Found on the way (do first)

- **ChannelSocket remote crash**: `specs/todos/2026-12-16-channel-socket-client-frame-kills-compiled-server.md`.
  Fixed by item 4's PR 0.
- **`actor_cast` accepts a non-Pid**: `specs/todos/2026-12-16-actor-cast-accepts-non-pid.md`.
  The root cause of the crash above, and wider than ChannelSocket.
- **Local generic `fn` specialised to its first call's type**:
  `specs/todos/2026-12-16-local-generic-fn-specialised-to-first-call.md`. A silent miscompile in
  `lib/tir/mono.ml`; item 2 touches the same code.
- **`march check` runs no refinement checks**:
  `specs/todos/2026-12-16-march-check-runs-no-refinement-checks.md`. Fixed by item 9's PR 4.

## Order across items

1. ChannelSocket PR 0, the mono miscompile, the arity trap (crashes and silent wrong output).
2. Items 8 and 7 (small, self-contained).
3. Item 9 PRs 1-3, and item 5 PRs 1-3.
4. Item 3, then item 5 PR 4 and the runner flip.
5. The two design notes (arity, erased boxing), their implementations, the rest of ChannelSocket.

---

## 1. Arity in function types

**Confirmed by running.** Both shapes in the todo pass `--check`, give
`arity mismatch: expected 2 args, got 1` interpreted, and `fatal SIGSEGV` (exit 139) compiled:
a fn returned by a fn (`pfn pick() do add end`, then `f(x)` on it), and a fn taken out of a
list (`match [add] do Cons(f, _) -> f(1)`).

**By reading.**

- The typechecker has one binary arrow, `TArrow of ty * ty` (`lib/typecheck/typecheck_types.ml:80`).
  `fn add(a, b)` and `fn a -> fn b -> …` both fold to the same right-nested chain
  (`lib/typecheck/typecheck.ml:4816`, `:5518`, `:6598`, `:9960`, `:10524`); `infer_app`
  (`:5906-5998`) peels one arrow per argument.
- `(A, B) -> R` parses as an arrow from a tuple (`lib/parser/parser.mly:1940`); the parser
  already steers users away from it for multi-argument callbacks (`:147-156`).
- The TIR is already n-ary (`Tir.TFn of ty list * ty`); `Lower_types.convert_ty`
  (`lib/tir/lower_types.ml:144-150`) invents the arity by uncurrying the whole chain, and the
  emitter compensates with `uncurry_ret` / `collect_params`
  (`lib/tir/llvm_emit_call.ml:737-756`, `:791-808`).
- A closure stores no arity. Field 0 is the apply-fn pointer; under hot reload the header's
  pad word is the creation epoch, so it is not free.
- Counts: about 244 stdlib chained annotations, 135 `fn a -> fn b ->` lambdas (the comparator
  family, e.g. `stdlib/map.march:10`), 742 `TArrow` occurrences in
  `lib/typecheck/typecheck_builtins.ml`. The n-ary meaning is the large majority.

### Interim PR: compiled trap (M)

Use LLVM function prefix data; do not change the closure layout.

1. Emit `prefix i64 <magic | arity>` on every function that can sit in closure field 0: lifted
   apply fns (`lib/tir/llvm_toplevel.ml:432`, gated on `Tir_names.is_apply_fn`) and the
   `$clo_wrap` templates (`lib/tir/llvm_calls.ml:539-557`).
2. In `emit_callptr_closure` (`lib/tir/llvm_emit_call.ml:703+`), after the field-0 load, read
   the word at `fn_ptr - 8`; if the magic matches and the arity differs from the call's
   argument count, branch to a cold block calling a new `noreturn`
   `march_arity_mismatch(expected, got)` that prints the interpreter's text.
3. Exemptions: wasm32 (`call_indirect` already traps), the self-tail-call path (`:856`), and
   the unit convention at `:729`.
4. Land it first behind a report-only env switch (the `MARCH_MONO_REPR_REPORT` pattern), sweep
   the native goldens, stdlib tests and benches for calls that pass a different count today,
   then make it a trap.

Cost: one load, one compare and a never-taken branch per indirect closure call. The closure
layout, the header's tag and epoch, and `Hcr_abi.runtime_abi` are untouched. It does not
cover closures the C runtime calls with a fixed count.

Tests: a `test/native/` pair for the two shapes (interpreter's message, non-zero exit), one
`test/hcr_closure_pin` case, `bench/list_ops.march` for the per-call cost.

### Design note, then the n-ary arrow (L)

Questions the note must answer, with the recommended answer:

1. Which meaning gets new syntax? `(A, B) -> R` becomes the n-ary arrow; `A -> B -> R` stays
   right-associative and truly curried.
2. A one-tuple-argument function: `((A, B)) -> R` (one stdlib site).
3. Zero arguments: `() -> R` is the 0-ary arrow, distinct from `Unit -> R`.
4. No implicit conversion between the forms; a type error with a fix-it that writes the
   wrapper lambda, reusing the `callback_arity_mismatch` wording.
5. `needs` attaches to the n-ary arrow itself.
6. Abstract refinements bind over the n-ary domain directly (`parser.mly:119-193` walks a
   chain today).
7. Still no partial application.
8. Migration: a warning with an auto-fix for a chained annotation whose parameter is provably
   applied n-ary, then an error. `Typecheck_callarity` already knows the counts.
9. Sig hashes of curried-typed definitions change; document it for HCR and the CAS.

Steps: type representation and unify (L; `typecheck_types.ml`, `typecheck_unify.ml`,
`typecheck_env.ml`, about 70 sites in `typecheck.ml`); parser, AST, formatter (M); builtin
signatures behind a `fn_ [a; b] r` helper (M, mechanical); stdlib and corpus migration by tool
(M); TIR, where `convert_ty` becomes exact and the uncurry heuristics are deleted (S-M);
refinements (M, the least mechanical step); LSP, search, forge surface, tree-sitter (S each);
retire `typecheck_callarity.ml` (S). The type, parser and builtin steps must land together.

---

## 2. `to_string` of an erased newtype

**Confirmed by running.** The todo's repro prints `1` and `2` compiled against `Meters(1)`
and `Box(Meters(2))` interpreted. `to_string(true)` in the same erased lambda prints `1`
compiled (not in the todo).

**By reading.**

- `Kind.repr_of` (`lib/tir/kind.ml:466-515`) makes a one-constructor, one-field type a
  `Newtype`; `type Box(a) = Box(a)` is one too, so `Box(Meters(2))` is a raw 2.
- Why the lambda is erased: mono's in-place case (`lib/tir/mono.ml:1395-1466`) finds calls
  with `find_first_call fn.fn_name cont` (`:1418`), i.e. by the lambda's lifted name; calls go
  through the `let` binder, so nothing is found. Confirm with `--dump-tir` first.
- The existing boxing boundary is `Llvm_ctx.coerce`, directed by LLVM type; a newtype's LLVM
  type is its payload's, so `coerce` cannot see it.
- `march_poly_eq` (`runtime/march_runtime.c:1941-1967`) is identity on two distinct heap
  cells. There is no erased hash.

**Two constraints on the owner's boxing decision.**

- An ordinary boxed cell changes `==`: two separately boxed `Meters(1)` would compare
  unequal. The box needs a reserved tag that `march_poly_eq` and `march_poly_compare` unwrap.
- A header on the outer value cannot name a nested newtype, so the box must carry the static
  type's descriptor id (the `base + local_id` a typed `to_string` passes) and render through
  `march_value_to_string_typed`.

**Open risk.** If the call site cannot tell an erased callee from a specialised one, the only
sound rule is the Float rule: box on every closure-call argument of such a type. That is far
more than one allocation at the boundary and needs the owner's sign-off.

### Steps

- **B-0 (S).** `--dump-tir` on the repro and `test/native/erased_type_id.march`: the callee
  variable's type at the call site, and the lambda's parameter type before and after mono.
- **B-1 (S).** Design note. Recommended answers: transparent box with a reserved tag; carries
  the descriptor id; boxed only at call sites whose callee parameter is statically `TVar`; a
  box is never stored (unbox before any field store or runtime call) and never encoded on the
  wire; ownership follows the Float box; Bool/Unit and `Option`/`Result` are in the predicate
  but land after user newtypes.
- **B-2 (S-M).** Make the mono case look up calls by the `let` binder, specialising in place
  only when every call agrees on the substitution. Fix
  `2026-12-16-local-generic-fn-specialised-to-first-call.md` in the same change.
- **B-3 (M).** Runtime: `MARCH_REPR_BOX_TAG`, `march_repr_box` / tolerant `march_repr_unbox`,
  the free path, eq/compare unwrap, the renderers, every walker that switches on negative
  tags (`runtime/march_runtime.c`, `march_extras.c`, `march_message.c`).
- **B-4 (M).** Emitter: a TIR-type-directed coercion beside `coerce` at closure-call
  arguments and results, the apply-fn prologue and return, and `clo_wrap_define`; a new deep
  `Kind` predicate.
- **B-5 (S).** `Alloc_contract` reports the boundary as an allocation.
- **B-6 (S).** Unblock `2026-10-07-module-type-layouts.md` (the C-boxed pins it lists).

Tests: a new `test/native/to_string_erased_newtype.march` (the repro, a String newtype, a
niche type, a newtype in a List, `==` inside the erased lambda, a round trip through
`fn x -> x` then a typed match); a `live_allocs()` leak probe under ASAN; `test_kind`;
`bench/tree_transform.march` and `bench/binary_trees.march`; the two-node suites.

---

## 3. Capability attribution through a function value

**Mostly stale.** Since 2026-12-10 (commit 6365cce8c), `Cap_attrib.add_atoms`
(`lib/tir/cap_attrib.ml:79`) adds an edge for any atom naming a defined function, and
`charge_as` (`:255`) judges a lifted lambda as its `Provenance` host. Probes with a nested
`Inner` lacking the `needs`:

| Shape | Result |
|---|---|
| `File.exists` stored in a Vault, called later from `main` | rejected naming `Inner`, `--check` and `--compile` |
| actor in `Inner`, spawned from `main` | rejected, both |
| `Task.async_stream(xs, File.exists)` | rejected, both |
| `apply1(File.read, …)`, `List.map(xs, File.read)`, returning `File.read` | rejected, `--check` only (the `--compile` run stopped on an unrelated `cap_needs` in the probe) |
| `Socket.write` by value | accepted, by design: socket writes are handle uses that charge nothing (`test/test_cap_mode_parity.ml:266-268`) |

So the todo's "done when" is wrong on two counts: its headline scenario is already rejected,
and `Socket.write` by value is no longer a valid reject target.

**Still wrong (by running).** `march --check test/native/topology_place.march` exits 0;
`march check` on the same file exits 1 charging `LibCheck` for `IO.Clock`, `IO.Console`,
`IO.Mut` and `IO.Spawn`. Some stdlib code reached through `Topology` still falls back to the
entry module. With a `main` the fallback can only hide a nested module's missing `needs`;
under `march check` and the REPL, where the entry declares nothing, it rejects correct
programs.

**Three routes to the fallback (by reading; which one Topology takes is not established).**

- The host has no static caller (`:317`): references the walk does not see, such as
  `Dispatch_registry` sentinel-routed impls, `remote_ref_hashes` string targets, stdlib DCE
  roots.
- A cycle artifact: `reach` returns empty for a node still in progress (`:310`), which the
  lifted branch reads as "nobody".
- The host is gone, so the `$lam…` name is judged as itself and owns to the entry.

### Steps

1. **Diagnose and pin (S).** An env-gated dump (`MARCH_DUMP_CAP_ATTRIB=1`) printing each cap
   function, its `charge_as` and the rule that chose the owner; run it on the Topology case;
   add that program as a red "march check accepts" test.
2. **Cycle handling (S).** `reach` returns (owners, hit-in-progress) and never applies the
   fallback when the emptiness came from a cycle. Unit test on hand-built TIR.
3. **Missing edges (M).** Build `callers` from the reference relation DCE uses, plus
   `Dispatch_registry` rows and `remote_ref_hashes` targets.
4. **Replace the fallback (S-M).** Host gone: walk `Provenance` to the nearest defined
   ancestor. Still nobody: charge the owners of the roots that reach it; if none, return no
   row so `Cap_ceiling` reports `Unattributed`. Delete `:317` and the stdlib-module default in
   `responsible_owners`. Steps 1-3 must land first, because `Unattributed` fails closed.
5. **Fixtures and docs (S).** `test_cap_mode_parity`: `value_stored`, `value_to_stdlib_hof`
   (using `File.read` / `File.exists`), `stdlib_actor_ok`; keep a `Socket.write`-by-value
   accept case.

No Defun change is needed. Unresolved: the todo's "4 cluster fixtures in
`test_cap_mode_parity`" could not be found in that file at any revision checked; a full test
run after step 4 will show what they were.

---

## 4. ChannelSocket join

**Confirmed by running** (real server, raw websocket client, one frame each).

- The todo's repro prints `Some(999)` interpreted and compiled, once its `main` is rewritten
  as `fn main() needs IO.Console do` (the `Cap(IO.Console)` parameter form is gone).
- `connect_fn` is never called (a panicking one never fires). `ws_loop` passes `0`
  (`stdlib/channel_socket.march:362`).
- The cast to pid 0 does not "never reach the client": interpreted it is a runtime error and
  the connection drops; compiled it is `fatal SIGSEGV` of the whole server. Frames that do
  it: a Phoenix heartbeat, a `phx_join` on an unrouted topic, a `phx_join` on a routed topic
  followed by any event or by a disconnect.
- The heartbeat match is wrong: the code matches `"phx_heartbeat"` (`:270`); Phoenix sends
  `"heartbeat"` on topic `"phoenix"`.
- A prototype of the design below ran compiled end to end: join reply, per-message replies
  with handler state carried, server pushes, two connections.

**By reading.** The websocket handler is a green thread, not an actor, so there is no
transport pid. `spawn` needs a literal actor name and nothing can resolve `"RoomChannel"` at
run time. `Channel.ChannelMailbox` constructors collide with actor message names. The V2
array serializer (phoenix.js's default) is missing. Not blocked on
`2026-11-11-websocket-select-actormsg-and-continuation-frames.md`: a channel process writes
to the socket itself with `WebSocket.send_queued`.

### Steps

- **PR 0 (S): stop the crash; ship alone.** `ws_loop` writes replies with
  `WebSocket.send_frame`; `route_msg` drops `transport_pid` and `cfg` and returns
  `(ActiveChannels, List(ChannelMsg))`; match `heartbeat` on `phoenix`; until PR 2 a
  `phx_join` answers `phx_reply` error and registers nothing; remove the cast in
  `send_leave_all`. Regression test: each crash frame against a compiled server
  (`test/test_ws_abort.sh` is the model).
- **PR 1 (M): handler value and pure core. Breaking.** `Channel.handler(join, handle_in,
  handle_info, leave)` and a three-argument `channel_route(pattern, name, handler)`; erase
  the state type at route construction into a recursive closure type
  (`type ChanStep = ChanStep(ChannelEvent -> (List(ChannelMsg), Option(ChanStep)))`); a pure
  `ChannelServer.step`. Delete what relies on `self()` and `actor_cast`.
- **PR 2 (M): `ChannelProc` actor and live join.** One stdlib actor per join holding the
  `WsSocket` and the step; join, leave (`phx_reply` then `phx_close`), duplicate join closes
  the old channel, socket close stops every channel. Store pids as Int and send with
  `send(pid_of_int(n), Msg)` (the `stdlib/cluster_node.march:1783-1792` convention). Decide
  first what a panicking handler does: an unsupervised actor's panic is process-fatal by the
  comment at `runtime/march_runtime.c:7584-7588` (read, not tested).
- **PR 3 (S): `connect_fn`.** Called in `plug_for` before the upgrade with the parsed query
  string and a topic-less socket; `Err` returns 403.
- **PR 4 (S-M): V2 serializer**, chosen per connection from `vsn`.
- **PR 5 (M): PubSub and Presence on real sends**; a stdlib-owned shard actor; remove
  `Channel.ChannelMailbox`. Fix `actor_cast`'s type alongside.

Limit to document: the live path is compiled-only. Interpreted, actor messages are not
processed while the handler is parked in `recv`.

---

## 5. REPL JIT conformance fixtures

**Confirmed by running** a port of the runner's `repl` mode on the JIT engine (validated on
the interpreter engine: 81 pass, 18 skip, 0 fail): 52 pass, 18 skip, **29 fail**. That is the
todo's 28 plus `grant_default_method`. "The JIT cannot run a single fixture" is stale, and
"all in the capture/frame area" is wrong: about seven are blocked purely by the capture gap.

**Root-cause groups** (a fixture is listed under its first blocker):

| Group | Cause | Fixtures |
|---|---|---|
| X1 | a cross-fragment call of a fn returning a fn is emitted as a void call; the slot gets unit and the next call faults at `addr=0x11` | capture_inside_called_outside, capture_named_fn_value, capture_partial_application, capture_stored_in_record_list_vault, restrict_closure_inside_called_outside, panic_caught_restores_authority, restrict_panic_caught_restores, grant_task_inherits |
| X2 | a zero-arg fn's slot closure is freed by its first call | listen_refused |
| G5 | earlier fragments' fns unknown to `Auth_rt.captures` | capture_outside_called_inside, restrict_closure_outside_called_inside, grant_callback_keeps_caller_authority |
| G1 | a prior module fn used as a value gets a `$clo_wrap` with no `declare` | grant_callback_reentry, grant_named_fn_value, grant_panic_caught_restores, nested_grant_value |
| G2 | a preloaded file's top-level `let` is not JIT-registered | toplevel_closure_runs_under_caller, restrict_module_level_closure_captures_nothing, restrict_task_inherits, task_inherits_capture |
| G2' | a prior module's module-level `let` is not called first in later fragments | grant_module_level_closure, nested_grant_module_let |
| G3 | a preloaded `type` / `impl` is not visible to later fragments | grant_impl_dispatch, grant_default_method |
| G4 | a preloaded `actor` never sets `actors_declared` | registry_refused, registry_fn_scope_refused |
| G6 | a destructuring `let (a, f) = …` binds in the interpreter only | restrict_named_fn_value_inside, restrict_unit_admits_nothing, restrict_local_fn_brought_in |

Minimal sessions: `fn mk() do fn p -> p ++ "!" end` / `let f = mk()` / `f("a")` (X1);
`fn z() do 1 end` / `z()` / `z()` (X2).

### Steps

- **PR 1 (S-M): closure ABI across fragments (X1, X2).** Record each compiled fn's real
  signature in the session and replace the placeholder `TFn([], TUnit)` at
  `lib/jit/repl_jit.ml:1873`; seed the emitter's prior-fn types so `emit_callptr_closure`
  uses the definition, not the use site; never fall back to `ctx.ret_ty` when fewer arguments
  are passed than the type has parameters. Make a fn declaration's slot closure immortal.
  `emit_callptr_closure` is shared with native codegen: keep the change behind a known prior
  signature or `ctx.repl`.
- **PR 2 (M): preload and prompt coverage (G2, G3, G4, G6).** `lib/repl/repl.ml`
  `load_one_decl` and its TUI twin: preload `DLet`, `DType`, `DImpl`; a preloaded `DActor`
  sets `actors_declared`; desugar a destructuring let into one binding per variable.
- **PR 3 (S-M): prior module fns and lets as values (G1, G2').** In the value arm at
  `lib/tir/llvm_emit.ml:716-760`, declare the prior fragment's fn with PR 1's signature
  before defining the wrapper; keep a session table of fn-typed module lets.
- **PR 4 (M): capture across fragments (G5; todo 6 item 2).** `?prior_depends` on
  `Auth_rt.captures`; the JIT keeps the set of compiled fns that reach the authority. Do not
  pass every compiled name: that is the over-capture that leaked before. Prerequisite: pass
  `~register_drops:true` on the fn-decl and module fragment emitters.
- **PR 5 (S): flip the runner.** Drop `MARCH_REPL_INTERP=1` in `test/run_cap_conformance.ml`;
  keep the interpreter as a sixth mode so `Eval.eval_prompt_decl` stays pinned.

PR 1 alone turns no listed fixture fully green but unblocks every crash. PRs 1-3 should clear
15-18; PR 4 about 7-9 more. Each PR adds `test_jit` sessions on both the ORC and clang
backends; "REPL fragments leak nothing" must stay green through PR 4.

---

## 6. Function-value capture gaps

- **Item 1, the precompiled stdlib object: open.** Emit an exported
  `march_prelude_clo_drops_register`, call it after `dlopen` on both cache paths, then run the
  capture pass on the object; save its reach set in a companion file for item 5's PR 4. By
  reading, `--jit` whole-program runs share this prelude and have the same gap. Measure
  `bench/cap_capture_closures.march`. (M)
- **Item 2, earlier fragments' fns: open.** Item 5's PR 4. "Whose fragments register no
  closure drops" is half stale: expression and let fragments register since 50ed77460.
- **Item 3, the self-recursive lambda leak: did not reproduce.** `--rc-trace` at `--opt 0`
  and `2` shows nothing allocated in the host fn live after 21 and 42 creations;
  `--verify-tir` with `MARCH_VERIFY_TIR_LEAKS=1` is silent. Add the program as an rc-trace
  regression test and close the item.
- **Item 4, top-level lets: open, but the other way round.** With `let reader = mk()`, the
  interpreter runs the initialiser once and `reader` inside a framed fn is allowed; compiled
  and `--jit` run it once per using fn (`init runs` printed twice) and `reader` is refused. So
  compiled is narrower, never wider: a conformance and side-effect divergence, not an
  authority leak. Mechanism: `lib/tir/lower.ml:1703-1731`. Cheap fix (S-M): when the program
  has frames, wrap each injected initialiser outside `main` as enter-launch-authority, bind,
  restore, with a new builtin on the C and JS runtimes; pin with a `toplevel_let_made_by_call`
  fixture. Evaluate-once is large and is its own todo, since the duplicated side effects are
  not a capability issue.

---

## 7. Grant-frame tail calls

**Measured** (macOS arm64; "overflow" is SIGBUS in the guard page or node's `RangeError`).

`grant_callback_reentry`, granted: interpreted is fine at 1,000,000; `--opt 0` and node
overflow at 3,000; the JIT and default opt overflow at 10,000. Raising the fixture to 10,000
is unreachable: each round has two non-tail frames, and the second (the captured lambda's
`cap_restore`) exists with no grant at all. Node overflows the *ungranted* program at 3,000.

The sketch's shape, a framed `ping`/`pong` inside a granted package: ungranted it runs
100,000 deep; granted it overflows at 10,000 (`--opt 0`, node) and 100,000 (default opt).
That is the real defect. Cause: `hop_tail_calls` (`lib/tir/auth_rt.ml:260`) runs before
`grants` and skips anything in the grant table (`:262`, `:286`, `:304`), so a hop pays the
grant wrapper and the function-frame wrapper every time although both layers are in force.

### Steps

1. **A second hop pass at the end of `grants` (M).** For `f$auth` bodies whose owner is
   tagged, on tail calls to a framed and/or wrapped `g` of the same package: if the grant
   layer (and `g$auth_layer()` when framed) is in force, call `g$auth` / `g$grant`; otherwise
   `g`. Emit only names ending in `$auth` or `$grant` so `Auth_rt.edges` still finds the
   owner. No runtime, emitter or stdlib change; a grant-less program's IR is unchanged.
2. **Fixture and snapshot (S).** `test/cap_conformance/grant_frame_mutual_tail.march` at
   100,000 and 100,001 deep plus a refusal that only one layer refuses; a nested-grant
   fixture pinning that the edge wrapper survives the hop.
3. **Docs (S).** Drop "raise it to 10,000" from the fixture header and the todo.

Known side effect: a hop skips re-entry, so a compiled refusal can name a different function
than the interpreter (`pong` against `ping`). That divergence already exists ungranted.
Either the fixture uses single-refuser targets or the interpreter mirrors the skip.

Not recommended: making the callback shape constant-stack. The sound designs (a caller-save
convention, or a stack-pointer-compared continuation mark) are large, touch every program
with frames, and cannot help node.

---

## 8. Handle-close stall on the event-loop thread

**By reading only; nothing was run.**

- `march_handle_close_drain` (`runtime/march_handle.c:413-458`) polls the state word with a
  1 ms `nanosleep` between polls when not on a green thread. Event-loop code outside a hosted
  proc has no current scheduler, so `close_conn` (`runtime/march_http_evloop.c:583`, through
  `march_http_conn_sock_done`, `runtime/march_http.c:2004`) sleeps the loop's OS thread.
- The cost is understated in the todo: any close with a use in flight sleeps the loop at
  least 1 ms; a use held by a proc hosted on the same loop always costs the full 2 s.
- The other callers (`connection_thread`, `march_ws_sock_done`) stall only their own
  connection and need the descriptor afterwards for TLS teardown. Leave them.

### Design: the box adopts the descriptor

No pending-close list and no deadline. When uses are in flight at close, the borrowed box
takes over the descriptor and the existing exactly-once RELEASED transition closes it at the
last leave, as an owned `TCP` box does.

- **PR 1 (S): handle API and unit tests.** A new state bit `ST_ADOPTED`;
  `march_handle_close_begin` (the first half of today's drain, returning with its own count
  held) and `march_handle_close_finish` (one CAS: no other use, the caller closes; otherwise
  set ADOPTED and the caller never touches the descriptor again). `march_handle_close_drain`
  is rebuilt on `close_begin` with unchanged behaviour. Tests in `test/test_handle.c`: a
  thread holds a use, `begin`/`finish` return in under 50 ms with the descriptor still open
  and the peer seeing EOF; after the leave the descriptor is closed and a reused number waits
  normally; an idle box; an already-closed box; an abandoned use; a hammer counting exactly
  one close.
- **PR 2 (S-M): event-loop wiring.** In `close_conn`: `begin`; on kqueue, `EV_DELETE` both
  filters while `begin`'s count is held (copy `detach_conn`, `:671-675`); `finish`; close only
  if it says so. The hot path costs two CASes and no extra syscall. Loop-level test in
  `test/test_http_native.ml` with one loop thread and a test-only env hook that delays a
  woken fd-wait: a second connection's `GET /ping` must not wait for it.

Trade-off: a use that truly never leaves leaks one shut-down descriptor until the box is
dropped. Today's deadline instead closes the descriptor under a live use. Abandoned uses are
already left by the runtime since 2026-11-25.

The todo's "no test can produce it" is only partly true: `type Conn = Conn(...)` is a public
constructor, so user code can park a task in `Socket.recv` on a connection's socket. CI: the
macOS and Linux legs and the ASAN gate, which catches a stale kqueue udata.

---

## 9. `march check` against multi-file `--check-json`

**Confirmed by running**: causes 2, 3 and 4 of the todo; the refinement gap below. Cause 1
by reading.

Differences beyond the todo's list:

- `march check` runs no refinement passes (`Refine_check`, `Division_safety`,
  `Overflow_safety`, `Panic_surface_by_proof`, `Cap_infer`, `Precond_infer`).
- It drops hints, fixes, cascade suppression and desugar errors, and stops at the first file
  that does not parse.
- `--check-json` has the same silent "first module wins" hole: the resolver records a
  dropped duplicate's file as loaded (`lib/resolver/resolver.ml:1020-1024`), so the file is
  never checked by either command.
- `cap_bound` against `cap_grant_exceeded` is nested against top-level `main`; both are
  typecheck checks, not typecheck against compile path.
- Capture analysis is typecheck-side and gated on any error in the whole program
  (`lib/typecheck/typecheck.ml:14753`). That is the likely explanation of the unreproduced
  nested-module `capture_unlisted_call` case, which still does not reproduce.

### Steps, each shippable alone, in this order

1. **Check `lib/**/test_*.march` in a library (S).** `?keep_tests` on
   `Cmd_build.find_march_files`; `forge test` only discovers tests under `test/`.
2. **Hard error for one module name in two loaded files (M).** In the resolver's `claim` and
   in `run_check_cmd`'s dedup (`bin/main.ml:8121`), comparing by realpath. New code
   `module_defined_twice`, an explain page, a `test/errors` case seeded with
   `scripts/seed-error-corpus.sh`. This breaks projects that rely on shadowing; intended.
3. **Extract the combined-program builder, no behaviour change (M).** `bin/main.ml:8046-8163`
   into one function; read listed files through `Resolver.read_file` so overlays apply. Gate
   with `scripts/check-diag-oracle.sh` before and after.
4. **Give the combined check `compile`'s pass list (M-L).** One refinement sequence shared by
   `compile`, `run_test_cmd` and the combined path; desugar errors, cascades, every parse
   error. Libraries will start failing `forge build` on refinement errors they already fail
   in a consumer's build: changelog entry.
5. **Multi-file `--check-json` runs the combined check (M-L).** Change only the dispatch arm
   at `bin/main.ml:9087`, so single-file `--check-json` and the `test/errors` goldens stay
   byte-identical. Fix verification: one child applies every candidate fix as overlays; if
   clean, done; otherwise fall back per file. Delete `single_file_lines`.
6. **`cap_bound` gets the machine fix (S).** With or before step 5, or `forge fix` loses one.
7. **One rule for type and value paths (M, independent).** Types resolve lexically
   (`lib/typecheck/typecheck_unify.ml:1164-1198`); values do not
   (`lib/typecheck/typecheck.ml:3290-3411`).
8. **Close out (S).** `test_cap_mode_parity` gap lists, help text.

Open question: should a `main` in a combined program be an entry? Recommended no: for app
projects `forge fix` does what `forge build` does, a single-file run on the entry plus a
combined run for the rest.

Tests: a new `test/test_check_multi.ml` asserting both commands give the same set of
(file, line, code) over an unreachable file, a duplicate module in both orders, a refinement
error, a type error plus a capture finding, and a file that does not parse.

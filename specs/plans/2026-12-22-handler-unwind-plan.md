# Handler unwinding: release the references a skipped frame holds

Todo: `specs/todos/2026-12-18-killed-parked-handler-leaks-turn.md`. The owner chose option 1:
run each skipped frame's pending drops. This plan picks the mechanism, says what a pending drop
is, and lists every jump the mechanism must cover. Stage 1 is a prototype, off by default.

## Recommendation

Cleanup landing pads, entered by a forced unwind.

- **Compiler.** A call that can be jumped over, made while its frame holds references, is
  emitted as `invoke`. Its unwind edge goes to a cleanup pad that releases those references
  and ends in `resume`. Any other call stays a `call`.
- **Runtime.** A jump out of March frames calls `_Unwind_ForcedUnwind` instead of `_longjmp`.
  The stop function ends the walk at the trap's own frame and performs the same `_longjmp` as
  today. This is how glibc implements `pthread_exit` and thread cancellation.
- **Personality.** `__gcc_personality_v0`, the one C's `__attribute__((cleanup))` uses. It
  runs cleanups and catches nothing. It ships in libgcc, compiler-rt and macOS's libSystem, so
  March needs no personality of its own.
- **Gate.** A program gets pads only if a trap can exist in it: it spawns an actor or a task,
  or it catches a panic. Every other program emits the IR it emits today, byte for byte.

## Landing pads against a March-level chain

A chain means each frame links a node (previous node, cleanup function, live references) into
the green thread, and unlinks it on return. The trap walks the nodes.

| | Landing pads | March-level chain |
|---|---|---|
| Normal path | No instructions added. The optimiser loses some freedom around an `invoke`: the held values must be recoverable on the unwind edge | Link and unlink per frame, plus a store whenever the held set changes. The slots must live in memory, so held values leave registers |
| Code size | Pads plus unwind tables (`.eh_frame`, `.gcc_except_table`), all cold | A cleanup function per frame shape, plus hot stores |
| Compile time | More blocks for LLVM. Limiting which calls become `invoke` limits it | More instructions in every function, also in hot code |
| amd64, arm64 | Same IR. Both ABIs define the unwinder | Portable |
| macOS | Same API in libSystem. arm64 uses compact unwind with a DWARF fallback | Portable |
| musl | `_Unwind_*` comes from `libgcc_eh`, which clang links by default, `-static` included | Portable |
| Cross builds (`zig cc`) | zig links no unwinder for C unless given `-lunwind`; it then links its own, statically | Portable |
| Link requirement | An unwinder in every program that has pads. On native glibc that is a new run-time dependency, `libgcc_s.so.1`. None in a program without pads | None |
| WASM | Not available. No green threads and no jump-based trap there, so nothing to release | Works, no use |
| REPL JIT | The clang path loads a `.so`, whose tables are found by the loader. ORC must register `.eh_frame`. Until it does, a JIT frame has no table: the walk ends there and the rest leaks as today | Works |
| Hot-reloaded code | A patch `.so` carries its own tables, found through `dl_iterate_phdr`. No new symbol, no change to calls or layouts, so **no ABI version change**. Old and new patches mix: one without pads leaks | The chain slot and node layout become ABI between base and patch |
| C frames between March frames | Passed over. amd64, arm64 and macOS emit tables for C by default; a frame without one ends the walk, and the final `_longjmp` still happens | Invisible to the chain |
| Green-thread stacks | The walk never needs the stack's bounds. It stops at the trap's frame, always above the trampoline | No interaction |
| Tail calls | `musttail` cannot be an `invoke`. A tail call holds nothing in its caller, so it needs no pad | A frame with a node cannot tail call |
| Self and mutual loops | A back edge is a branch, not a call. The deferred-drop list (`march_tco_defer_push`) is one more thing to release: the pad drains it | Needs its own node per iteration |
| TRMC | The hole reads as null until filled, and the drop glue accepts that. A `$dps` helper borrows its destination, so the wrapper that owns the head releases it | Same rule |

The chain is simpler to port, but its cost falls on the normal path of every function that holds
a reference across a call. Pads put the cost in cold sections. The measurements below decide
whether that holds in practice.

## What a pending drop is

At a call `c` in frame `f`, a pending drop is a reference that `f` still owns after `c`'s
arguments are handed over, and that every continuation of `c` would consume or release.

It is computed on the **final** TIR, the module the LLVM emitter gets, by one backward walk per
function. No pass between Perceus and emission has to carry it. For a continuation `K`,
`need(K)` maps each variable to the references `K` takes from the frame:

- a release (`dec_rc`, `free`, `__drop$T`), an owned argument, a stored field, a returned value:
  one more;
- `inc_rc x`: one fewer, never below zero;
- `let y = x`: what is needed of `y` becomes needed of `x`;
- a binder goes out of scope at its `let` or `case` arm;
- where paths join, the minimum. A path that ends in a panic does not take part.

The rule fails in one direction. A reference some path does not consume is not released by the
pad, so it leaks as it does today. Never more than the program itself would release.

| Kind of value | Rule |
|---|---|
| Moved values | An argument in an owned position belongs to the callee's frame, or to the C function, from the call on. The set is taken after the call, so it is not in it |
| Borrowed parameters, captures, projected fields | Not needed by any release, so never in the set |
| Reuse tokens | `reuse x as C(..)` releases a **cell**: the arm took its fields. The pad does a shallow release. A deep one would free the fields twice |
| A `case` arm's own scrutinee release | Shallow inside the arm. Before the `case` the frame owns the whole value, so the pad there releases it deeply (`Case_handoff` decides, as it does for codegen) |
| Stack-promoted cells | No release. Their fields are left out as well |
| Unboxed floats and aggregates, scalars | Not counted (`Kind.needs_rc_of`). A float box made by the emitter for one call leaks if that call is jumped over |
| Actor state in the frame | The handler moves the fields to locals and writes them back at the end. The write-back consumes them, so they are pending. The actor record itself is never in the set: the runtime owns it. `stopped_in_handler` stays, since the record's slots are stale |
| Linear and affine values | Left out. A linear value is consumed exactly once by an operation with a meaning (close, reply, send). Freeing its cell would not perform it. See below |

**Linear values.** Memory release and protocol completion are different things. A `Reply(T)`
already has a runtime half: the open-call table fails the call when the actor dies. For the rest
(file descriptors, session endpoints) the runtime's own exit hooks apply. The pads leave the cell
to leak and document it.

## Every jump out of March frames

| Jump | Lands in | Reached from |
|---|---|---|
| Stop trap, `stop_jmp` | `actor_green_thread` | `march_actor_recv`, when `kill` or shutdown wakes a parked `receive()` |
| Crash trap, `crash_jmp` | `actor_green_thread` | `march_panic` in a supervised actor |
| `crash_jmp`, borrowed | `actor_run_on_stop`, the inspector's renderers, `march_http_evloop.c`, `march_shell.c` | `march_panic` below them |
| Task cancel, `task_jmp` | `march_thunk_trampoline` | `march_sched_cancel_point`: compiled yields, `sleep_ms`, a stopped `receive()` |
| Catch chain, `march_catch.jb` | `__try_call`, `__try_call_val`, `try_finally`, the REPL guard, the fuzz and property entries | `march_panic` |
| Diagnostics observer, `diag_jmp` | the crash-observer call | `march_panic` below an observer |
| Test harness, `march_test_jmp_buf` | the test runner | `march_panic` and failed asserts, **and a signal handler** |
| `march_sched_exit` | nowhere: the green thread ends | `march_actor_recv` outside an actor or task |

Three notes.

- The signal-handler jump stays a plain `_longjmp`. The interrupted instruction is not a call
  site, so no table describes what is held there.
- `march_sched_exit` skips frames without a jump. It needs a landing first.
- The todo names `Actor.call` and `sleep_ms` as further shapes of the same leak. In an actor
  neither one jumps: the killed actor's handler runs to its end and releases everything
  (checked with `--rc-trace`). They still get tests.

## Which calls get a pad

Two sets, chosen by switch so that each can be measured.

- **stop**: calls that can reach `receive()`, the only park point whose stop jumps out of an
  actor's handler. A call through a closure counts only if some closure in the program reaches
  it. Enough for `kill`.
- **all**: calls that can also reach a panic. Division, bounds checks and user `panic`s make
  that most calls that are not leaves. Needed for `__try_call_val`, a supervised crash and a
  failed assert.

## Order of work

1. This plan.
2. Prototype behind `MARCH_UNWIND=stop|all`, in the compile cache key. Off by default. Goal:
   `call_died_killed` ends with only the baseline object live under `--rc-trace`.
3. Measure IR identity with the switch off, the three benchmarks, code size and compile time.
4. Checkpoint. If a limit in the lane brief is hit, stop with the numbers and a recommendation.
5. Otherwise turn it on and cover the other jumps. Tests: a handler killed in `receive`,
   `Actor.call` and `sleep_ms`; nested calls and closures holding references; a reply-ref handed
   to a task; `actor_reply_retain`; a panic caught by `__try_call_val`; a supervised crash. Each
   shows no leak and no double free under `MARCH_SANITIZE=1`.

## Prototype results (2026-12-22)

`lib/tir/unwind.ml` computes the pending drops, `Llvm_ctx.emit` turns the calls into `invoke`s,
and `march_unwind_jump` (`runtime/march_runtime.c`) walks the frames. `MARCH_UNWIND=stop|all`
turns it on. It is off by default.

**It works.** `call_died_killed` under `--rc-trace` ends with one live object, the baseline, in
both modes; it was three. `test/native/handler_unwind.march` kills handlers parked under nested
calls, a closure, an in-place rebuild and a record, and catches panics. It leaves 569 objects
live without pads, 54 with `stop` (the caught panics) and none with `all`. An earlier form of the
same program ran under valgrind in all three modes with no invalid access.

**Checkpoint hit by `all`, not by `stop`.** Linux amd64, `--opt 2`. March text is the program's
own object code, binary text includes the C runtime. Compile time is CPU, minimum of 8 (march)
and 12 (clang) interleaved runs, on a loaded machine.

| Program | Mode | Pads | March text | Binary text | clang | Whole compile |
|---|---|---|---|---|---|---|
| `bench/actors/call_storm` | stop | 0 | 0 | 0 | | |
| | all | 35 | +10.4% | +0.8% | +14% | +2.1% |
| `bench/actors/crash_loop` | stop | 0 | 0 | 0 | | |
| | all | 26 | +13.0% | +0.8% | | |
| `examples/supervision_strategies` | stop | 0 | 0 | 0 | | |
| | all | 137 | +20.9% | +2.2% | +65% | +10.9% |
| `call_died_killed` | stop | 1 | +1.5% | +0.1% | | |
| | all | 21 | +14.0% | +0.7% | | |
| the leak fixture, first form | stop | 13 | +7.3% | +0.7% | +7% | +0.3% |
| | all | 87 | +22.5% | +1.9% | +31% | +4.7% |

A mode with no pads emits the same IR as off, so its compile time is left blank. Such rows
differed by up to 6% in the whole-compile column, which is the noise of that column.

- **Release IR, switch off:** `scripts/oracle-base.sh ir` against `93fa4185f`: 644 programs
  identical. The new fixture is the only difference.
- **`list_ops`, `tree_transform`, `binary_trees`:** the same IR in all three modes, so no change
  in speed. They spawn nothing and catch nothing.
- **Hot-reload ABI version:** unchanged.
- **Behaviour:** 61 fixtures that kill, crash, stop or catch a panic were compared off against
  `all`. Output and exit codes match. Two first differed: a crash's pads freed a reply channel
  before the runtime had marked the actor as dying, so the caller read "abandoned" instead of
  "actor died". Fixed.

**Recommendation.** Turn `stop` on by default and close the todo with it. Keep `all` behind the
switch, and cut its cost before deciding on it: one pad per held set and function instead of one
per call, and fewer builtins counted as able to panic.

### Link requirement

The runtime's half is compiled only for a program that has pads (`-DMARCH_UNWIND_PADS=1`, part of
the cached runtime object's key). A program without pads names no unwinder symbol. The first
version referenced the unwinder in every program and broke CI's cross build;
`test_unwinder_linked_only_with_pads` now guards it. For a program with pads:

| Target | What it needs | File size, leak fixture, `all` against off | Checked |
|---|---|---|---|
| Native Linux, glibc | Nothing on the link line. The binary gains a dependency on `libgcc_s.so.1`, so a minimal deploy image must have it | 523,640 to 534,400 bytes (+2.1%) | built and run |
| `linux/amd64`, `zig cc` | `-lunwind`, added by the driver. No new shared library | 4,043,640 to 4,204,280 bytes (+4.0%) | built and run, against this machine's OpenSSL and zlib |
| `linux/arm64`, `zig cc` | `-lunwind`, added by the driver | | a C program with the same calls links |
| Static musl | clang: `libgcc_eh`, its default under `-static` | | the C program, as static glibc with clang and as static musl with zig `-lunwind`. Not a March `--static` build |
| macOS | Nothing, libSystem has it | | the C program links with `zig cc` for arm64 |
| WASM | Pads are turned off for it | | not run |

With `stop` on by default, these costs fall only on programs whose code reaches `receive()`
inside a handler or task.

### Not covered or not checked

- The `has_trap` gate sees actors, tasks and catchers. It misses the HTTP server, whose C code
  arms a trap itself, so its handlers get no pads in `all`.
- The trampoline that lets a named function be called through a closure has no pad. What it
  releases after the call leaks if the call is jumped over. So do float boxes made for one call.
- `task_jmp`, `diag_jmp`, the test harness and `march_sched_exit` still use the plain jump.
- No run on macOS, arm64 or musl, with `--static`, under hot reload or in the REPL JIT. No ASAN
  runtime on the machine used; CI's sanitizer jobs do not set `MARCH_UNWIND`.

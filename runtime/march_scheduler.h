#pragma once
/* _XOPEN_SOURCE must be defined before any system headers to enable ucontext_t
 * and related functions (makecontext, swapcontext, getcontext).  On macOS this
 * also silences the "deprecated ucontext routines" hard-error guard. */
#ifndef _XOPEN_SOURCE
#  define _XOPEN_SOURCE 700
#endif
#include <stdint.h>
#include <stddef.h>
#include <stdatomic.h>
#include <ucontext.h>
#include <pthread.h>
/* The runtime jumps with _setjmp/_longjmp, never setjmp/longjmp.  On macOS the
 * plain pair also saves and restores two pieces of OS-THREAD state, the signal
 * mask and the "running on the alternate signal stack" flag.  A green thread
 * can panic on a different OS thread from the one it called setjmp on, so
 * neither is the jump's to restore.  And the saved flag can be garbage: libc
 * does not check whether sigaltstack(2) filled it in.  A thread left flagged
 * gets its signal frames on the green stack, and the first one that does not
 * fit kills the process with SIGILL and no report
 * (specs/progress/2026-12-10-setjmp-altstack-flag.md).
 * test/test_no_plain_setjmp.sh enforces this. */
#include <setjmp.h>

#include "march_deque.h"
#include "march_reclaim.h"

/* Portable AddressSanitizer detection (clang's __has_feature vs. GCC's
 * __SANITIZE_ADDRESS__ define) — guards the fiber-switch annotations below. */
#if defined(__has_feature)
#  if __has_feature(address_sanitizer)
#    define MARCH_ASAN_BUILD 1
#  endif
#endif
#if defined(__SANITIZE_ADDRESS__) && !defined(MARCH_ASAN_BUILD)
#  define MARCH_ASAN_BUILD 1
#endif
#ifdef MARCH_ASAN_BUILD
#  include <sanitizer/common_interface_defs.h>
#endif

/* Portable ThreadSanitizer detection — same rationale as MARCH_ASAN_BUILD
 * above, but TSan has its own dedicated fiber API (__tsan_create_fiber /
 * __tsan_switch_to_fiber), distinct from ASan's start/finish_switch_fiber. */
#if defined(__has_feature)
#  if __has_feature(thread_sanitizer)
#    define MARCH_TSAN_BUILD 1
#  endif
#endif
#if defined(__SANITIZE_THREAD__) && !defined(MARCH_TSAN_BUILD)
#  define MARCH_TSAN_BUILD 1
#endif
#ifdef MARCH_TSAN_BUILD
#  include <sanitizer/tsan_interface.h>
#endif

/* Green-thread execution context.
 *
 * On aarch64 and x86_64 (macOS, Linux) a context is just a saved stack
 * pointer: march_ctx_swap pushes the callee-saved registers onto the current
 * stack, stores the stack pointer, loads the other one and pops.  No system
 * call.  swapcontext, the fallback, saves and restores the signal mask on
 * every switch -- one rt_sigprocmask on glibc; on macOS getcontext adds
 * sigaltstack and getrlimit, about 1.3 us per round trip on an M-series
 * machine.  Green threads never change the signal mask across a switch (no
 * handler switches contexts, and every thread that runs them runs under the
 * schedulers' mask; see sched_unblock_fault_signals), so carrying it in the
 * context bought nothing.
 *
 * ucontext stays for every other target, for sanitizer builds (ASan and TSan
 * intercept swapcontext and pair it with their fiber annotations), and when
 * MARCH_UCONTEXT is defined. */
#if !defined(MARCH_UCONTEXT) && !defined(MARCH_ASAN_BUILD) && !defined(MARCH_TSAN_BUILD) \
    && (defined(__aarch64__) || defined(__x86_64__)) \
    && (defined(__APPLE__) || defined(__linux__))
#  define MARCH_FAST_CTX 1
typedef struct march_ctx { void *sp; } march_ctx;
#else
#  define MARCH_FAST_CTX 0
typedef ucontext_t march_ctx;
#endif

/* ── Constants ────────────────────────────────────────────────────────── */

/* Initial usable stack per green thread (Phase 4: lazy growth).
 * Stacks start small and grow on demand via guard-page fault up to
 * MARCH_STACK_MAX.  The initial 4 KiB is enough for the trampoline
 * and shallow frames; deep frames trigger one mprotect per new page. */
#define MARCH_STACK_INITIAL     (4 * 1024)

/* Maximum usable stack per green thread (1 MiB).  The virtual-address
 * reservation is MARCH_STACK_MAX + one guard page.  Exceeding this limit
 * produces an unrecoverable stack-overflow crash. */
#define MARCH_STACK_MAX         (1024 * 1024)

/* Maximum usable stack of the compiled `main` green thread (256 MiB of
 * address space, committed page by page as it grows).  Programs recurse
 * over their input on main; MARCH_MAIN_STACK_MB in the environment
 * overrides it (in MiB).  See main_stack_max in march_scheduler.c. */
#define MARCH_MAIN_STACK_MAX    (256 * 1024 * 1024)

/* Legacy alias — external code that references MARCH_STACK_SIZE still
 * compiles; the value is now the initial (not fixed) stack size. */
#define MARCH_STACK_SIZE        MARCH_STACK_INITIAL

/* Reduction budget per quantum.  A process is preempted (yielded) after
 * this many march_sched_tick() calls within a single scheduler turn. */
#define MARCH_REDUCTION_BUDGET  4000

/* DEFAULT number of OS-thread schedulers, used when the MARCH_NUM_SCHEDULERS
 * environment variable is unset or unusable.
 *
 * **0 means AUTO**: one scheduler per online CPU, clamped to
 * MARCH_MAX_SCHEDULERS.  That is the shipped default, and it is what a March
 * program gets unless someone says otherwise.
 *
 * A build may pin a specific count with -DMARCH_NUM_SCHEDULERS=N, and a pin
 * WINS over auto.  This is load-bearing, not a convenience: the C scheduler
 * harnesses in test/ pin themselves to 1 or 4 because their premise is a
 * specific number of threads (with one scheduler, pinning a proc is a
 * documented no-op), and on a single-core box an auto default would quietly
 * turn those tests into vacuous no-ops rather than failures.
 *
 * The default was a flat 4 on every machine until 2026-09-04 — four threads on
 * a 4-core laptop and four on a 96-core server — so 4 was the de-facto
 * parallelism limit of every March program that had not been told otherwise,
 * and nothing said so.  Written up in
 * specs/progress/2026-09-04-scheduler-default-tracks-cpu-count.md
 *
 * This is a DEFAULT, not a ceiling: the environment variable of the same name
 * may raise the count as well as lower it, up to MARCH_MAX_SCHEDULERS below.
 * (It was a silent ceiling until 2026-09; MARCH_NUM_SCHEDULERS=14 ran four
 * threads and said nothing, which made every parallel-scaling measurement on
 * a >4-core machine wrong.  Written up in
 * specs/progress/2026-09-04-scheduler-count-env-was-a-silent-ceiling.md) */
#ifndef MARCH_NUM_SCHEDULERS
#  define MARCH_NUM_SCHEDULERS 0   /* 0 = auto (one per online CPU) */
#endif

/* Hard upper bound on the scheduler count, i.e. the size of the statically
 * allocated scheduler table.  A larger request from the environment is
 * clamped to this and reported on stderr.
 *
 * Why static rather than sized-to-order at init: g_scheds is indexed on the
 * work-stealing hot path in march_sched_run, and a static array keeps that a
 * fixed-address index instead of a load-then-index through a global pointer.
 * The table is not free -- sizeof(march_scheduler) is dominated by the 4096-
 * slot Chase-Lev deque, ~32 KiB per entry, so 64 entries is ~2 MiB -- but it
 * lives in BSS and march_sched_init only ever touches the entries actually in
 * use, so unused slots are never faulted in and cost no resident memory.
 * Raise it at compile time with -DMARCH_MAX_SCHEDULERS=N on a machine with
 * more than 64 cores. */
#ifndef MARCH_MAX_SCHEDULERS
#  define MARCH_MAX_SCHEDULERS 64
#endif
/* A build that pins a default larger than the bound raises the bound with it.
 * (Vacuous for the auto default, which is 0.) */
#if MARCH_NUM_SCHEDULERS > MARCH_MAX_SCHEDULERS
#  undef  MARCH_MAX_SCHEDULERS
#  define MARCH_MAX_SCHEDULERS MARCH_NUM_SCHEDULERS
#endif

/* Preemption quantum in microseconds.  The preemption daemon sends SIGUSR1
 * to each scheduler thread every MARCH_QUANTUM_US µs, zeroing its reduction
 * counter and forcing a cooperative yield at the next march_sched_tick().
 * Override at compile time with -DMARCH_QUANTUM_US=N.  Default is 1000 (1 ms). */
#ifndef MARCH_QUANTUM_US
#  define MARCH_QUANTUM_US 1000
#endif

/* ── Process status ───────────────────────────────────────────────────── */
/* Queue-membership invariant (the heart of the scheduler's memory safety):
 *
 *   A march_proc is in AT MOST ONE run structure (one scheduler's local
 *   Chase-Lev deque, or the global run queue) at any instant.  Membership is
 *   authorized by exactly one atomic transition INTO PROC_RUNNABLE; only the
 *   thread that wins that transition performs the enqueue.  A scheduler runs
 *   a proc only after claiming it RUNNABLE→RUNNING; because a runnable proc
 *   is single-membership, no two OS threads can ever swapcontext into the
 *   same proc (= the same green-thread stack) concurrently.
 *
 *   State         | in a run queue? | meaning
 *   ------------- | --------------- | -------------------------------------
 *   PROC_RUNNABLE | yes, exactly one| Enqueued, waiting for a CPU.
 *   PROC_RUNNING  | no              | Claimed by one scheduler; that
 *                 |                 | scheduler is swapcontext-ed into it.
 *   PROC_WAITING  | no              | Parked on recv, context saved.  A
 *                 |                 | waker moves it WAITING→RUNNABLE.
 *   PROC_PARKED   | no              | Transient: recv set it, swapcontext
 *                 |                 | not yet returned to the scheduler.
 *   PROC_DEAD     | no              | Finished.  Never re-enqueued.
 *
 *   Authorized transitions into RUNNABLE (winner, and only winner, enqueues):
 *     NEW     → RUNNABLE   at spawn
 *     WAITING → RUNNABLE   at wake (message arrival, kill-wake, shutdown wake)
 *     RUNNING → RUNNABLE   at yield (only the running proc itself does this)
 */
typedef enum {
    PROC_RUNNABLE = 0, /* In exactly one run queue, waiting for a CPU turn  */
    PROC_RUNNING = 1,  /* Currently executing on one scheduler thread       */
    PROC_WAITING = 2,  /* Blocked on receive/I/O; not in any run queue      */
    PROC_DEAD    = 3,  /* Finished; never re-enqueued.  Reaped by sched_loop
                        * and retired to march_reclaim (see march_proc). */
    PROC_PARKED  = 4   /* Transitioning to WAITING: status set but swapcontext
                        * not yet called.  Wakers must spin-wait on this state
                        * before enqueueing, to avoid resuming a process
                        * whose context has not yet been saved.              */
} march_proc_status;

/* ── Process priority ─────────────────────────────────────────────────── */
typedef enum {
    PRIO_NORMAL = 0,
    PRIO_HIGH   = 1
} march_proc_priority;

/* ── Mailbox node ────────────────────────────────────────────────────── */
typedef struct march_mbox_node {
    void                   *msg;
    uint64_t                enqueue_seq; /* Per-mailbox global order across
                                            user and control planes. */
    struct march_mbox_node *next;
    /* D29 (plan II.4.5): the sender's code epoch at enqueue (its
     * march_proc.code_epoch, or the current epoch for an unpinned or
     * proc-less sender).  Runtime-owned, so it costs four bytes per queued
     * message, in every build, and nothing on the wire or in the heap ABI. */
    uint32_t                epoch;
    /* 1: an epoch marker (II.4.6) -- a runtime-owned node in the USER
     * mailbox, placed by an activation behind whatever the actor already had
     * queued.  Exempt from overflow policies (never dropped, evicted or
     * counted against mbox_limit), invisible to every receive except the
     * actor loop's (march_sched_recv_actor), and disposed through the marker
     * dtor (march_sched_set_marker_dtor), never the message dtor. */
    uint8_t                 marker;
    /* DD step-6 follow-up 1: where a REMOTE delivery came from -- the
     * connection (the peer's control-writer pid, an opaque Int for the
     * runtime) and the sender's sequence number -- copied from the sending
     * task's delivery origin (march_sched_delivery_origin_set) at enqueue.
     * 0/0 for a local message.  Runtime-owned, like the epoch stamp, so the
     * actor loop can answer DELIVERY_FAILED for a message it drops. */
    int64_t                 origin_conn;
    int64_t                 origin_seq;
} march_mbox_node;

/* ── Mailbox capacity + overflow policy ─────────────────────────────────
 * mbox_limit == 0 means unbounded (today's behavior, unchanged default). */
typedef enum {
    MARCH_MBOX_UNBOUNDED  = 0,   /* default: today's behavior */
    MARCH_MBOX_DROP_NEW   = 1,   /* reject the incoming message */
    MARCH_MBOX_DROP_OLD   = 2,   /* evict the oldest queued message */
    MARCH_MBOX_BLOCK      = 3,   /* Task 8: park the sender */
} march_mbox_policy;

#define MARCH_SEND_OK       0
#define MARCH_SEND_DEAD    (-1)
#define MARCH_SEND_DROPPED  1    /* message NOT enqueued (DROP_NEW) */
#define MARCH_SEND_DRAINING 2    /* target is stopping: NOT enqueued, not disposed */

/* Forward-declare scheduler so march_proc can hold a pointer to it. */
struct march_scheduler;

/* ── Green thread process descriptor ─────────────────────────────────── */
/* LIFETIME.  A proc is freed: sched_loop's PROC_DEAD reap unlinks it from the
 * registry, drains it, and retires it to march_reclaim, which frees it after a
 * grace period.
 *
 *   A resolved `march_proc *` is valid ONLY inside the reader's critical
 *   section (march_reclaim_enter/exit; implicit on a scheduler thread between
 *   two dispatches), and never across a context switch.
 *
 * The exceptions are the proc's OWN green thread (march_sched_current()), and
 * holders bounded by the proc's life: the run queues, the registry under
 * g_registry_mu, a BLOCK target's waiter list, an fd-wait entry under
 * g_fdwait_mu, a resolver request before its `woke` handshake.  Everything
 * that can outlive a proc stores its PID and resolves it with
 * march_sched_find inside a critical section: a Task's handle (word 2), a
 * reply-ref (field 0), a timer entry.  The original corruption this guards
 * against was a pointer that outlived the fact it named; read every new
 * holder against the sentence above.
 * specs/progress/2026-09-23-proc-struct-reclamation-metas.md has the per-site survey. */
/* A green thread's run-time authority: the value in force and the stack of
 * the ones to put back (see march_proc.auth).  [auth] is first, so a pointer
 * to the state is a pointer to the slot.
 *
 * It also carries the other thing a caught panic must unwind: the handle
 * boxes this thread has entered and not left ([entered], each with a
 * reference; runtime/march_handle.c).  march_cap_mark records both depths
 * and march_cap_unwind pops both. */
typedef struct march_auth_state {
    void     *auth;
    void    **saved;
    uint32_t  len, cap;
    void    **entered;
    uint32_t  elen, ecap;
} march_auth_state;

typedef struct march_proc {
    int64_t                    pid;          /* Unique process ID (monotonic counter) */
    _Atomic march_proc_status  status;       /* Process lifecycle state (atomic)      */
    march_proc_priority        priority;
    int64_t                    reductions;   /* Remaining reduction budget this quantum */
    /* Observe counters written at EVERY dispatch (see the counter block at the
     * end of this struct): here, beside `reductions`, which the dispatch also
     * writes, so they share its cache line rather than touch a cold one. */
    _Atomic uint64_t           slices;
    _Atomic int64_t            last_run_ms;
    void                      *stack_mmap_base; /* Base of full mmap reservation (permanent guard page here) */
    void                      *stack_base;      /* Current bottom of usable stack region (grows downward) */
    size_t                     stack_alloc;     /* Total mmap size: MARCH_STACK_MAX + one guard page */
    int64_t                    stack_trim_ms;   /* Last stack_trim_idle (march_now_ms); 0 never */
    march_mbox_node           *mailbox;      /* Head of message queue (FIFO)             */
    march_mbox_node           *mbox_tail;    /* Tail of message queue (for O(1) enqueue) */
    march_mbox_node           *control_mailbox; /* Reserved control-plane queue. Never
                                                   subject to user overflow policy. */
    march_mbox_node           *control_mbox_tail;
    uint64_t                   mbox_next_seq; /* Written only under mbox_lock. */
    _Atomic int64_t             mbox_count;  /* Total user + control messages. Atomic:
                                                 writers (mbox_push/mbox_pop) always run
                                                 under mbox_lock, but wake_idle_daemons /
                                                 march_sched_wait_idle / march_sched_mbox_count
                                                 read it from other OS threads without
                                                 the lock. */
    _Atomic int64_t             user_mbox_count; /* User messages only; mailbox limits and
                                                    BLOCK low-water checks use this count. */
    _Atomic int64_t            mbox_markers; /* Epoch markers currently in the user mailbox
                                                 (counted in user_mbox_count so the actor
                                                 loop wakes for them, subtracted wherever the
                                                 count means "messages": the limit, the
                                                 BLOCK low-water check, and "is there
                                                 something a non-actor-loop receive can
                                                 take").  Written under mbox_lock; atomic
                                                 because mbox_waiting_has_deliverable reads
                                                 it from other OS threads without the lock. */
    uint32_t                   last_recv_epoch; /* Stamp of the last message a receive
                                                 popped for THIS proc (written under
                                                 mbox_lock, read by the proc itself right
                                                 after): lets Actor.call put held messages
                                                 back with their stamps. */
    /* Epoch holds (D28, plan II.4.4): while non-zero this proc does not
     * advance at a marker (the actor loop remembers it as pending).  Taken by
     * code that keeps work of an older epoch alive (a session party, a parked
     * hosted endpoint); only the proc itself changes it, drains read it. */
    _Atomic(uint32_t)           epoch_holds;
    /* Set by march_sched_hold_next_spawn: the next proc THIS proc spawns
     * starts with epoch_holds = 1, before its activation, so an epoch
     * marker queued at its spawn (hcr_spawn_marker) finds it held.  A hold
     * sent as a message arrived behind that marker (review finding
     * 2026-09-24-dd-review-party-hold-queued-behind-spawn-marker). */
    _Atomic int                 hold_next_spawn;
    int64_t                    mbox_limit;   /* 0 = unbounded (default). Plain field: only
                                                 read/written under mbox_lock (set by
                                                 march_sched_set_mbox_limit, read by
                                                 march_sched_send). calloc in sched_spawn_common
                                                 zero-initializes this to 0 = unbounded. */
    int32_t                    mbox_policy;  /* march_mbox_policy. Same lock discipline as
                                                 mbox_limit above; calloc zero-inits to
                                                 MARCH_MBOX_UNBOUNDED (=0). */
    _Atomic int                mbox_lock;    /* Spinlock for mailbox access              */
    _Atomic int                mbox_wait_mode; /* 0=not mailbox-waiting, 1=receive any,
                                                  2=actor dispatch waiting for user only. */
    /* Trace sessions that watch this proc's actor (march_trace.h): bit i is
     * set while session i's pid filter names this actor.  It fills the hole
     * the three 4-byte fields above leave before the next pointer, on the
     * line the send path locks anyway, so the struct does not grow.  Written
     * only by the trace control plane; the hooks read it relaxed.  A bit can
     * outlive its session (the producer that notices clears it). */
    _Atomic uint32_t           trace_mask;
    struct march_proc         *mbox_send_waiters; /* Task 8 (MARCH_MBOX_BLOCK): intrusive
                                                 singly-linked list of sender procs parked
                                                 on THIS proc's full mailbox, threaded
                                                 through send_wait_next below. Read/written
                                                 only under this proc's own mbox_lock (both
                                                 by senders registering in march_sched_send
                                                 and by the receive-side drain-wake in
                                                 mbox_take_waiters_if_low / the PROC_DEAD
                                                 reap branch in sched_loop). calloc
                                                 zero-inits to NULL. */
    /* 1 while THIS proc is linked in some target's mbox_send_waiters.  Set
     * under the target's mbox_lock at registration; cleared (release) under
     * that same lock by whoever unlinks it (the low-water drain, the reap's
     * drain, or the sender itself), AFTER the last touch of send_wait_next.
     * The parked sender reads it (acquire) after its park, inside a critical
     * section, to learn without dereferencing the target whether it still
     * has to unlink itself -- the target may have died and been retired
     * while it was parked (see mbox_block_register_and_park). */
    _Atomic int                send_wait_linked;
    struct march_proc         *send_wait_next;     /* Intrusive link for the above list on
                                                 THIS proc when IT is a parked sender
                                                 waiting on some OTHER proc's mailbox.
                                                 Deliberately NOT p->next (the global-runq
                                                 link) -- a blocked sender gets pushed to
                                                 the runq by march_sched_wake while still
                                                 linked into the target's waiter list, so
                                                 sharing one field would corrupt both
                                                 lists. */
    /* Wake permit (LockSupport/park-unpark style).  march_sched_wake deposits
     * one BEFORE it inspects `status`; march_sched_park_self consumes one
     * INSTEAD of parking.  Closes the wake-while-RUNNING window in lock-free
     * park sequences (task_wait_done): after the waiter's final done-recheck
     * but before its PROC_PARKED store, a wake that arrives sees status ==
     * PROC_RUNNING, takes wake's "not WAITING" early return, and would be
     * dropped — the waiter then parks with nobody left to wake it.  With the
     * permit, that wake instead cancels the waiter's next park.  Measured:
     * this was the residual 1-in-1000 task_burst_await hang remaining after
     * the seq_cst store-buffering fix in task_wait_done (which was the
     * dominant 1-in-20 cause; see the comment there).  march_sched_recv does
     * NOT need the permit — it holds mbox_lock across both its emptiness
     * check and its PROC_PARKED store, so a sender can never observe it as
     * RUNNING after seeing an empty mailbox. */
    _Atomic int                wake_pending;
    /* Task 16 fix-up (Important 1): bumped on every entry to and exit from
     * march_sched_park_self_until / march_sched_recv_until's real-park
     * branch (relaxed — this only needs to be a monotonically-increasing
     * tag, not a synchronization point; the actual synchronization is the
     * existing status/mbox_lock machinery). A march_timer_ent stamped with
     * the post-entry-increment value is LIVE only while this counter still
     * reads that same value — a wake for any other reason (a message
     * arriving, a spurious wake, or a later park call entirely) advances
     * this counter and makes the earlier timer entry a ghost. Lets
     * march_sched_wait_idle (and, optionally, timer_service) distinguish a
     * genuinely-still-parked proc from one that already woke early but
     * whose heap entry lingers until its original deadline (no-cancellation
     * heap by design — see the timer comment below). Without this, a
     * successfully-answered Actor.call(...,5000) that replies in 1ms would
     * still make run_until_idle() block for the full 5000ms. calloc
     * zero-inits this to 0, matching "never parked yet." */
    _Atomic int64_t             park_gen;
    march_ctx                 *ctx;          /* Saved execution context (march_ctx_swap).
                                              * Its own allocation, not embedded: it is 880 of
                                              * this struct's 1136 bytes (macOS/arm64), it is
                                              * meaningful only while the proc can be
                                              * dispatched.  Allocated in sched_spawn_common,
                                              * freed and NULLed at the reap beside the stack
                                              * retire -- at once, not after the grace period
                                              * the struct itself waits for: a DEAD proc is
                                              * never dispatched again, and a reader still in
                                              * its critical section touches status/pid/mailbox,
                                              * never this.  NULL = dead. */
    void                     (*fn)(void *);  /* Entry function */
    void                      *arg;          /* Argument passed to fn */
    struct march_proc         *next;         /* Intrusive link for the global run queue (mutex FIFO);
                                              * only valid while the proc is IN that queue. */
    struct march_scheduler    *owner_sched;  /* Scheduler that last ran this process */
    void                      *actor;        /* The actor this proc is running, or NULL when it is
                                              * not an actor green thread (ordinary procs, and
                                              * compiled `main`, which is itself a green thread).
                                              * Set once by actor_green_thread; read by march_self,
                                              * which must hand back the ACTOR pointer because that
                                              * is what a Pid is at the ABI (march_send and
                                              * march_spawn both take/return one). Procs are
                                              * calloc'd, so NULL is the default. */
    int                        is_daemon;    /* Daemon procs (actor recv loops) do not keep the
                                              * scheduler alive: at shutdown, once no non-daemon
                                              * procs remain and nothing is runnable, parked
                                              * daemons are woken without a message so their
                                              * loops exit and the process can terminate. */
    int                        pinned;       /* Non-zero: this proc may only ever be dispatched
                                              * by scheduler 0, which runs on the OS thread that
                                              * called march_sched_run (the process main thread
                                              * for a compiled binary).  Every enqueue of a
                                              * pinned proc goes to the scheduler-0-only run
                                              * queue instead of a Chase-Lev deque or the global
                                              * runq, so no worker can pop or steal it.  Set once
                                              * at spawn (march_sched_spawn_pinned), never
                                              * changed; calloc zero-inits to unpinned.  Ignored
                                              * when there is a single scheduler (everything
                                              * already runs on scheduler 0's thread). */
    /* Set (via march_sched_request_stop) by the ONLY two callers entitled to
     * end a blocking receive without delivering a message: the shutdown
     * endgame (wake_idle_daemons) and actor death (do_actor_death, i.e.
     * kill/crash/supervised stop). It is what makes MARCH_RECV_NO_MSG mean
     * "you were told to stop" rather than "you happened to wake with an
     * empty mailbox".
     *
     * Load-bearing: march_sched_send deposits a wake AFTER pushing, so two
     * senders racing one receiver can produce a SECOND wake whose message
     * the receiver already consumed on the first — it then resumes from a
     * fresh park with a legitimately empty mailbox. Without this flag the
     * untimed recv reported that as NO_MSG and actor_green_thread killed a
     * perfectly live actor (bench/actors/fanin_flood.march, ~4% of runs; see
     * specs/progress/2026-08-19-fanin-blocked-mailbox-spurious-actor-death.md).
     * march_sched_recv_mode now re-parks unless this is set. */
    _Atomic int                stop_requested;
    /* Compiled actor supervision: set (to a jmp_buf on THIS proc's own
     * green-thread stack) only while dispatching a message to an actor
     * that is a supervised child. march_panic longjmp's here instead of
     * exit(1)-ing the whole process. Deliberately stored on march_proc,
     * not as a _Thread_local — this scheduler is work-stealing across
     * MARCH_NUM_SCHEDULERS OS threads (march_deque_steal), so a proc can
     * resume on a DIFFERENT OS thread than the one that set the trap; a
     * thread-local would read the wrong (or another proc's) value after
     * such a migration. This field migrates with the proc itself. */
    jmp_buf                   *crash_jmp;
    /* The crash trap of the actor's own loop, when armed: a panic landing
     * there kills the actor, so what its frames release on the way
     * (march_unwind_jump) reports "actor died".  A borrowed crash_jmp
     * (on_stop, an inspector's render) does not. */
    jmp_buf                   *death_jmp;
    char                      *crash_message; /* Panic text copied before crash_jmp fires;
                                                consumed by actor_green_thread. */
    size_t                     crash_message_len; /* Byte length; embedded NUL-safe. */
    /* Set by actor_green_thread for EVERY actor (supervised or not) around
     * its dispatch loop.  A `receive()` nested inside a handler that is told
     * to stop (kill, or the shutdown endgame's wake_idle_daemons) longjmp's
     * here instead of returning MARCH_RECV_NO_MSG into user code, which
     * would treat the static sentinel as a message and drop it (RC
     * underflow, abort).  The landing site is the loop's normal death path.
     * Same migration argument as crash_jmp: lives on the proc, not in TLS. */
    jmp_buf                   *stop_jmp;
    /* A TASK's cancellation landing (DD step-6 follow-up 4): set by the task
     * trampoline (march_thunk_trampoline) around the task's closure, on this
     * proc's own stack.  When cancel_requested is set -- the hard drain
     * deadline, march_sched_stop_epoch -- the task is unwound to it at its
     * next cancellation point (march_sched_cancel_point: a compiled yield
     * point, a sleep, a stopped receive), and its Task handle completes as
     * cancelled, so a task computing without receiving no longer runs on.
     * Lives on the proc for the same migration reason as crash_jmp. */
    jmp_buf                   *task_jmp;
    /* Diagnostics (stdlib/diagnostics.march; march_runtime.c's "Diagnostics:
     * crash observers").  diag_ctx is this green thread's crash context, a
     * March List((String, DiagnosticValue)) the proc owns one reference to
     * (NULL = empty; released at the reap through march_diag_proc_exit).
     * diag_jmp is the landing for a panic an observer raises while this proc
     * dispatches a crash report (NULL when not dispatching).  Both live on
     * the proc for the crash_jmp migration reason. */
    void                      *diag_ctx;
    jmp_buf                   *diag_jmp;
    /* The innermost panic catcher (__try_call, __try_call_val, try_finally,
     * the REPL guard) running on this green thread: a march_catch on this
     * proc's own stack, linked to the one it is nested in; NULL when none.
     * march_runtime.c's "Catching a panic" has the protocol.  Lives on the
     * proc for the crash_jmp migration reason. */
    void                      *catch_top;
    /* The active HTTP handler's response writer, scoped to this green thread
     * so it follows the handler across a park or scheduler migration. */
    struct march_http_hints   *http_hints;
    /* The source site of the panic call about to run (march_panic_site,
     * emitted by lowering right before a direct panic/todo/unreachable
     * call): a March String literal (never freed) and its line, 0 = none.
     * Read and cleared by the next march_panic on this proc. */
    void                      *diag_site_file;
    int64_t                    diag_site_line;
    /* The call's columns on that line, 0-based: [col, end_col); end_col 0
     * when the call runs past the line.  For the stderr report only. */
    int64_t                    diag_site_col;
    int64_t                    diag_site_end_col;
    _Atomic int                cancel_requested;
    /* The unified epoch model (D12/D33; specs/plans/2026-09-21-distributed-
     * authority-and-deploys-plan.md, II.4.1).  The code epoch this unit of
     * work runs at: every boundary call it makes resolves to the newest
     * version at or before it (march_dispatch_enter_unit).  0 = unpinned,
     * follow the current version (runtime maintenance daemons only).
     * Set at spawn, inherited from the spawning proc (else the current
     * epoch), with one pin on that epoch (march_epoch_pin), dropped at the
     * reap.  Only the proc itself changes it afterwards (an actor advancing
     * at its marker); other threads read it (drains) -- hence atomic, and
     * per proc, never TLS: procs migrate across OS threads. */
    _Atomic(uint32_t)           code_epoch;
    /* Owned by this green thread; follows it across scheduler migration. */
    void                      *code_frames;
    /* ocap phase 4: the run-time authority in force on this green thread, a
     * List(Authority.Layer) (stdlib/authority.march), NULL when none (the
     * launch layers apply).  One reference owned by the proc: copied from
     * the spawner with an incrc at spawn, released at the reap
     * (march_cap_release).  Only the proc itself reads or writes it, through
     * march_sched_auth_slot; per proc, never TLS: procs migrate.
     *
     * [auth.saved] is the stack of authorities the frames and captured
     * bodies entered on this green thread will put back (march_cap_push /
     * march_cap_enter push, march_cap_restore pops), each an owned
     * reference.  The runtime holds them, not the compiled code, so a
     * caught panic can release exactly what the frames it abandoned had
     * saved (march_cap_unwind).  Entries still on it at the reap are
     * released there. */
    march_auth_state           auth;
#ifdef MARCH_ASAN_BUILD
    /* ASan fiber-switch bookkeeping: this proc's own "fake stack" handle,
     * threaded through __sanitizer_start_switch_fiber/finish_switch_fiber
     * around every swapcontext() call that suspends or resumes it. Without
     * this, ASan is unaware that march's raw ucontext-based green threads
     * hop between independently-mmap'd stacks, and cannot correctly track
     * stack-use-after-return / stack-buffer-overflow across a switch. */
    void                       *asan_fake_stack;
#endif
#ifdef MARCH_TSAN_BUILD
    /* TSan fiber handle for this proc, created once (via __tsan_create_fiber)
     * at spawn time and passed to __tsan_switch_to_fiber before every
     * swapcontext() that resumes it. Same rationale as asan_fake_stack. */
    void                       *tsan_fiber;
#endif
#ifdef MARCH_DEBUG
    /* Regression tripwires for the single-owner run-queue invariant (build
     * with -DMARCH_DEBUG to arm; zero release-mode cost).  In the fixed
     * design these must NEVER fire:
     *   dbg_queued     — 1 while the proc sits in exactly one run structure
     *                    (a local deque or the global runq).  Enqueue sites
     *                    assert 0→1; dequeue sites assert 1→0, so a
     *                    double-enqueue aborts at the moment it happens.
     *   dbg_running_on — scheduler id + 1 while one scheduler is dispatched
     *                    (swapcontext-ed) into the proc, else 0.  A second
     *                    dispatcher aborts instead of corrupting the stack. */
    _Atomic int                 dbg_queued;
    _Atomic int                 dbg_running_on;
#endif
    /* Observe counters (R2 of specs/plans/2026-09-28-observe-recon-shell-plan.md),
     * last so no existing field moves, except slices and last_run_ms, which
     * sit beside `reductions` (above), on the line dispatch already writes.  Each has ONE writer, so it is bumped
     * with a relaxed load and store (march_proc_bump), never an atomic
     * read-modify-write; _Atomic because the observe walk reads them from
     * another thread.
     *   slices      — times a scheduler dispatched this proc (owner scheduler)
     *   last_run_ms — a coarse clock at the latest dispatch (march_now_ms
     *                 units): the preemption daemon's tick (1 ms), else the
     *                 scheduler's own, refreshed every 1024 dispatches and on
     *                 the idle path; never a clock read per dispatch
     *   msgs_in     — user messages this proc received (the receiver)
     *   msgs_out    — messages this proc sent that were enqueued (the sender)
     *   held        — user messages an Actor.call on this proc has taken off
     *                 the mailbox and will put back (not in mbox_count while
     *                 held; the proc itself writes it) */
    _Atomic uint64_t            msgs_in;
    _Atomic uint64_t            msgs_out;
    _Atomic int64_t             held;
    /* The String the actor's generated Name_inspect renderer stored through
     * march_actor_inspect_store, taken by actor_answer_inspect (R4).  Only
     * the actor's own green thread touches it. */
    void                       *inspect_out;
    /* A shell fragment's captured output (march_shell.c): when set, the print
     * primitives append to this buffer instead of writing to stdout.  Only
     * the proc's own green thread sets, clears and writes it. */
    struct march_out_capture   *out_capture;
    /* The pid index (+1; 0 = none) of the actor this proc runs, stored by
     * activate_actor_green_thread BEFORE the proc is published to senders, so
     * an actor that has not run yet already has one.  Read only by the trace
     * hooks (march_trace.h); never dereferences the actor's meta, which can be
     * retired while its proc still exists.  LAST, like the observe counters
     * above: placed earlier it shifted every field after it, and the
     * multi-producer send benchmark (4 senders into one mailbox) moved by
     * about 10%: a cache-line layout effect, not instructions. */
    _Atomic int64_t            actor_pid1;
    /* The loop host this proc belongs to (march_sched_host_spawn), or NULL
     * for every ordinary proc.  Set once at spawn, never changed.  A hosted
     * proc is only ever dispatched by its host, on the host's OS thread:
     * every enqueue goes to the host's run queue (proc_enqueue_woken), never
     * to a deque, the global runq or the pin queue, so it never migrates.
     * While queued there it is linked through `next`, like the global runq. */
    struct march_sched_host   *host;
    /* The pid registry chunk holding this proc's slot (registry_add). */
    void                      *reg_chunk;
    /* Nonzero while this green thread is inside march_logger_dispatch's
     * appender calls: its println / print_stderr lines go to the log buffer
     * (march_runtime.c, "Log output buffer") instead of one write(2) each.
     * march_panic clears it, so an appender that panics cannot leave it set. */
    int                        log_depth;
    /* march_drop_nested's state for this green thread (march_runtime.c,
     * "Deep drop without deep recursion"): drop_depth is nonzero while a
     * deep drop drains, and drop_q holds the children queued meanwhile.  The
     * queue is empty whenever drop_depth is 0; its buffer is kept for reuse
     * and freed with the proc. */
    int                        drop_depth;
    size_t                     drop_len;
    size_t                     drop_cap;
    void                      *drop_q;
} march_proc;

/* Bump a single-writer counter: relaxed load + store, the same instructions
 * as a plain increment (no lock prefix, no ldadd). */
#define march_proc_bump(field) \
    atomic_store_explicit(&(field), \
        atomic_load_explicit(&(field), memory_order_relaxed) + 1, \
        memory_order_relaxed)

/* Record how many messages the calling green thread's Actor.call is holding
 * off its mailbox (0 when it puts them back). */
void march_sched_set_held(int64_t n);

/* Count one remote send (Node.send) on the calling green thread's proc. */
void march_observe_count_send(void);

/* ── Scheduler (per OS-thread) ───────────────────────────────────────── */
typedef struct march_scheduler {
    march_deque     local_queue;  /* Work-stealing deque of RUNNABLE processes   */
    march_proc     *current;      /* Currently running process (NULL = in sched) */
    march_ctx       sched_ctx;    /* Scheduler context; processes yield here     */
    _Atomic int     running;      /* Non-zero while scheduler loop is active.
                                   * Atomic: written by the owning scheduler
                                   * thread, read concurrently by the preemption
                                   * daemon (preempt_daemon) to decide whom to
                                   * SIGUSR1 — a plain int there is a data race
                                   * (TSan: sched_loop write vs preempt_daemon
                                   * read). */
    /* Non-zero while a green thread is running on this scheduler (set just
     * before the switch into it, cleared when it switches back).  The
     * preemption daemon only ticks a busy scheduler: march_preempt_request
     * is ONE global flag, so a tick handled by an idle scheduler used to
     * preempt whatever ran on every other one -- a lone CPU-bound proc on a
     * 14-scheduler machine yielded ~7x per quantum and was stolen by an idle
     * scheduler almost every time (2026-10-07,
     * specs/progress/2026-10-07-binary-trees-static-nullary-and-idle-ticks.md).
     * Owner writes, the daemon and the tick handler read. */
    _Atomic int     busy;
    int             id;           /* Scheduler index (0..N-1)                    */
    pthread_t       thread;       /* OS thread handle (for schedulers 1..N-1)    */
    /* What this scheduler thread has done since the last march_sched_init;
     * see march_sched_thread_stat.  `started` is written by march_sched_run
     * before the thread exists; the rest only by the owning thread.  Every
     * access is a relaxed __atomic load/store (MARCH_SCHED_STAT_BUMP), so a
     * read from another thread is a defined but approximate snapshot, exact
     * once march_sched_run has returned. */
    int             started;      /* thread exists (scheduler 0: always)         */
    int             entered;      /* sched_loop was reached                      */
    int64_t         stat_dispatches;  /* green-thread dispatches                 */
    int64_t         stat_idle_polls;  /* loop turns that found nothing to run    */
    /* Coarse clock for march_proc.last_run_ms (march_now_ms units): refreshed
     * on the idle path and every 1024 dispatches, so a dispatch never reads
     * the clock.  Owner thread only. */
    int64_t         now_ms;
    /* Idle time (R2, C12 of the observe plan): nanoseconds this scheduler
     * spent asleep on the idle path, and the monotonic time its loop
     * started.  Utilisation = 1 - Δidle_ns / Δwall.  Only the idle path is
     * timed (two clock reads around the wait it already takes), so a
     * busy scheduler pays nothing.  Owner writes, the observe thread reads.
     * A wait can last up to 250 ms when the scheduler dozes, so the start
     * of the wait in progress (idle_since, 0 when not waiting) is published
     * too and readers add it in; idle_seq is odd while the owner updates
     * the pair, so a reader never counts one wait twice. */
    _Atomic uint64_t idle_ns;
    _Atomic uint64_t idle_since;
    _Atomic uint64_t idle_seq;
    _Atomic uint64_t started_ns;
    _Atomic int     preempt_tick; /* Set by the preemption daemon just before it
                                   * signals this thread; consumed by the
                                   * handler.  How the handler tells OUR tick
                                   * from a host's delivery of the same signal
                                   * (which it chains to the host's handler). */
    /* One deferred call to run on THIS scheduler's native OS-thread stack,
     * set by march_sched_run_on_sched_stack just before its green thread
     * switches back here, and run (then cleared) by sched_loop right after
     * the switch returns, before the proc is re-queued.  Owner thread only. */
    void          (*after_switch_fn)(void *);
    void           *after_switch_arg;
    /* Non-NULL for the scheduler struct embedded in a loop host
     * (march_sched_host): it is tl_sched only while that host dispatches one
     * of its procs, and has no deque anybody pops or steals from, so a spawn
     * on it goes to the global run queue.  NULL for g_scheds[]. */
    struct march_sched_host *host;
    _Atomic int     tls_live;     /* 1 only while this thread is inside
                                   * sched_loop, with its TLS materialised.
                                   * The preempt handler writes TLS only when
                                   * it reads 1; a tick delivered later (e.g.
                                   * during pthread_exit's TSD cleanup, when
                                   * a TLS access mallocs) is consumed and
                                   * dropped. */
    /* "Run next" slot: a proc a green thread running on this scheduler just
     * woke (march_sched_wake), run as soon as that green thread switches
     * out, ahead of the run queues, on this same thread -- no idle-wake
     * signal, no other thread involved.  Written with atomic exchange by
     * the waker (always this scheduler's own thread) and taken with atomic
     * exchange by the owner or, on its idle path, by another scheduler, so
     * a proc in it has exactly one taker.  See sched_take_runnext. */
    _Atomic(struct march_proc *) runnext;
    int             runnext_streak;  /* consecutive run-next dispatches (owner) */
#ifdef MARCH_ASAN_BUILD
    /* ASan fiber-switch bookkeeping for THIS scheduler's own native-thread
     * "fiber" (see march_proc.asan_fake_stack for the full rationale). */
    void           *asan_fake_stack;
#endif
#ifdef MARCH_TSAN_BUILD
    /* TSan fiber handle for THIS scheduler's own native OS-thread execution,
     * captured once via __tsan_get_current_fiber() at the top of sched_loop. */
    void           *tsan_fiber;
#endif
} __attribute__((aligned(64))) march_scheduler;  /* own cache lines: no false sharing between neighbours */

/* ── Public API ───────────────────────────────────────────────────────── */

/* Initialize the global scheduler.  Call once before any other sched fn. */
void         march_sched_init(void);

/* ocap phase 4: the address of the running green thread's authority slot
 * (march_proc.auth), or of this OS thread's own slot outside a green thread
 * (empty unless code there pushed one).  noinline: a migration barrier, like
 * march_sched_frame_slot (see march_sched_yield's comment). */
void **march_sched_auth_slot(void);
march_auth_state *march_sched_auth_state(void);

/* Number of OS scheduler threads this process resolved at march_sched_init:
 * the MARCH_NUM_SCHEDULERS environment request when it is usable, otherwise
 * the build's default (a compile-time pin, or one per online CPU), always
 * within [1, MARCH_MAX_SCHEDULERS].  Zero before the first march_sched_init. */
int          march_sched_num_schedulers(void);

/* How many CPUs this PROCESS may actually use: the machine's online CPUs,
 * narrowed by CPU affinity (docker --cpuset-cpus, k8s CPU pinning) and by the
 * cgroup CPU quota (docker --cpus, k8s CPU limits) where those apply.  At
 * least 1.  This is what the auto scheduler default is derived from, and it
 * is deliberately NOT sysconf(_SC_NPROCESSORS_ONLN), which reports the
 * machine and ignores both container mechanisms. */
int          march_sched_usable_cpus(void);

/* ── Preemption signal ─────────────────────────────────────────────────
 * The signal the preemption daemon delivers to scheduler threads.  SIGUSR1
 * unless configured, by $MARCH_PREEMPT_SIGNAL (read once, at first use) or by
 * march_sched_set_preempt_signal before the scheduler first runs.  Accepted:
 * USR1, USR2, and (Linux) RTMIN, RTMIN+<n>, or the equivalent numbers.  An
 * unusable value is reported on stderr and SIGUSR1 is used.
 *
 * Real-time signals QUEUE rather than coalesce: while a scheduler thread has
 * the signal masked (march_block_preempt around a slow syscall), every ~1ms
 * tick adds a queued delivery, counted against the user's RLIMIT_SIGPENDING.
 * That is why the default stays SIGUSR1 even on Linux.
 *
 * The runtime saves the signal's previous disposition when preemption starts,
 * chains to it for deliveries that are not its own ticks (another process's
 * kill, or a host's own use of the signal), and restores it when preemption
 * stops.  A previous SIG_DFL/SIG_IGN is not "chained" (SIG_DFL for SIGUSR1
 * would terminate the process): those deliveries are ignored, as before. */
int          march_preempt_signal(void);

/* Choose the preemption signal explicitly (an embedder that knows which
 * signals its host uses).  Returns 0, or -1 if the signal is not usable or
 * preemption is already running. */
int          march_sched_set_preempt_signal(int signo);

/* Run the scheduler loop until all spawned processes are DEAD.
 * Returns to the caller once all work drains.  Spawns N-1 worker threads
 * and runs scheduler 0 on the calling thread. */
void         march_sched_run(void);

/* Signal all scheduler workers to exit once the run-queue drains.
 * Must be called before march_sched_run() (inline path) or before
 * joining the background scheduler thread (background path). */
void         march_sched_request_shutdown(void);

/* Ask `p`'s blocking receive to give up and return MARCH_RECV_NO_MSG rather
 * than re-parking, then wake it so it observes that.  This is the ONLY way
 * to end an untimed march_sched_recv/_user without delivering a message:
 * plain march_sched_wake no longer suffices, because a wake with an empty
 * mailbox is indistinguishable from the benign send/consume race described
 * on march_proc.stop_requested and is therefore treated as spurious.
 * Idempotent; safe to call on a proc that is already dead or running. */
void         march_sched_request_stop(march_proc *p);

/* Spawn a new green thread.  Returns the new process, or NULL on failure.
 * Safe to call from within a running process (nested spawn). */
march_proc  *march_sched_spawn(void (*fn)(void *), void *arg);

/* Spawn a green thread pinned to scheduler 0 (see march_proc.pinned).  Used
 * for `main` when MARCH_PIN_MAIN=1 is set, so code that must run on the OS
 * main thread (Cocoa/GLFW window creation, some GUI toolkits) can be called
 * from `main` while the other scheduler workers keep running Tasks/pmap.
 * Procs spawned BY a pinned proc are not pinned. */
march_proc  *march_sched_spawn_pinned(void (*fn)(void *), void *arg);

/* Spawn a daemon green thread (see march_proc.is_daemon): daemons do not
 * keep the scheduler alive at shutdown.  Used for actor recv loops, which
 * park forever unless killed and must not prevent program exit once main
 * and all task procs have completed. */
march_proc  *march_sched_spawn_daemon(void (*fn)(void *), void *arg);

/* ── Loop hosts: green threads run by an OS thread that is not a scheduler ──
 * An event loop (the HTTP server's, march_http_evloop.c) wants to run each
 * piece of work as a green thread ON ITS OWN THREAD: work that never parks
 * finishes in place with one context switch in and one out, no hop to
 * another thread; work that parks (march_sched_wait_fd on a database socket,
 * a sleep, an actor call) suspends, the loop carries on, and the proc is
 * resumed by the loop when whatever it waits for wakes it.
 *
 * A hosted proc is a full march_proc (every park primitive, timers, the
 * fdwait poller, panics and catchers work unchanged) with one difference:
 * it never runs anywhere but its host.  march_sched_wake and every other
 * enqueue put it on the host's run queue and, when that queue was idle and
 * the waker is another thread, call the host's notify(notify_arg) -- under
 * the host's lock, so the loop can stop that by march_sched_host_close.
 * notify must be cheap and must not call back into the scheduler (an
 * EVFILT_USER trigger or an eventfd write).
 *
 * Every call below except march_sched_host_new is made by the host's own
 * OS thread, outside any green thread: the loop's native stack.  The first
 * spawn or run on a thread prepares it (signal altstack for green-stack
 * growth, allocator warm-up, TLS).  Reclamation: the host thread should be a
 * quiescent-state reader (march_reclaim_sched_attach, march_reclaim_quiescent
 * at the top of every loop turn, offline around its blocking wait), exactly
 * like sched_loop, because hosted code is green-thread code.
 *
 * Hosts are never freed (a dead proc's owner_sched still names the host's
 * scheduler struct for racy readers such as the observe walk). */
typedef struct march_sched_host march_sched_host;
march_sched_host *march_sched_host_new(void (*notify)(void *), void *notify_arg);
/* Spawn fn(arg) as a proc of [h] and run it now, until it returns or parks.
 * Returns 0, or -1 when no proc could be made (then fn has not run). */
int          march_sched_host_spawn(march_sched_host *h, void (*fn)(void *), void *arg);
/* Run each proc that is runnable on [h] right now, once (until it returns,
 * parks or yields).  Returns 1 if procs are runnable again afterwards (the
 * loop should poll without blocking), else 0. */
int          march_sched_host_run(march_sched_host *h);
/* Release mode (off by default; set before the first spawn): a hosted proc
 * stops being hosted the first time it switches out (parks or yields) and
 * runs from then on as an ordinary proc, on whichever scheduler wakes it --
 * it may migrate, like any proc.  Work that never parks still finishes
 * inside march_sched_host_spawn; work that waits gets every scheduler
 * thread for the rest of its run instead of sharing the host's one.  The
 * host's caller learns of a released proc's end its own way (the proc's
 * code tells it); march_sched_host_live stops counting it at release. */
void         march_sched_host_set_release(march_sched_host *h, int on);
/* march_epoch_advance calls this once a new code epoch is current: hosts give
 * back the pins on older epochs they were keeping for their next spawns. */
void         march_sched_hosts_drop_pins(void);
/* Procs of [h] that have not finished yet (host thread only). */
int64_t      march_sched_host_live(const march_sched_host *h);
/* No notify after this returns (the loop is about to close what notify
 * writes to).  Procs may still be woken and run by march_sched_host_run.
 * Required before the scheduler can shut down: a host holds on to a few of
 * its dead procs' counts for its next spawns (march_scheduler.c, "Host
 * credit"), and this gives them back. */
void         march_sched_host_close(march_sched_host *h);

/* Cooperatively yield the CPU back to the scheduler. */
void         march_sched_yield(void);

/* Run fn(arg) on a native OS-thread stack, never on a green thread's.
 * From a green thread: yields, the scheduler runs fn(arg) on its own stack
 * right after the switch (before re-queueing the caller), and the call
 * returns once the caller is resumed, so fn has finished by then.  Anywhere
 * else: calls fn(arg) directly.  For work that must not run on a green
 * stack: under ASAN, pthread_create from a green thread is a silent SIGSEGV
 * (specs/progress/2026-10-12-asan-ffi-blocking-worker-spawn-sigsegv.md). */
void         march_sched_run_on_sched_stack(void (*fn)(void *), void *arg);

/* Cooperatively yield until no OTHER process is runnable or mid-work
 * (RUNNABLE, RUNNING, PARKED, or WAITING with a non-empty mailbox).  This is
 * the in-scheduler implementation of run_until_idle(): callable only from
 * inside a green thread; a no-op otherwise. */
void         march_sched_wait_idle(void);

/* Decrement the reduction counter; yield automatically if budget runs out.
 * Call once per "reduction" (function application, match arm, etc.) in
 * compiled code to implement cooperative preemption. */
void         march_sched_tick(void);

/* Mark the current process DEAD and return control to the scheduler.
 * The process entry function's trampoline calls this automatically on
 * return; user code may also call it for early exit. */
void         march_sched_exit(void);

/* Return the currently running process (NULL if in scheduler context). */
march_proc  *march_sched_current(void);
/* The running frame's routing epoch, else its proc epoch (0 if neither).
 * What march_dispatch_enter_unit resolves against. */
uint32_t     march_sched_current_epoch(void);
/* Unit epoch before saved closure frames; generated service entries only. */
uint32_t     march_sched_work_epoch(void);
/* The next proc the running proc spawns starts held (epoch_holds = 1); see
 * march_proc.hold_next_spawn.  The stdlib-only builtin epoch_hold_next_spawn. */
void         march_sched_hold_next_spawn(void);
/* Spawn the compiled `main` green thread: like march_sched_spawn[_pinned]
 * (sched_pinned selects scheduler 0), pinned to the baseline image epoch.
 * A nonreturning old main intentionally retains that epoch. */
march_proc  *march_sched_spawn_main(void (*fn)(void *), void *arg,
                                    int sched_pinned);

/* Return 1 if the calling OS thread is running inside the scheduler loop, 0 otherwise.
 * Used to avoid launching a redundant background scheduler thread. */
int          march_sched_in_scheduler(void);

/* Return the total number of processes ever spawned since last init. */
int64_t      march_sched_total_spawned(void);

/* Send a message to a process. Enqueues msg and wakes the target if WAITING.
 * Safe to call from any process or from the scheduler context.
 * Returns MARCH_SEND_OK (0) on success, MARCH_SEND_DEAD (-1) if target is
 * NULL or DEAD, or MARCH_SEND_DROPPED (1) if the target's mailbox is at
 * capacity under MARCH_MBOX_DROP_NEW (message was NOT enqueued). Every
 * pre-Task-7 caller treats the return as "!= 0 means didn't enqueue"/ignores
 * it outright; MARCH_SEND_DROPPED is only ever produced once a caller has
 * opted in via march_sched_set_mbox_limit. */
int          march_sched_send(march_proc *target, void *msg);

/* ── Actor-event tracing hooks (march_trace.h) ────────────────────────────
 * g_introspect_armed: bit i set while trace session i records actor events
 * (Sent, Received, Spawned, Exited, Dropped).  Zero (the common case) costs
 * the send path one relaxed load of a line nothing writes and a never-taken
 * branch.  The hooks are defined in march_trace.c; this file carries weak
 * no-op defaults for builds without it (--compile-so, C harnesses), where
 * the word is never set so they are never called.  Every hook runs on the
 * caller's thread, lock-free, with no allocation, and never waits. */
typedef struct {
    _Atomic uint32_t word;
    char             pad[124];     /* the rest of a 128-byte line (Apple silicon's) */
} march_armed_line;
extern march_armed_line g_introspect_armed_line;
/* Alone on its line on purpose: every send loads it, and a neighbour that is
 * written (a stat counter, a lock) would turn each load into a coherence miss. */
#define g_introspect_armed (g_introspect_armed_line.word)
/* [sender] is the sending proc (NULL off a green thread), [target] the
 * receiving one (NULL: a message to nobody).  [msg] is only inspected for
 * its constructor tag, never its fields. */
void march_trace_ev_sent(march_proc *sender, march_proc *target, void *msg);
void march_trace_ev_received(march_proc *self, void *msg);
/* reason: MARCH_TRACE_DROP_*.  [target] may be NULL (a dead actor's proc is
 * gone); [target_pid] is then the pid index, else -2 to derive it. */
void march_trace_ev_dropped(march_proc *sender, march_proc *target,
                            int64_t target_pid, void *msg, int reason);
void march_trace_ev_spawned(march_proc *parent, int64_t parent_pid, int64_t child_pid);
void march_trace_ev_exited(march_proc *gt, int64_t pid, int reason);
/* Every entry point below that takes a `march_proc *` other than the caller's
 * own (send, send_control, wake, request_stop, set_mbox_limit, mbox_count)
 * requires the caller to hold it under the rule on march_proc: resolved in a
 * critical section the caller is still in.  march_sched_send may WAIT (a
 * MARCH_MBOX_BLOCK mailbox at capacity); it then suspends the caller's
 * critical section around the wait and re-resolves [target] by pid
 * afterwards, so after it returns the caller must treat every pointer it
 * resolved before the call as stale. */

/* Enqueue a reserved runtime control value. The message bypasses every user
 * mailbox capacity/overflow policy and is stored outside the user FIFO, so a
 * later DROP_OLD send cannot evict it. Ownership matches march_sched_send. */
int          march_sched_send_control(march_proc *target, void *msg);
/* Like march_sched_send onto the user queue, ignoring the mailbox limit and
 * policy (the inspect request; see its definition). */
int          march_sched_send_unlimited(march_proc *target, void *msg);

/* Set a mailbox capacity + overflow policy on a process. limit <= 0 means
 * unbounded (MARCH_MBOX_UNBOUNDED is the default set at spawn). Safe to call
 * while senders are concurrently active — both fields are written under
 * mbox_lock. */
void         march_sched_set_mbox_limit(march_proc *p, int64_t limit,
                                        march_mbox_policy policy);

/* Register the disposer called for a message dropped by mailbox-overflow
 * policies (DROP_NEW's rejected message, DROP_OLD's evicted message) and for
 * every message still queued in a dead proc's mailbox at reap time. The full
 * runtime (march_runtime.c) registers a real march_decrc-based dtor (Task
 * 14); until then, or in the standalone scheduler unit tests that link
 * march_scheduler.c alone, dropped/orphaned messages are leaked-with-count
 * (see MARCH_STAT_MSGS_DROPPED) rather than freed — the default is a no-op.
 *
 * Re-entrancy contract: the dtor MAY re-enter scheduler send/recv paths; it
 * is never called with any scheduler lock held. This is load-bearing, not a
 * nicety — march_decrc's free path can invoke an arbitrary FFI-registered C
 * dtor (march_run_resource_dtor), and a dtor that sends a message or
 * otherwise touches a mailbox on cleanup would deadlock (or, on a
 * non-reentrant spinlock, corrupt state) if it were called while this
 * module's own mbox_lock were held. Every call site collects the message(s)
 * to dispose under the lock, releases the lock, and only then invokes the
 * dtor. */
void         march_sched_set_msg_dtor(void (*fn)(void *));

/* Return the current mailbox depth (number of undelivered messages) for a
 * process. Relaxed atomic read — safe to call from any thread without
 * mbox_lock. Returns 0 if p is NULL. */
int64_t      march_sched_mbox_count(march_proc *p);
/* User messages an Actor.call on [p] holds off its mailbox right now (the
 * proc's own `held`); not part of march_sched_mbox_count. */
int64_t      march_sched_held_count(march_proc *p);

/* ── Cross-file stat counters (indices 3-5 and 7 of march_sched_stat) ───
 * Reserved slots bumped from outside march_scheduler.c (march_runtime.c and
 * later scheduler features) through one entry point, so new counters don't
 * need new symbols, just a new reserved index.  Split per thread: several are
 * bumped for every green thread that dies, and one shared word for each would
 * be written by every core on every HTTP request. */
void         march_stat_bump(int which);
#define MARCH_STAT_STACK_FAIL       3
#define MARCH_STAT_MSGS_DROPPED     4
#define MARCH_STAT_STACKS_RECYCLED  5
/* Index 6 of march_sched_stat is pending timers, read from the timer heap,
 * not from this array. */
#define MARCH_STAT_CTX_RELEASED     7   /* execution contexts freed at proc death */
#define MARCH_STAT_PROCS_FREED      8   /* proc structs freed after their grace period */
/* Index 9 of march_sched_stat is proc structs retired and still waiting for
 * their grace period: retired (reap count) minus freed. */
#define MARCH_STAT_PROCS_RETIRED    9
#define MARCH_STAT_METAS_FREED     10   /* dead actors' metas freed after their grace period */
/* Index 11 of march_sched_stat is actor metas retired and still waiting for
 * their grace period: retired minus freed (both bumped by march_runtime.c). */
#define MARCH_STAT_METAS_RETIRED   11
#define MARCH_STAT_PROCS_SPAWNED   12   /* read as index 1 */

/* Observability: a single raw stat read by index. See the index contract in
 * march_stat_bump's comment above and stdlib/scheduler.march's `stat`
 * doc. Unknown indices return 0 (forward-compatible with new counters). */
int64_t      march_sched_stat(int64_t which);

/* Index 12 of march_sched_stat: Actor.calls waiting for an answer (the
 * open-call table, march_runtime.c "Open calls"). Not a slot of the stat
 * array (slot 12 is MARCH_STAT_PROCS_SPAWNED, read as index 1). */
int64_t      march_open_calls_count(void);

/* Per-scheduler-thread counters, for answering "did scheduler N ever run
 * anything" from outside the runtime (test/test_scheduler_count.c prints them
 * when a thread goes unobserved).  Returns -1 for a scheduler index outside
 * the current count or an unknown `which`. */
#define MARCH_THREAD_STAT_STARTED     0   /* 1 if its OS thread was created    */
#define MARCH_THREAD_STAT_ENTERED     1   /* 1 if it reached its dispatch loop */
#define MARCH_THREAD_STAT_DISPATCHES  2   /* green-thread dispatches           */
#define MARCH_THREAD_STAT_IDLE_POLLS  3   /* loop turns with nothing to run    */
int64_t      march_sched_thread_stat(int sched_id, int which);

/* Monotonic nanoseconds (CLOCK_MONOTONIC), and a scheduler's idle_ns /
 * started_ns (0 for an index outside the current count). */
uint64_t     march_mono_ns(void);
uint64_t     march_sched_idle_ns(int sched_id);
uint64_t     march_sched_started_ns(int sched_id);

/* Sentinel returned by march_sched_recv when the process was woken without a
 * message (killed or spurious wakeup).  This is the address of a static C
 * variable — never a valid March heap object or tagged integer.
 *
 * March zero-arg constructors (e.g. Inc()) are legitimately represented as
 * the null pointer (inttoptr i64 0), so callers MUST test against
 * MARCH_RECV_NO_MSG rather than against NULL / 0. */
extern int march_recv_no_msg_sentinel;
#define MARCH_RECV_NO_MSG ((void *)&march_recv_no_msg_sentinel)

/* Receive the next message from the current process's mailbox.
 * If the mailbox is empty, parks the process as PROC_WAITING and yields
 * to the scheduler.
 *
 * Returns the message pointer on success (may be NULL for zero-arg
 * constructors!), or MARCH_RECV_NO_MSG if woken without a message. */
void        *march_sched_recv(void);

/* Receive user traffic only. Actor dispatch loops use this so reserved
 * control values remain available to an explicit language-level receive(). */
void        *march_sched_recv_user(void);

/* Try to receive without blocking. Returns the message if available,
 * NULL if mailbox is empty. Does not yield. */
void        *march_sched_try_recv(void);

/* Non-blocking receive that distinguishes "empty mailbox" from a legitimate
 * NULL message (zero-arg constructors are msg=NULL).  Returns 1 and writes
 * the message to *out if a mailbox node existed, else returns 0. */
int          march_sched_try_recv2(void **out);

/* Wake a WAITING process and re-enqueue it. No-op if not WAITING.
 * Safe to call from any context. */
void         march_sched_wake(march_proc *target);

/* Park the calling green thread: set PROC_PARKED and swapcontext back to its
 * owning scheduler, returning only once some other context has woken it via
 * march_sched_wake(march_sched_current()) (which transitions it back through
 * RUNNABLE -> RUNNING before resuming here).  A no-op if called outside the
 * scheduler (march_sched_current() == NULL).
 *
 * Unlike march_sched_recv, this does not touch the mailbox and registers no
 * wake condition itself — the caller is responsible for arranging, BEFORE
 * calling this, that something will eventually call march_sched_wake on the
 * current proc, and must re-check its own wait condition after this returns
 * (wakeups may be delayed by the PARKED->WAITING handshake but are never
 * spurious in current callers; still, don't assume the condition changed
 * without checking). */
void         march_sched_park_self(void);

#define MARCH_PARK_WOKEN   0
#define MARCH_PARK_TIMEOUT 1
/* CLOCK_MONOTONIC milliseconds. */
int64_t march_now_ms(void);
/* Park until woken or deadline (march_now_ms clock). Spurious returns
 * possible with either code; callers loop on their own condition. */
int march_sched_park_self_until(int64_t deadline_ms);

/* sleep_ms(ms): park the calling green thread for at least ms, holding no
 * scheduler thread.  The March-level sleep (retry backoff, test pacing); a
 * program used to shell out to `sleep` for this, holding the thread. */
void march_sleep_ms(int64_t ms);

/* Like march_sched_recv, but bounded by a deadline (march_now_ms clock)
 * instead of blocking forever: holds the mailbox lock across BOTH the
 * emptiness check and the PROC_PARKED store (same discipline as
 * march_sched_recv) so a concurrent march_sched_send can never observe this
 * process as PROC_RUNNING in the gap between the two -- unlike pairing
 * march_sched_try_recv2 with march_sched_park_self_until, which has exactly
 * that lost-wakeup window.
 *
 * Returns the message pointer on success, or MARCH_RECV_NO_MSG if the
 * deadline passed OR the process was woken spuriously with an empty
 * mailbox before the deadline -- callers must re-check march_now_ms()
 * against their own deadline to tell the two apart and loop if time
 * remains (same contract as march_sched_park_self_until). */
void *march_sched_recv_until(int64_t deadline_ms);
void *march_sched_recv_user_until(int64_t deadline_ms);

/* Selective receive, for a wait that must not consume messages it is not
 * waiting for (march_actor_call).  The _seq receives are the user-only ones
 * above, also reporting the popped message's enqueue_seq; a message the
 * caller does not want goes back with march_sched_requeue_user_front, which
 * puts msgs[0..n) at the head of the CURRENT proc's user mailbox, in order,
 * with their original sequence numbers. */
/* Epoch markers (plan II.4.6).  send_marker enqueues [msg] as a marker node
 * stamped [epoch] in [target]'s USER mailbox, bypassing the overflow policy
 * and never blocking: MARCH_SEND_OK, or MARCH_SEND_DEAD (the caller keeps
 * [msg]).  recv_actor is the actor loop's receive: the head of the user
 * mailbox INCLUDING markers, with its stamp and marker flag.  take_markers
 * unlinks, in order, the current proc's queued markers stamped <= [upto]
 * (a forced marker: the soft drain deadline, or an early advance).  Every
 * other receive skips markers and leaves them where they are. */
int   march_sched_send_marker(march_proc *target, void *msg, uint32_t epoch);
void *march_sched_recv_actor(uint32_t *epoch_out, int *marker_out);
/* march_sched_recv_actor, also returning the dequeued node's delivery
 * origin (follow-up 1; 0/0 for a local message). */
void *march_sched_recv_actor_ex(uint32_t *epoch_out, int *marker_out,
                                int64_t *conn_out, int64_t *seq_out);
/* The delivery origin every message THIS thread enqueues from now on
 * carries: set by the cluster node's data reader around one remote
 * delivery's route, cleared after (0/0).  Thread-local: a route runs to
 * completion in the reader task's turn without a yield. */
void  march_sched_delivery_origin_set(int64_t conn, int64_t seq);
void  march_sched_delivery_origin_clear(void);
int   march_sched_take_markers(uint32_t upto, void **msgs, uint32_t *epochs,
                               int max);
/* Dispose of a marker the scheduler must drop (a dead proc's mailbox). */
void  march_sched_set_marker_dtor(void (*fn)(void *msg, uint32_t epoch));
/* The stamp of the last message the current proc received (see
 * march_proc.last_recv_epoch). */
uint32_t march_sched_last_recv_epoch(void);
/* Test seam: when non-zero, every node is stamped with this epoch instead
 * of the sender's.  0 in production. */
extern _Atomic(uint32_t) march_sched_test_stamp;
/* The epoch a message sent now by the current thread is stamped with. */
uint32_t march_sched_send_epoch(void);
/* The hard drain deadline for non-actor procs (II.4.7): request a stop on
 * every live proc that is not an actor green thread and whose code epoch is
 * in (0, upto].  A blocking receive then returns "stop"; a proc computing
 * without receiving runs on (the scheduler is cooperative).  Returns the
 * number of procs told. */
int64_t march_sched_stop_epoch(uint32_t upto);
/* Unwind the running task to its trampoline if its cancellation was
 * requested (march_proc.task_jmp); a no-op otherwise.  See march_scheduler.c. */
void    march_sched_cancel_point(void);
/* Spawn with the CURRENT epoch rather than the spawner's: a supervisor
 * restart, which D11 says runs the new code. */
march_proc *march_sched_spawn_current(void (*fn)(void *), void *arg);
/* A runtime-internal timer proc: a daemon (does not keep the scheduler alive)
 * that is unpinned (code_epoch 0: holds no epoch, and a drain never stops
 * it).  The hot-reload hard drain deadline runs on one. */
march_proc *march_sched_spawn_daemon_unpinned(void (*fn)(void *), void *arg);
void *march_sched_recv_user_seq(uint64_t *seq_out);
void *march_sched_recv_user_until_seq(int64_t deadline_ms, uint64_t *seq_out);
/* As march_sched_requeue_user_front, restoring each message's stamp. */
void  march_sched_requeue_user_front_epochs(void *const *msgs,
                                            const uint64_t *seqs,
                                            const uint32_t *epochs,
                                            int64_t n);
void  march_sched_requeue_user_front(void *const *msgs, const uint64_t *seqs,
                                     int64_t n);

/* Park the current green thread until [fd] is readable (want_write = 0) or
 * writable (want_write = 1), or until deadline_ms (march_now_ms clock;
 * deadline_ms <= 0 means no deadline).  The waiting OS thread runs other
 * green threads meanwhile: this is what a blocking socket call must go
 * through so that N green threads waiting on sockets do not need N scheduler
 * threads (specs/progress/2026-09-16-park-socket-waits.md).
 *
 * Returns MARCH_FDWAIT_READY, MARCH_FDWAIT_TIMEOUT, or MARCH_FDWAIT_ERROR with
 * errno set.  Readiness is a hint, exactly as poll()'s is: the caller makes
 * the syscall and handles EAGAIN/EOF itself.  Off a green thread, or before the
 * preempt daemon (which services the poller) is running, it degrades to a
 * blocking poll(), so every caller keeps working in every mode.
 *
 * Do NOT call it with SIGUSR1 masked (march_block_preempt): parking switches
 * this OS thread to another green thread, which would then run unpreemptable.
 * Mask around the syscall that follows, not around the wait. */
#define MARCH_FDWAIT_READY    1
#define MARCH_FDWAIT_TIMEOUT  0
#define MARCH_FDWAIT_ERROR   -1

/* getaddrinfo(3) without holding this scheduler thread: the lookup runs on
 * a helper pthread and the calling green thread parks until it is done.  A
 * slow resolver (a remote DNS, a stalled /etc/hosts lookup) then stalls one
 * green thread, not a scheduler.  Same return as getaddrinfo; the caller
 * owns *res and frees it with freeaddrinfo.  Outside a scheduler, or when
 * the helper cannot be created, it is a plain getaddrinfo with SIGUSR1
 * masked (the call is not async-signal-safe on macOS). */
struct addrinfo;
int march_sched_getaddrinfo(const char *host, const char *port,
                            const struct addrinfo *hints, struct addrinfo **res);

/* Wait until ANY of fds[0..n-1] (n <= 4) is readable, or the deadline.
 * Returns index + 1 of a ready fd (the first found; readiness is a hint,
 * confirm with a zero-timeout poll), MARCH_FDWAIT_TIMEOUT (0) or
 * MARCH_FDWAIT_ERROR (-1): the same three-way shape as march_sched_wait_fd,
 * and the same contract -- never call it under the preempt mask. */
int march_sched_wait_fds(const int *fds, int n, int64_t deadline_ms);
/* The same for a runtime daemon that serves until the program ends: also
 * returns MARCH_FDWAIT_ERROR with ECANCELED once the scheduler shuts down (or
 * the proc is told to stop, march_sched_request_stop), and from then on at
 * once.  The daemon must then end: the scheduler waits for it. */
int march_sched_wait_fds_or_stop(const int *fds, int n, int64_t deadline_ms);
/* pthread_join each of threads[0..n-1] without holding a scheduler.
 *
 * On a green thread the joins run on a detached helper thread and the caller
 * parks, so its scheduler thread goes on running other procs.  A server whose
 * main green thread waited for its OS threads with a plain pthread_join (or
 * sat in a select() accept loop) held a scheduler for the life of the
 * process; with one scheduler per CPU, a one-CPU machine then had none left,
 * and anything a handler started on the scheduler (Task.async, an actor
 * call) waited for ever.  Off a scheduler, or if the helper cannot start, it
 * joins in place outside QSBR mode. */
void march_sched_join_threads(pthread_t *threads, int n);

int march_sched_wait_fd(int fd, int want_write, int64_t deadline_ms);
/* march_sched_wait_fd for a caller that has just seen the fd NOT ready (a
 * MSG_DONTWAIT recv that returned EAGAIN): the same wait without the
 * zero-timeout poll() it starts with, which would only say "not ready"
 * again.  That probe is a full syscall, and a database read (send the query,
 * read the reply that cannot be there yet) used to pay it on every query. */
int march_sched_wait_fd_unready(int fd, int want_write, int64_t deadline_ms);
/* Whether waits on [fd] are cancelled (march_sched_fdwait_cancel): a caller
 * that reads before it waits checks this first, so a cancelled fd fails with
 * ECANCELED exactly as its wait would.  Lock-free. */
int march_sched_fdwait_cancelled(int fd);

/* Cancel every wait on [fd], now and until march_sched_fdwait_forget(fd).
 *
 * The handle box (march_handle.c) calls it when a Socket, Listener, Udp
 * socket or TLS connection is closed while another task may be parked on the
 * descriptor.  shutdown() alone does not wake such a task everywhere: on
 * macOS it fails with ENOTCONN on a listening socket and on an unconnected
 * UDP socket, and the kqueue filter never fires.  Every green thread parked
 * in march_sched_wait_fd / march_sched_wait_fds on [fd] wakes, and those
 * calls (and every later one on [fd], until the forget) return
 * MARCH_FDWAIT_ERROR with errno ECANCELED, so the raw socket call fails and
 * the stdlib reports Err(Closed).  A blocking (off-scheduler) wait on a
 * descriptor a handle box owns (march_sched_fdwait_own) notices within about
 * 100 ms.
 *
 * The descriptor stays open (the box still holds it) until the last use in
 * flight leaves; the box then calls march_sched_fdwait_forget(fd) just before
 * close(fd), so a reused descriptor number never inherits the cancellation. */
void march_sched_fdwait_cancel(int fd);
void march_sched_fdwait_forget(int fd);

/* Mark [fd] as owned by a handle box (owned = 1, from march_handle_new) or
 * no longer (0, at its release or detach).  Only an owned descriptor can be
 * cancelled, so only a blocking wait on one polls in slices to notice a
 * cancellation; every other blocking wait keeps a single poll. */
void march_sched_fdwait_own(int fd, int owned);

/* errno of the OS thread running the caller NOW.  Read errno through this,
 * never directly, in a function that parked earlier in the same activation
 * (march_sched_wait_fd and friends): the green thread may resume on another
 * scheduler thread, and glibc declares __errno_location() const, so clang
 * reuses the errno ADDRESS it computed before the park -- the old thread's.
 * Same hazard as the tl_sched hoisting described at march_sched_send's
 * migration barrier.  Not an issue before the first park, or on macOS
 * (__error() is not const), but a helper call costs nothing. */
int march_errno_now(void);

/* errno = [e] on the OS thread running the caller NOW.  The write side of the
 * same hazard: after a park, a direct `errno = ...` lands on the old thread's
 * errno -- both losing the value the caller meant to set and corrupting a
 * scheduler thread that is running something else. */
void march_errno_set(int e);

/* Return the process with the given PID, or NULL if it has been reaped (or
 * was never spawned).  O(1) array lookup by PID, lock-free.
 *
 * The CALLER MUST BE INSIDE A CRITICAL SECTION (march_reclaim_enter, or any
 * scheduler thread between dispatches), and the result is valid only until
 * that critical section ends: this is the resolver for every holder that
 * stores a pid because it can outlive the proc (see march_proc's LIFETIME
 * comment).  A non-NULL result cannot be freed before the critical section
 * ends, but it may already be DEAD (its reap can race the lookup): every
 * caller treats DEAD as "gone". */
march_proc  *march_sched_find(int64_t pid);
/* Bytes the pid registry holds now (directory + live chunks); for leak tests. */
int64_t      march_sched_registry_bytes(void);

/* ── send_after / cancel_timer (specs/progress/2026-08-12-language-level-
 * timers.md) — a SEND-kind entry in the same timer min-heap that already
 * backs march_sched_park_self_until/march_sched_recv_until, but firing
 * delivers a message (march_sched_send) instead of only waking a proc.
 *
 * Schedule `msg` for delivery to `target` at `deadline_ms` (march_now_ms
 * clock, absolute — same convention as march_sched_park_self_until/
 * march_sched_recv_until; the caller adds the delay). `target` may be NULL
 * (actor never spawned, or already known dead) -- treated uniformly with a
 * target that dies before the deadline: at fire time msg is disposed via
 * the registered message dtor (march_sched_set_msg_dtor) instead of sent.
 *
 * RC contract: receives exactly one owned reference to `msg` (same as
 * march_sched_send) and exactly one owned reference to `token` (may be
 * NULL, meaning "no cancellation support" -- the entry is simply never
 * checked for cancellation). Both are released exactly once, when
 * timer_service pops this entry -- fired, disposed, or skipped as
 * cancelled makes no difference to that release. `token`'s reference is
 * released via the registered ops (march_sched_set_timer_token_ops), never
 * by this module directly -- march_scheduler.c has no dependency on
 * March's GC (march_incrc/march_decrc); see march_sched_set_msg_dtor's own
 * doc comment for the identical rationale on the message side.
 *
 * Design decision: a pending SEND-kind entry does NOT count as "work
 * pending" for march_sched_wait_idle (unlike a WAKE-kind park/recv
 * deadline, which does). A long send_after would otherwise keep
 * run_until_idle() -- the test-harness idle-drain primitive -- from ever
 * returning; a real server drives its event loop via march_sched_run() (or
 * stays alive on non-daemon procs / other actors), which is unaffected by
 * this and still delivers the message on schedule regardless of what
 * wait_idle reports. See the timers_pending loop in
 * march_sched_wait_idle's body for the corresponding kind check. */
void march_sched_send_after(march_proc *target, void *msg, void *token,
                            int64_t deadline_ms);
/* The entry stores [target]'s PID, never the pointer (a timer outlives the
 * proc it names), and resolves it at fire time.  [target] itself follows the
 * usual rule: the caller resolved it inside a critical section it still
 * holds, or NULL. */

/* march_timer_cancel (the March-facing cancel_timer builtin) is declared in
 * march_runtime.h, not here -- it needs march_decrc to release the token's
 * reference, which this module (march_scheduler.c) deliberately has no
 * dependency on; see this file's own module-level rationale for why. */

/* Register the callbacks used to check/release a SEND-kind timer entry's
 * cancellation token, mirroring march_sched_set_msg_dtor's indirection (and
 * re-entrancy contract: never called with any scheduler lock held) so this
 * module stays free of any direct dependency on March's GC. Until
 * registered (or in the standalone scheduler unit tests that link
 * march_scheduler.c alone), every SEND-kind entry is treated as
 * never-cancelled -- is_cancelled defaults to "always false" -- and
 * release is a no-op (token, if any, is simply not freed). */
void march_sched_set_timer_token_ops(int64_t (*is_cancelled)(void *token),
                                     void (*release)(void *token));

/* ── Phase 4: compiled-code reduction counting ────────────────────────── */

/* Thread-local reduction budget for LLVM-compiled code.
 * The LLVM backend emits a load/decrement/store of this variable at every
 * function prologue (or TCO loop header). Declared extern so the compiled
 * LLVM IR module can reference it as an external thread_local global.
 *
 * volatile: the preemption signal handler (SIGUSR1) zeroes this from within
 * the scheduler thread's signal context.  volatile prevents the compiler
 * from keeping the value in a register across the signal delivery point. */
extern volatile _Thread_local int64_t march_tls_reductions;

/* Preemption request flag — a PLAIN (deliberately non-thread-local) global,
 * read by every compiled function on entry.
 *
 * Why not march_tls_reductions?  Compiled code used to load/decrement/store
 * that _Thread_local counter on every call.  Thread-local access is not a
 * plain load on either supported platform: on Darwin/arm64 the symbol is a
 * TLV descriptor and each access compiles to `adrp; ldr; blr` — an INDIRECT
 * CALL into the resolver — and on Linux/arm64 PIE it goes through a TLSDESC
 * call.  A non-inlinable call on every function entry also forces a frame and
 * register spills a leaf-ish function would not otherwise need.  Measured on
 * bench/fib.march (330M calls): 0.63s with the TLS check vs 0.36s without,
 * i.e. the check cost 1.75x on call-dense recursive code.
 *
 * A plain global is `adrp; ldr` with no call, and — critically — it is only
 * ever READ on the hot path, so the cache line stays shared across scheduler
 * threads instead of ping-ponging on a per-call store.
 *
 * Set by the SIGUSR1 preemption handler on whichever scheduler threads the
 * daemon signals each quantum; cleared by march_yield_from_compiled().
 *
 * SEMANTIC NOTE — this is a per-process request, not a per-thread one.  The
 * daemon signals every scheduler thread each quantum, so previously each
 * thread yielded every quantum.  Now the first thread to observe the flag
 * clears it, so a given thread is preempted on average every
 * (num_schedulers x quantum) rather than every quantum.  Preemption remains
 * bounded and starvation-free in expectation; only the per-thread latency
 * relaxes.  The count-based trigger (yield every MARCH_REDUCTION_BUDGET
 * calls, independent of the timer) is intentionally gone: at 4000 calls it
 * fired within microseconds on call-dense code, vastly more often than the
 * 1ms quantum required, and it was pure overhead.
 *
 * volatile for the same reason as march_tls_reductions: the value must be
 * re-read rather than cached in a register across a signal delivery point. */
extern volatile int64_t march_preempt_request;

/* Every C-side write of march_preempt_request goes through this: a relaxed
 * atomic store, which on arm64/x86-64 is the same single store instruction
 * as the plain volatile one (no fence), but is not a data race in the C11
 * sense.  The writers are the preemption signal handler, the yield path and
 * cancellation, on different threads.  A plain store there is a race TSAN
 * reports, and a report raised INSIDE the signal handler can self-deadlock
 * TSAN (specs/progress/2026-10-11-macos-tsan-scheduler-wedge.md).  Compiled
 * code's `load volatile` read is uninstrumented and stays as it is. */
#define MARCH_PREEMPT_REQUEST_SET(v) \
    __atomic_store_n(&march_preempt_request, (int64_t)(v), __ATOMIC_RELAXED)

/* Called by compiled code when march_preempt_request is set.
 * Clears the request, refills the reduction budget, and cooperatively yields
 * back to the scheduler via march_sched_yield(). No-op outside a
 * scheduler context (e.g. when running without the green-thread runtime). */
void march_yield_from_compiled(void);

/* ── Phase 5A: signal-based preemption ───────────────────────────────── */

/* Start/stop the preemption daemon thread.  Called from march_sched_run().
 * The daemon sends SIGUSR1 to each active scheduler thread every
 * MARCH_QUANTUM_US microseconds, zeroing march_tls_reductions so that the
 * next march_sched_tick() triggers a cooperative yield.
 *
 * march_sched_preempt_start() must be called AFTER all scheduler pthread_t
 * handles have been stored (i.e. after spawning worker threads).
 * march_sched_preempt_stop() signals the daemon to exit and joins it. */
void march_sched_preempt_start(void);
void march_sched_preempt_stop(void);

/* ── Phase 5B: cancellation tokens ──────────────────────────────────── */

/* A cancellation token: a single atomic flag shared between a task group
 * and the tasks spawned within it.  When cancelled, tasks check
 * march_cancel_token_is_cancelled() at yield points and exit early.
 *
 * A token is an ordinary march_alloc'd, RC'd March heap cell, laid out
 * [rc][tag][pad][cancelled@16] (24 bytes, tag MARCH_CANCEL_TOKEN_TAG in
 * march_runtime.h), exactly like send_after's TimerRef token.  It has to be:
 * a CancelToken is a March value (TCon "CancelToken"), so Perceus inserts
 * inc_rc/dec_rc on it like on any other heap value, and those operate on
 * word 0.  It used to be a bespoke malloc'd {int cancelled; int refcount},
 * so the first inc_rc of a token used twice (`task_is_cancelled(t)` and then
 * `task_cancel(t)`) added 1 to `cancelled`: compiled code answered `true`
 * before any cancel, and a spawned task saw its token as already cancelled
 * (specs/progress/2026-11-11-compiled-task-is-cancelled-true-before-cancel.md).
 *
 * march_cancel_token_new lives in march_runtime.c (it needs march_alloc);
 * march_cancel_token_ref/_unref are march_incrc/march_decrc on the cell. */
typedef struct march_cancel_token {
    int64_t          rc;         /* march_hdr.rc                          */
    int32_t          tag;        /* MARCH_CANCEL_TOKEN_TAG                */
    int32_t          pad;
    _Atomic int64_t  cancelled;  /* 0 = active, 1 = cancelled             */
} march_cancel_token;

/* Allocate a new cancel token (rc=1, cancelled=0).  march_runtime.c. */
march_cancel_token *march_cancel_token_new(void);

/* Atomically cancel the token.  All tasks holding a reference will see
 * march_cancel_token_is_cancelled() return 1 at their next check.
 * Borrows tok (lib/tir/borrow.ml extern_borrow_table). */
void march_cancel_token_cancel(march_cancel_token *tok);

/* Return 1 if the token has been cancelled, 0 otherwise.  Borrows tok. */
int64_t march_cancel_token_is_cancelled(march_cancel_token *tok);

/* Increment reference count (for task spawn that copies the token pointer). */
void march_cancel_token_ref(march_cancel_token *tok);

/* Decrement reference count (march_decrc); frees the cell at zero. */
void march_cancel_token_unref(march_cancel_token *tok);

/* Spawn a green thread with an associated cancel token.  The process holds
 * its own reference to tok until it first runs: it checks the token once,
 * releases that reference, and skips fn if the token was cancelled.
 * Returns the new process, or NULL on failure. */
march_proc *march_sched_spawn_with_cancel(void (*fn)(void *), void *arg,
                                          march_cancel_token *tok);

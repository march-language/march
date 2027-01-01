/* march_scheduler.c — M:N multi-thread green-thread scheduler with
 * work-stealing deques and mailbox message passing.
 *
 * Design
 * ──────
 * N OS threads each run a scheduler loop.  Each scheduler owns a Chase-Lev
 * work-stealing deque of RUNNABLE processes.  The owner pushes/pops from the
 * bottom (LIFO for cache locality).  Idle schedulers steal from others'
 * tops (FIFO for load balance).
 *
 * Scheduling policy: per-thread LIFO with work-stealing.
 *   1. Pop the next RUNNABLE process from the local deque.
 *   2. If empty, attempt to steal from a random other scheduler.
 *   3. If stolen or local: reset reduction budget, swapcontext into process.
 *   4. On return: if RUNNABLE, push back to local deque; if DEAD, reap it and
 *      retire the struct to march_reclaim (freed after a grace period).
 *      If WAITING, leave parked — a sender will re-enqueue via wake.
 *   5. If all deques empty and g_live_procs == 0, set g_all_done and exit.
 *
 * Pinned procs (march_proc.pinned, set by march_sched_spawn_pinned): every
 * enqueue goes to a scheduler-0-only FIFO (the "pin queue") that only
 * scheduler 0 — the thread that called march_sched_run — ever pops, so the
 * proc always executes on that OS thread.  Used for `main` under
 * MARCH_PIN_MAIN=1 (Cocoa/GLFW main-thread requirement).  See pin_runq_push.
 *
 * Context switching
 * ─────────────────
 * ucontext_t / makecontext / swapcontext provide stackful coroutines.
 * Each process's ucontext points to its own mmap'd stack.  The trampoline
 * wraps the user function and calls march_sched_exit() on return.
 *
 * Each process stores an owner_sched pointer set by the scheduler before
 * swapcontext.  The trampoline uses this to return to the correct scheduler.
 */

/* _XOPEN_SOURCE must come before all system headers (see march_scheduler.h).
 * Also needed: _DARWIN_C_SOURCE on macOS to expose getpagesize without
 * relying on the deprecated extension path.
 * On Linux, _GNU_SOURCE exposes MAP_ANONYMOUS which _XOPEN_SOURCE=700 hides. */
#ifndef _XOPEN_SOURCE
#  define _XOPEN_SOURCE 700
#endif
#if defined(__APPLE__) && !defined(_DARWIN_C_SOURCE)
#  define _DARWIN_C_SOURCE
#endif
#if defined(__linux__) && !defined(_GNU_SOURCE)
#  define _GNU_SOURCE
#endif

#include "march_scheduler.h"
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>     /* nanosleep */
#include <unistd.h>   /* sysconf */
#include <errno.h>    /* errno, ERANGE (MARCH_NUM_SCHEDULERS parsing) */
#include <poll.h>     /* march_sched_wait_fd's blocking fallback */
#include <limits.h>   /* INT_MAX, same */
#if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
#  include <sys/event.h>
#  define MARCH_FDWAIT_KQUEUE 1
#elif defined(__linux__)
#  include <sys/epoll.h>
#  include <sys/eventfd.h>   /* the poke channel of a polling scheduler */
#  define MARCH_FDWAIT_EPOLL 1
#endif

/* macOS spells it MAP_ANON; Linux spells it MAP_ANONYMOUS.  Both platforms
 * define MAP_ANON as well, so we only need the reverse fallback. */
#ifndef MAP_ANON
#  define MAP_ANON MAP_ANONYMOUS
#endif

/* Silence macOS deprecation warnings for ucontext functions (getcontext,
 * makecontext, swapcontext).  They are deprecated but still functional and
 * are the only portable way to implement stackful coroutines in C. */
#if defined(__APPLE__)
#  pragma clang diagnostic ignored "-Wdeprecated-declarations"
#endif

/* ASan is otherwise unaware that swapcontext() below hops between
 * independently-mmap'd stacks (the scheduler's own native stack and each
 * green thread's dedicated stack) — without telling it, it cannot correctly
 * track stack-use-after-return/stack-buffer-overflow across a switch, and
 * may misattribute or miss corruption entirely. Every swapcontext() call
 * site is paired with a _TO_PROC/_TO_SCHED before it and a _DONE after it,
 * except the three "never returns" call sites (proc_trampoline's normal
 * exit and march_sched_exit), which by design never resume this fiber. */
#ifdef MARCH_ASAN_BUILD
#  define MARCH_ASAN_SWITCH_TO_PROC(from_fiber, target_proc) \
      __sanitizer_start_switch_fiber(&(from_fiber)->asan_fake_stack, \
          (target_proc)->stack_mmap_base, (target_proc)->stack_alloc)
#  define MARCH_ASAN_SWITCH_TO_SCHED(from_fiber) \
      __sanitizer_start_switch_fiber(&(from_fiber)->asan_fake_stack, NULL, 0)
#  define MARCH_ASAN_SWITCH_DONE(fiber) \
      __sanitizer_finish_switch_fiber((fiber)->asan_fake_stack, NULL, NULL)
#else
#  define MARCH_ASAN_SWITCH_TO_PROC(from_fiber, target_proc) ((void)0)
#  define MARCH_ASAN_SWITCH_TO_SCHED(from_fiber) ((void)0)
#  define MARCH_ASAN_SWITCH_DONE(fiber) ((void)0)
#endif

/* TSan's fiber API is simpler than ASan's: one __tsan_switch_to_fiber call,
 * naming the fiber we are ABOUT to become, immediately before the actual
 * swapcontext() jump — no matching "done" call on the other side. Each
 * march_proc/march_scheduler owns a persistent fiber handle (created once,
 * at spawn / at the top of sched_loop respectively). */
#ifdef MARCH_TSAN_BUILD
#  define MARCH_TSAN_SWITCH_TO_PROC(target_proc) \
      __tsan_switch_to_fiber((target_proc)->tsan_fiber, 0)
#  define MARCH_TSAN_SWITCH_TO_SCHED(sched) \
      __tsan_switch_to_fiber((sched)->tsan_fiber, 0)
#else
#  define MARCH_TSAN_SWITCH_TO_PROC(target_proc) ((void)0)
#  define MARCH_TSAN_SWITCH_TO_SCHED(sched) ((void)0)
#endif

/* ── Context switch (see march_ctx in march_scheduler.h) ──────────────────
 *
 * march_ctx_swap(from, to): save the running context into *from and resume
 * *to.  Returns when something later swaps back into *from.
 *
 * The saved frame, at the stored stack pointer, holds the callee-saved
 * registers and, last, the return address, so resuming is "pop and ret".  A
 * new context gets a hand-built frame (march_ctx_make) whose return address
 * is march_ctx_boot, which calls entry(arg) on the fresh stack with its first
 * two callee-saved slots as the arguments.
 *
 *   aarch64 (AAPCS64; x18 is the platform register on Apple, untouched):
 *     sp+0   x19 x20 x21 x22 x23 x24 x25 x26 x27 x28   (x19 = arg, x20 = entry)
 *     sp+80  x29 x30                                    (x30 = resume address)
 *     sp+96  d8 .. d15                                  160 bytes in all
 *   x86_64 (SysV):
 *     sp+0   mxcsr (4 bytes), x87 control word (2)      8-byte slot
 *     sp+8   r15 r14 r13 r12 rbx rbp                    (r12 = arg, r13 = entry)
 *     sp+56  return address                             64 bytes in all
 *
 * The signal mask is not saved: see march_ctx in the header. */
#if MARCH_FAST_CTX
#  if defined(__APPLE__)
#    define MARCH_CTX_SYM(n)   "_" #n
#    define MARCH_CTX_HIDE(n)  ".private_extern _" #n "\n"
#    define MARCH_CTX_TYPE(n)  ""
#  else
#    define MARCH_CTX_SYM(n)   #n
#    define MARCH_CTX_HIDE(n)  ".hidden " #n "\n"
#    define MARCH_CTX_TYPE(n)  ".type " #n ", %function\n"
#  endif

void march_ctx_swap(march_ctx *from, march_ctx *to);
void march_ctx_boot(void);

#  if defined(__aarch64__)
__asm__(
    ".text\n"
    ".p2align 4\n"
    ".globl " MARCH_CTX_SYM(march_ctx_swap) "\n"
    MARCH_CTX_HIDE(march_ctx_swap)
    MARCH_CTX_TYPE(march_ctx_swap)
    MARCH_CTX_SYM(march_ctx_swap) ":\n"
    "    sub  sp, sp, #160\n"
    "    stp  x19, x20, [sp, #0]\n"
    "    stp  x21, x22, [sp, #16]\n"
    "    stp  x23, x24, [sp, #32]\n"
    "    stp  x25, x26, [sp, #48]\n"
    "    stp  x27, x28, [sp, #64]\n"
    "    stp  x29, x30, [sp, #80]\n"
    "    stp  d8,  d9,  [sp, #96]\n"
    "    stp  d10, d11, [sp, #112]\n"
    "    stp  d12, d13, [sp, #128]\n"
    "    stp  d14, d15, [sp, #144]\n"
    "    mov  x9, sp\n"
    "    str  x9, [x0]\n"
    "    ldr  x9, [x1]\n"
    "    mov  sp, x9\n"
    "    ldp  x19, x20, [sp, #0]\n"
    "    ldp  x21, x22, [sp, #16]\n"
    "    ldp  x23, x24, [sp, #32]\n"
    "    ldp  x25, x26, [sp, #48]\n"
    "    ldp  x27, x28, [sp, #64]\n"
    "    ldp  x29, x30, [sp, #80]\n"
    "    ldp  d8,  d9,  [sp, #96]\n"
    "    ldp  d10, d11, [sp, #112]\n"
    "    ldp  d12, d13, [sp, #128]\n"
    "    ldp  d14, d15, [sp, #144]\n"
    "    add  sp, sp, #160\n"
    "    ret\n"
    ".p2align 4\n"
    ".globl " MARCH_CTX_SYM(march_ctx_boot) "\n"
    MARCH_CTX_HIDE(march_ctx_boot)
    MARCH_CTX_TYPE(march_ctx_boot)
    MARCH_CTX_SYM(march_ctx_boot) ":\n"
    "    mov  x0, x19\n"
    "    blr  x20\n"
    "    brk  #0x1\n"           /* entry never returns */
);
#  elif defined(__x86_64__)
__asm__(
    ".text\n"
    ".p2align 4\n"
    ".globl " MARCH_CTX_SYM(march_ctx_swap) "\n"
    MARCH_CTX_HIDE(march_ctx_swap)
    MARCH_CTX_TYPE(march_ctx_swap)
    MARCH_CTX_SYM(march_ctx_swap) ":\n"
    "    pushq %rbp\n"
    "    pushq %rbx\n"
    "    pushq %r12\n"
    "    pushq %r13\n"
    "    pushq %r14\n"
    "    pushq %r15\n"
    "    subq  $8, %rsp\n"
    "    stmxcsr (%rsp)\n"
    "    fnstcw  4(%rsp)\n"
    "    movq  %rsp, (%rdi)\n"
    "    movq  (%rsi), %rsp\n"
    "    ldmxcsr (%rsp)\n"
    "    fldcw   4(%rsp)\n"
    "    addq  $8, %rsp\n"
    "    popq  %r15\n"
    "    popq  %r14\n"
    "    popq  %r13\n"
    "    popq  %r12\n"
    "    popq  %rbx\n"
    "    popq  %rbp\n"
    "    ret\n"
    ".p2align 4\n"
    ".globl " MARCH_CTX_SYM(march_ctx_boot) "\n"
    MARCH_CTX_HIDE(march_ctx_boot)
    MARCH_CTX_TYPE(march_ctx_boot)
    MARCH_CTX_SYM(march_ctx_boot) ":\n"
    "    movq  %r12, %rdi\n"
    "    callq *%r13\n"
    "    ud2\n"                 /* entry never returns */
);
#  endif

/* Build a context that, on its first resume, runs entry(arg) on the stack
 * whose top (highest address) is [top].
 *
 * The frame starts MARCH_CTX_TOP_SLACK bytes below the top, not at it.
 * makecontext leaves room there too (its own arguments), and something reads
 * just above a frame that sits right at the top: x86_64 code under Rosetta
 * faulted reading the 16 bytes past the end of the stack's mapping, every
 * time, in test_scheduler_fdwait's shutdown case. */
#  define MARCH_CTX_TOP_SLACK 64
static void march_ctx_make(march_ctx *ctx, char *top, void (*entry)(void *), void *arg) {
    uintptr_t t = ((uintptr_t)top - MARCH_CTX_TOP_SLACK) & ~(uintptr_t)15;
#  if defined(__aarch64__)
    uint64_t *f = (uint64_t *)(t - 160);
    memset(f, 0, 160);
    f[0]  = (uint64_t)(uintptr_t)arg;           /* x19 */
    f[1]  = (uint64_t)(uintptr_t)entry;         /* x20 */
    f[10] = 0;                                  /* x29: end of the frame chain */
    f[11] = (uint64_t)(uintptr_t)march_ctx_boot;/* x30 */
#  else
    uint64_t *f = (uint64_t *)(t - 64);
    memset(f, 0, 64);
    uint32_t mxcsr = 0x1F80;                    /* the ABI's initial values */
    uint16_t fpucw = 0x037F;
    memcpy((char *)f, &mxcsr, 4);
    memcpy((char *)f + 4, &fpucw, 2);
    f[4] = (uint64_t)(uintptr_t)arg;            /* r12 */
    f[3] = (uint64_t)(uintptr_t)entry;          /* r13 */
    f[6] = 0;                                   /* rbp: end of the frame chain */
    f[7] = (uint64_t)(uintptr_t)march_ctx_boot; /* return address, at t - 8 */
#  endif
    ctx->sp = f;
}
#else
#  define march_ctx_swap(from, to) swapcontext((from), (to))
#endif

/* ── Global state ─────────────────────────────────────────────────────── */

/* Sized by MARCH_MAX_SCHEDULERS (the hard bound), not by
 * MARCH_NUM_SCHEDULERS (merely the default), so that the environment can ask
 * for more schedulers than the build defaults to.  The trailing +1 slot is
 * historical slack. */
static march_scheduler  g_scheds[MARCH_MAX_SCHEDULERS + 1];

/* A coarse monotonic clock (march_now_ms units) published by the preemption
 * daemon every tick (MARCH_QUANTUM_US), for march_proc.last_run_ms: a
 * dispatch reads it with one relaxed load instead of calling the clock.  On
 * its own cache line (one writer, read by every scheduler).  0 while no
 * daemon runs; dispatch then falls back to the scheduler's own now_ms. */
static _Atomic int64_t g_coarse_ms __attribute__((aligned(64)));
static int              g_num_scheds = 0;
static _Atomic int      g_all_done       = 0;
static _Atomic int64_t  g_live_procs     = 0;
static _Atomic int      g_sched_shutdown = 0;

/* Timer min-heap state (full definition + helpers near march_sched_wake,
 * below). Forward-declared here so march_sched_init can reset g_timer_len.
 * `gen` (Task 16 fix-up, Important 1) is the proc's park_gen at the moment
 * this entry was pushed — see park_gen's field comment in march_scheduler.h
 * for what makes an entry LIVE vs. a ghost.
 *
 * `kind` (send_after/cancel_timer, specs/progress/2026-08-12-language-level-
 * timers.md) distinguishes the original WAKE entries (park_self_until /
 * recv_until: `proc` is the parked proc to wake, `gen` its park_gen
 * snapshot; `msg`/`token` unused) from SEND entries (march_sched_send_after:
 * `proc` is the DELIVERY TARGET rather than a parked proc — no relation to
 * ITS park_gen, so `gen` is unused; `msg` is an owned message reference,
 * `token` an owned, opaque cancellation-token reference checked/released
 * through march_sched_set_timer_token_ops). Reusing one heap/one array for
 * both kinds avoids a second mutex-guarded structure for what is otherwise
 * an identical "sorted by deadline, popped by timer_service" data shape. */
typedef enum { MARCH_TIMER_WAKE = 0, MARCH_TIMER_SEND = 1 } march_timer_kind;
/* An entry names its proc by PID, never by pointer: the heap has no
 * cancellation, so an entry routinely outlives the proc it names (a timed
 * park that woke early, a send_after to an actor that has since died), and
 * a proc is freed after its grace period.  timer_service and
 * march_sched_wait_idle resolve it with march_sched_find inside a critical
 * section; a reaped proc resolves to NULL, which reads as "not waiting" /
 * "dead target". */
typedef struct {
    int64_t            deadline_ms;
    int64_t            pid;     /* WAKE: proc to wake. SEND: delivery target (-1: none). */
    int64_t            gen;     /* WAKE only. */
    march_timer_kind   kind;
    void              *msg;     /* SEND only: owned message reference. */
    void              *token;   /* SEND only: owned cancellation-token reference. */
} march_timer_ent;
static pthread_mutex_t  g_timer_mu = PTHREAD_MUTEX_INITIALIZER;
static march_timer_ent *g_timer_heap = NULL;
static int              g_timer_len = 0, g_timer_cap = 0;
/* Live WAKE entries timer_service has popped but whose proc it has not yet
 * woken (and noted as activity).  Guarded by g_timer_mu.  While one is in
 * flight its proc is WAITING with no heap entry, so march_sched_wait_idle
 * counts this instead: without it, a whole wait_idle pass could fit between
 * the pop and the wake and report idle with a restart about to run. */
static int              g_timer_wakes_in_flight = 0;

/* Registered by march_runtime.c (march_sched_set_timer_token_ops) so this
 * module can check/release a SEND entry's cancellation token without
 * depending on March's GC — see that function's doc comment in
 * march_scheduler.h. Defaults match "no cancellation support registered
 * yet": never cancelled, release is a no-op. */
static int64_t (*g_timer_token_is_cancelled)(void *token) = NULL;
static void    (*g_timer_token_release)(void *token) = NULL;

void march_sched_set_timer_token_ops(int64_t (*is_cancelled)(void *),
                                     void (*release)(void *)) {
    g_timer_token_is_cancelled = is_cancelled;
    g_timer_token_release = release;
}

/* Live procs that are NOT daemons (main, task procs).  When this reaches 0
 * after shutdown is requested, only actor recv loops remain — the idle
 * branch of sched_loop then wakes parked daemons so they exit their loops
 * (recv returns MARCH_RECV_NO_MSG) and the scheduler can drain to 0. */
static _Atomic int64_t  g_live_nondaemon = 0;

/* Global run queue: the single cross-thread enqueue path, holding RUNNABLE
 * procs enqueued by a thread that is not the proc's local-deque owner.
 * Chase-Lev deques are single-owner for push/pop — only steal is a
 * sanctioned cross-thread operation — so EVERY cross-thread enqueue must
 * land here instead of in another thread's deque:
 *   - spawns from non-scheduler threads (e.g. the main OS thread), and
 *   - wakes (WAITING→RUNNABLE), which may execute on any thread.
 * Only same-thread enqueues (yield re-push, spawn from within a scheduler)
 * use the local deque.
 *
 * Implementation: a pthread_mutex-protected FIFO linked list
 * (march_proc::next is the intrusive link) — the same shape as Go's
 * sched.lock-protected global runq.  An earlier design reused the
 * pre-existing lock-free Treiber stack (then named g_ext_spawn_head), but
 * that stack is only MPMC-safe while each proc is pushed AT MOST ONCE (its
 * original external-spawn usage): once wakes re-push the same proc
 * repeatedly, the classic ABA race appears — a consumer that stalls between
 * reading `head` and CAS'ing it can find the same proc pointer re-pushed as
 * head with a DIFFERENT ->next, splice a stale node back in as the new
 * head, and thereby hand an already-RUNNING proc to a second scheduler
 * (the exact double-dispatch this queue exists to prevent).  A mutex FIFO
 * has no ABA hazard, gives FIFO wake fairness, and its critical sections
 * are a handful of instructions.
 *
 * g_runq_head is _Atomic solely so schedulers can PEEK emptiness without
 * taking the lock on every dispatch iteration; all mutations (including the
 * head store) happen under g_runq_mu. */
/* ── MARCH_DEBUG invariant tripwires ─────────────────────────────────── */
/* See the field docs in march_scheduler.h (march_proc.dbg_queued /
 * dbg_running_on).  All run-structure enqueues/dequeues and every dispatch
 * are funneled through these; a single-membership or single-dispatcher
 * violation aborts at the moment it happens instead of surfacing minutes
 * later as corrupted-stack garbage. */
#ifdef MARCH_DEBUG
static void dbg_mark_enqueued(march_proc *p, const char *site) {
    int prev = atomic_exchange_explicit(&p->dbg_queued, 1, memory_order_acq_rel);
    if (prev != 0) {
        fprintf(stderr,
                "march_sched[BUG]: double-enqueue of pid %lld at %s "
                "(status=%d, running_on=%d)\n",
                (long long)p->pid, site,
                (int)atomic_load_explicit(&p->status, memory_order_acquire),
                atomic_load_explicit(&p->dbg_running_on, memory_order_acquire));
        march_abort(__func__);
    }
}
static void dbg_mark_dequeued(march_proc *p, const char *site) {
    int prev = atomic_exchange_explicit(&p->dbg_queued, 0, memory_order_acq_rel);
    if (prev != 1) {
        fprintf(stderr,
                "march_sched[BUG]: dequeue of non-queued pid %lld at %s "
                "(status=%d, running_on=%d)\n",
                (long long)p->pid, site,
                (int)atomic_load_explicit(&p->status, memory_order_acquire),
                atomic_load_explicit(&p->dbg_running_on, memory_order_acquire));
        march_abort(__func__);
    }
}
static void dbg_mark_dispatched(march_proc *p, int sched_id) {
    int prev = atomic_exchange_explicit(&p->dbg_running_on, sched_id + 1,
                                        memory_order_acq_rel);
    if (prev != 0) {
        fprintf(stderr,
                "march_sched[BUG]: DOUBLE DISPATCH of pid %lld: scheduler %d "
                "claiming while already running on scheduler %d (status=%d)\n",
                (long long)p->pid, sched_id, prev - 1,
                (int)atomic_load_explicit(&p->status, memory_order_acquire));
        march_abort(__func__);
    }
}
static void dbg_mark_undispatched(march_proc *p) {
    atomic_store_explicit(&p->dbg_running_on, 0, memory_order_release);
}
#else
#  define dbg_mark_enqueued(p, site)     ((void)0)
#  define dbg_mark_dequeued(p, site)     ((void)0)
#  define dbg_mark_dispatched(p, sid)    ((void)0)
#  define dbg_mark_undispatched(p)       ((void)0)
#endif

static pthread_mutex_t       g_runq_mu   = PTHREAD_MUTEX_INITIALIZER;
static _Atomic(march_proc *) g_runq_head = NULL;
static march_proc           *g_runq_tail = NULL;

/* Instantaneous depth of the global run queue, exposed via march_sched_stat
 * index 2. Bumped alongside the push/pop above; both call sites already hold
 * g_runq_mu, but the counter is read unlocked by the stat reader so it uses
 * relaxed atomics rather than plain state. */
static _Atomic int64_t       g_runq_len  = 0;

/* ── Idle wake ─────────────────────────────────────────────────────────
 * A scheduler with nothing to run used to nanosleep(1 ms) and look again, so
 * work pushed onto the global or pin run queue by another thread waited for
 * the end of that sleep: 0-1.1 ms, about 0.55 ms on average.  That is the
 * common case for a compiled HTTP server, whose handlers run on their own
 * threads: every Task.async a handler makes (depot's Pool.checkout makes one
 * per query) lands in the global runq while the scheduler sleeps.
 *
 * Now an idle scheduler waits on g_idle_cv for at most the same 1 ms, and a
 * push to either shared queue signals it when someone is waiting.  The 1 ms
 * timeout stays, so the loop still wakes as often as before when nothing
 * signals (timers, reclaim, shutdown checks), and a missed signal costs at
 * most what every push cost before.  The waiter registers in g_idle_waiters
 * (seq_cst) before it re-checks the queues under g_idle_mu, and the pusher
 * reads g_idle_waiters (seq_cst) after its push: one side always sees the
 * other.  A push with no idle scheduler costs one atomic load. */
static pthread_mutex_t g_idle_mu      = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_idle_cv;
static _Atomic int     g_idle_waiters = 0;
static pthread_once_t  g_idle_cv_once = PTHREAD_ONCE_INIT;

/* CLOCK_MONOTONIC where pthread_condattr_setclock exists (not macOS), so a
 * wall-clock step cannot stretch the wait. */
static int g_idle_cv_monotonic = 0;

static void idle_cv_init(void) {
#if defined(__APPLE__)
    pthread_cond_init(&g_idle_cv, NULL);
#else
    pthread_condattr_t attr;
    pthread_condattr_init(&attr);
    if (pthread_condattr_setclock(&attr, CLOCK_MONOTONIC) == 0)
        g_idle_cv_monotonic = 1;
    pthread_cond_init(&g_idle_cv, &attr);
    pthread_condattr_destroy(&attr);
#endif
}

/* ── Dozing ────────────────────────────────────────────────────────────
 * An idle scheduler used to wake every 1 ms forever, and so did the
 * preemption daemon: an idle March process woke ~1,000 times a second per
 * thread (2-3% of a core each on a small VM, and no deep CPU sleep on a
 * laptop).  Now a scheduler that has found nothing for SCHED_DOZE_AFTER
 * waits in a row, while no scheduler is running a proc, waits up to
 * SCHED_DOZE_MAX_NS instead.
 *
 * Why "while no scheduler is running a proc": a running proc can spawn or
 * yield onto its own scheduler's local deque, which signals nobody; idle
 * schedulers find that work only by waking and stealing.  With every
 * scheduler idle, all new work arrives through a path that signals
 * (global_runq_push / pin_runq_push from timers, I/O, other threads,
 * shutdown), so a long wait loses nothing.  A scheduler that starts running
 * a proc while others doze wakes them (sched_kick_dozers) so they go back to
 * 1 ms waits and can steal.
 *
 * The decision is made after registering in g_idle_waiters and g_sched_dozers
 * and re-checked under the wait's own lock (or on the sticky poll-fd poke),
 * the same register-then-recheck shape as idle_wake: a dispatcher stores
 * `busy` (seq_cst) and then reads g_sched_dozers (seq_cst), so one side
 * always sees the other. */
#define SCHED_DOZE_AFTER   50              /* empty 1 ms waits in a row */
/* test/test_scheduler_idle.c is built with a doze that never ends on its own,
 * so a missing wake is a failure there, not a delay. */
#ifndef SCHED_DOZE_MAX_NS
#define SCHED_DOZE_MAX_NS  250000000L      /* 250 ms */
#endif
static _Atomic int g_sched_dozers = 0;
static _Thread_local int tl_idle_streak = 0;
static void pd_kick_if_dozing(void);   /* the preemption daemon's (below) */

/* Is any scheduler running a proc right now? */
static int any_sched_busy(void) {
    for (int i = 0; i < g_num_scheds; i++)
        if (atomic_load_explicit(&g_scheds[i].busy, memory_order_seq_cst))
            return 1;
    return 0;
}

/* Anything an idle scheduler must not sleep through: work on a shared run
 * queue, or the end of the run.  Read after registering in g_idle_waiters;
 * each writer stores (seq_cst) before calling idle_wake, so a waiter that
 * registered too late for the wake sees the store here instead. */
static _Atomic(march_proc *) g_pinq_head;   /* the pin queue's, below */
static int idle_wait_pending(int sched_id) {
    return atomic_load_explicit(&g_runq_head, memory_order_seq_cst) != NULL
        || (sched_id == 0
            && atomic_load_explicit(&g_pinq_head, memory_order_seq_cst) != NULL)
        || atomic_load_explicit(&g_all_done, memory_order_seq_cst)
        || (atomic_load_explicit(&g_sched_shutdown, memory_order_seq_cst)
            && atomic_load_explicit(&g_live_procs, memory_order_seq_cst) <= 0);
}

/* Called after a proc is pushed onto a shared run queue.  `all` wakes every
 * idle scheduler: a pinned proc can run only on scheduler 0, and a single
 * signal might go to another one. */
/* A scheduler is in sched_io_poll_idle, asleep on the fdwait poll fd rather
 * than on g_idle_cv (see "Schedulers poll for I/O" at fdwait_service_ex).
 * At most one at a time; idle_wake pokes it through the poll fd. */
static _Atomic int g_io_poll_owner = 0;
static int  sched_polls_io(void);
static void fdwait_poke(void);
static int  sched_io_poll_idle(int sched_id, int want_doze);
static void sched_io_poll_dispatch(void);
static void sched_io_poll_busy(void);

/* Wakes idle_wake leaves to the pushing scheduler itself: set while a
 * scheduler that just polled delivers what it found (sched_io_poll_dispatch).
 * It is about to look for work, so the first proc it wakes is its own to run;
 * signalling another idle scheduler for it only made two threads race for one
 * proc -- with 8 schedulers, ~10 us more CPU per /db request than the poller
 * thread.  Further wakes in the same batch still get help. */
static _Thread_local int tl_idle_wake_keep = 0;

static void idle_wake(int all) {
    if (!all && tl_idle_wake_keep > 0) { tl_idle_wake_keep--; return; }
    if (atomic_load_explicit(&g_idle_waiters, memory_order_seq_cst) == 0)
        return;
    if (atomic_load_explicit(&g_io_poll_owner, memory_order_seq_cst))
        fdwait_poke();
    pthread_once(&g_idle_cv_once, idle_cv_init);
    pthread_mutex_lock(&g_idle_mu);
    if (all) pthread_cond_broadcast(&g_idle_cv);
    else     pthread_cond_signal(&g_idle_cv);
    pthread_mutex_unlock(&g_idle_mu);
}

static void global_runq_push(march_proc *p) {
    dbg_mark_enqueued(p, "global_runq_push");
    p->next = NULL;
    pthread_mutex_lock(&g_runq_mu);
    if (g_runq_tail) {
        g_runq_tail->next = p;
    } else {
        atomic_store_explicit(&g_runq_head, p, memory_order_release);
    }
    g_runq_tail = p;
    pthread_mutex_unlock(&g_runq_mu);
    atomic_fetch_add_explicit(&g_runq_len, 1, memory_order_relaxed);
    idle_wake(0);
}

static march_proc *global_runq_pop(void) {
    /* Lock-free fast path: empty queue (the common case on a busy scheduler).
     * A racing push that this stale load misses is picked up on the next
     * dispatch iteration — never lost (shutdown requires g_live_procs == 0,
     * and a queued proc still counts as live). */
    if (atomic_load_explicit(&g_runq_head, memory_order_acquire) == NULL)
        return NULL;
    pthread_mutex_lock(&g_runq_mu);
    march_proc *p = atomic_load_explicit(&g_runq_head, memory_order_relaxed);
    if (p) {
        atomic_store_explicit(&g_runq_head, p->next, memory_order_release);
        if (p->next == NULL) g_runq_tail = NULL;
        p->next = NULL;
    }
    pthread_mutex_unlock(&g_runq_mu);
    if (p) {
        dbg_mark_dequeued(p, "global_runq_pop");
        atomic_fetch_sub_explicit(&g_runq_len, 1, memory_order_relaxed);
    }
    return p;
}

/* Scheduler-0-only run queue ("pin queue"): the home of every RUNNABLE
 * proc whose march_proc.pinned flag is set.  Same shape as the global runq
 * (mutex FIFO on march_proc::next — a pinned proc is never in both, since
 * every enqueue site checks the flag first), but ONLY sched_loop running as
 * scheduler 0 pops it.  Scheduler 0 runs on the thread that called
 * march_sched_run, i.e. the OS main thread of a compiled binary, so a
 * pinned proc is guaranteed to always execute there.  Pushes may come from
 * any thread (wake), or from scheduler 0 itself (spawn, yield re-push).
 *
 * Why a separate queue and not a flag on the global runq: a worker that
 * pops a pinned proc from the global runq would have to re-push it (churn,
 * and a livelock when workers outnumber real work), and a worker can steal
 * from scheduler 0's deque at any time, so neither existing structure can
 * hold a proc that exactly one thread may run.
 *
 * Shutdown accounting needs nothing new: a proc parked here is still
 * counted in g_live_procs (decremented only on PROC_DEAD reap), so no
 * scheduler can observe "no live procs" while a pinned proc waits here. */
static pthread_mutex_t       g_pinq_mu   = PTHREAD_MUTEX_INITIALIZER;
static _Atomic(march_proc *) g_pinq_head = NULL;
static march_proc           *g_pinq_tail = NULL;

static void pin_runq_push(march_proc *p) {
    dbg_mark_enqueued(p, "pin_runq_push");
    p->next = NULL;
    pthread_mutex_lock(&g_pinq_mu);
    if (g_pinq_tail) {
        g_pinq_tail->next = p;
    } else {
        atomic_store_explicit(&g_pinq_head, p, memory_order_release);
    }
    g_pinq_tail = p;
    pthread_mutex_unlock(&g_pinq_mu);
    idle_wake(1);
}

/* Idle wait: up to 1 ms on g_idle_cv (up to SCHED_DOZE_MAX_NS when
 * `want_doze` and no scheduler is running a proc; see "Dozing"), returning
 * early when a push to a shared run queue signals it (see idle_wake).
 * Returns at once if such a push already happened. */
static void idle_wait(int sched_id, int want_doze) {
    if (sched_polls_io() && sched_io_poll_idle(sched_id, want_doze)) return;
    pthread_once(&g_idle_cv_once, idle_cv_init);
    atomic_fetch_add_explicit(&g_idle_waiters, 1, memory_order_seq_cst);
    if (want_doze) atomic_fetch_add_explicit(&g_sched_dozers, 1, memory_order_seq_cst);
    pthread_mutex_lock(&g_idle_mu);
    int pending = idle_wait_pending(sched_id);
    if (!pending) {
        long wait_ns = (want_doze && !any_sched_busy()) ? SCHED_DOZE_MAX_NS : 1000000L;
        struct timespec deadline;
        clock_gettime(g_idle_cv_monotonic ? CLOCK_MONOTONIC : CLOCK_REALTIME,
                      &deadline);
        deadline.tv_sec  += wait_ns / 1000000000L;
        deadline.tv_nsec += wait_ns % 1000000000L;
        if (deadline.tv_nsec >= 1000000000L) {
            deadline.tv_sec  += 1;
            deadline.tv_nsec -= 1000000000L;
        }
        (void)pthread_cond_timedwait(&g_idle_cv, &g_idle_mu, &deadline);
    }
    pthread_mutex_unlock(&g_idle_mu);
    if (want_doze) atomic_fetch_sub_explicit(&g_sched_dozers, 1, memory_order_seq_cst);
    atomic_fetch_sub_explicit(&g_idle_waiters, 1, memory_order_seq_cst);
}

/* A scheduler just started running a proc: wake any scheduler dozing on the
 * assumption that none was (see "Dozing"), so it can steal again.  One
 * seq_cst load when nobody dozes. */
static inline void sched_kick_dozers(void) {
    if (g_num_scheds > 1
            && atomic_load_explicit(&g_sched_dozers, memory_order_seq_cst) > 0)
        idle_wake(1);
}

static march_proc *pin_runq_pop(void) {
    if (atomic_load_explicit(&g_pinq_head, memory_order_acquire) == NULL)
        return NULL;
    pthread_mutex_lock(&g_pinq_mu);
    march_proc *p = atomic_load_explicit(&g_pinq_head, memory_order_relaxed);
    if (p) {
        atomic_store_explicit(&g_pinq_head, p->next, memory_order_release);
        if (p->next == NULL) g_pinq_tail = NULL;
        p->next = NULL;
    }
    pthread_mutex_unlock(&g_pinq_mu);
    if (p) dbg_mark_dequeued(p, "pin_runq_pop");
    return p;
}

/* Does `p` have to go to the pin queue?  With a single scheduler every proc
 * already runs on scheduler 0's thread, so pinning is a no-op there and the
 * normal (fair, FIFO-steal) single-scheduler dispatch is kept unchanged. */
static inline int proc_is_pinned(const march_proc *p) {
    return p->pinned && g_num_scheds > 1;
}

/* Cross-file stat counters (march_stat_bump, MARCH_STAT_* in
 * march_scheduler.h): one block per thread, summed by the reader.  More
 * threads than blocks share some, so the bump is still an atomic add, just
 * one that rarely leaves the core. */
#define STAT_SHARDS 64
static struct {
    _Atomic int64_t v[16];
} __attribute__((aligned(128))) g_stat[STAT_SHARDS];
static _Atomic int       g_stat_next_shard = 0;
static _Thread_local int tl_stat_shard = 0;   /* 1-based; 0 = not chosen yet */

/* noinline: touches TLS, and callers may switch threads around it. */
__attribute__((noinline))
void march_stat_bump(int which) {
    int i = tl_stat_shard;
    if (i == 0) {
        i = 1 + (int)((unsigned)atomic_fetch_add_explicit(
                          &g_stat_next_shard, 1, memory_order_relaxed) % STAT_SHARDS);
        tl_stat_shard = i;
    }
    atomic_fetch_add_explicit(&g_stat[i - 1].v[which], 1, memory_order_relaxed);
}

static int64_t stat_sum(int which) {
    int64_t n = 0;
    for (int i = 0; i < STAT_SHARDS; i++)
        n += atomic_load_explicit(&g_stat[i].v[which], memory_order_relaxed);
    return n;
}

static int64_t hosts_live_credit(void);

/* The open-call table lives in march_runtime.c, which defines the real
 * march_open_calls_count. The C scheduler test runners link this file
 * without the runtime: this weak default (no open calls) lets them link,
 * and the runtime's strong definition replaces it in every program. */
__attribute__((weak)) int64_t march_open_calls_count(void) { return 0; }

int64_t march_sched_stat(int64_t which) {
    switch (which) {
    case 0: return atomic_load_explicit(&g_live_procs, memory_order_relaxed)
                 - hosts_live_credit();
    case 1: return stat_sum(MARCH_STAT_PROCS_SPAWNED);
    case 2: return atomic_load_explicit(&g_runq_len,   memory_order_relaxed);
    case 3: case 4: case 5: case 7: case 8: case 10:
        return stat_sum(which);
    case 9:
        return stat_sum(MARCH_STAT_PROCS_RETIRED) - stat_sum(MARCH_STAT_PROCS_FREED);
    case 11:
        return stat_sum(MARCH_STAT_METAS_RETIRED) - stat_sum(MARCH_STAT_METAS_FREED);
    case 12: return march_open_calls_count();
    case 6: {
        pthread_mutex_lock(&g_timer_mu);
        int64_t n = g_timer_len;
        pthread_mutex_unlock(&g_timer_mu);
        return n;
    }
    default: return 0;
    }
}

uint64_t march_mono_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec;
}

uint64_t march_sched_idle_ns(int sched_id) {
    if (sched_id < 0 || sched_id >= g_num_scheds) return 0;
    march_scheduler *sc = &g_scheds[sched_id];
    for (;;) {
        uint64_t q0 = atomic_load_explicit(&sc->idle_seq, memory_order_seq_cst);
        if (q0 & 1) continue;
        uint64_t n = atomic_load_explicit(&sc->idle_ns, memory_order_seq_cst);
        uint64_t since = atomic_load_explicit(&sc->idle_since, memory_order_seq_cst);
        if (atomic_load_explicit(&sc->idle_seq, memory_order_seq_cst) != q0) continue;
        if (since == 0) return n;
        uint64_t now = march_mono_ns();
        return now > since ? n + (now - since) : n;
    }
}

/* Owner-side updates of the idle pair (see idle_since in march_scheduler.h). */
static void sched_idle_begin(march_scheduler *sc, uint64_t t0) {
    atomic_fetch_add_explicit(&sc->idle_seq, 1, memory_order_seq_cst);
    atomic_store_explicit(&sc->idle_since, t0, memory_order_seq_cst);
    atomic_fetch_add_explicit(&sc->idle_seq, 1, memory_order_seq_cst);
}
static void sched_idle_end(march_scheduler *sc, uint64_t t0, uint64_t t1) {
    atomic_fetch_add_explicit(&sc->idle_seq, 1, memory_order_seq_cst);
    atomic_store_explicit(&sc->idle_ns,
        atomic_load_explicit(&sc->idle_ns, memory_order_relaxed) + (t1 - t0),
        memory_order_seq_cst);
    atomic_store_explicit(&sc->idle_since, 0, memory_order_seq_cst);
    atomic_fetch_add_explicit(&sc->idle_seq, 1, memory_order_seq_cst);
}

uint64_t march_sched_started_ns(int sched_id) {
    if (sched_id < 0 || sched_id >= g_num_scheds) return 0;
    return atomic_load_explicit(&g_scheds[sched_id].started_ns, memory_order_relaxed);
}

/* Owner-thread increment of a per-scheduler statistic that other threads
 * read (march_sched_thread_stat).  Only the owner writes, so a relaxed load +
 * relaxed store (not an atomic RMW) is exact and compiles to the same
 * ldr/add/str as `x++`; it only makes the cross-thread read a non-race. */
#define MARCH_SCHED_STAT_BUMP(field) \
    __atomic_store_n(&(field), __atomic_load_n(&(field), __ATOMIC_RELAXED) + 1, \
                     __ATOMIC_RELAXED)

int64_t march_sched_thread_stat(int sched_id, int which) {
    if (sched_id < 0 || sched_id >= g_num_scheds) return -1;
    const march_scheduler *s = &g_scheds[sched_id];
    /* Relaxed loads: the owner thread writes these with relaxed stores
     * (MARCH_SCHED_STAT_BUMP) while an observe snapshot reads them from
     * another thread.  A racy-but-defined snapshot; plain ldr on arm64. */
    switch (which) {
    case MARCH_THREAD_STAT_STARTED:    return __atomic_load_n(&s->started, __ATOMIC_RELAXED);
    case MARCH_THREAD_STAT_ENTERED:    return __atomic_load_n(&s->entered, __ATOMIC_RELAXED);
    case MARCH_THREAD_STAT_DISPATCHES: return __atomic_load_n(&s->stat_dispatches, __ATOMIC_RELAXED);
    case MARCH_THREAD_STAT_IDLE_POLLS: return __atomic_load_n(&s->stat_idle_polls, __ATOMIC_RELAXED);
    default: return -1;
    }
}

static _Thread_local march_scheduler *tl_sched = NULL;

/* ── Loop hosts (see march_sched_host_new in march_scheduler.h) ──────── */
/* Where the next pids come from: the unused tail of one pid registry chunk
 * (see "Process registry" below). */
typedef struct {
    struct march_reg_chunk *chunk;   /* NULL: take a new one */
    int                     used;    /* slots handed out */
} reg_source;

uint32_t march_epoch_current(void);          /* march_dispatch.c (weak fallbacks below) */
void     march_epoch_unpin(uint32_t e);

struct march_sched_host {
    /* tl_sched while one of this host's procs runs; its sched_ctx is where
     * they switch back to.  Its deque is never used. */
    march_scheduler   sched;
    pthread_mutex_t   mu;
    march_proc       *head, *tail;  /* runnable procs, FIFO, linked by ->next */
    int               signalled;    /* notify called since the last take     */
    int               closed;       /* march_sched_host_close: notify no more */
    int               release;      /* march_sched_host_set_release */
    void            (*notify)(void *);
    void             *notify_arg;
    /* Owner thread only. */
    int64_t           live;         /* procs spawned and not yet dead */
    int               prepared;     /* host_prepare_thread has run */
    /* Stacks and contexts of this host's dead procs, for its next spawns
     * (host_cache_put / sched_spawn_common).  A dead proc's stack and
     * context are never touched again (the free-list argument at
     * stack_reuse), and both the reap and the spawn run on this thread, so
     * the next hosted proc takes them over as they are: no re-protecting
     * the 1 MiB reservation, no getcontext.  Those were three quarters of
     * a hosted spawn's cost on macOS (mprotect, madvise, and getcontext's
     * sigaltstack/getrlimit/sigprocmask calls).  Not under ASAN, which
     * never recycles stacks either (see sched_spawn_common). */
    /* ── Host credit ──
     * A host spawns and reaps a proc per unit of work, on one thread.  Each
     * spawn counts the proc in g_live_procs and g_live_nondaemon and pins the
     * code epoch, and each reap undoes all three: shared words that every
     * host in the process wrote on every HTTP request.  So a reap on the host
     * KEEPS them, up to a limit, and the next spawn takes them over.
     *
     * The shared counts can only read high by this, never low, which is the
     * safe direction for both uses: shutdown waits for zero, and
     * march_sched_host_close gives the rest back; an epoch is retired at
     * zero pins, and march_epoch_advance calls march_sched_hosts_drop_pins
     * so no host holds on to an old one. */
#define HOST_CREDIT_MAX       64
    _Atomic int64_t   live_credit;  /* owner writes; march_sched_stat reads */
    _Atomic uint64_t  pin_credit;   /* epoch << 32 | pins; see host_pin_put */
    march_sched_host *next_host;    /* g_hosts */
    reg_source        reg;          /* this host's pids (registry_add) */
#define HOST_CACHE_MAX        32
#define HOST_CACHE_COMMIT_MAX (64 * 1024)  /* grown deeper: give it back */
    int               ncache;
    struct {
        void       *mmap_base;
        char       *stack_base;   /* usable bottom, as far as it had grown */
        march_ctx  *ctx;
    } cache[HOST_CACHE_MAX];
};

static _Atomic(march_sched_host *) g_hosts = NULL;   /* push-only: never freed */

static int64_t hosts_live_credit(void) {
    int64_t n = 0;
    for (march_sched_host *h = atomic_load_explicit(&g_hosts, memory_order_acquire);
         h; h = h->next_host)
        n += atomic_load_explicit(&h->live_credit, memory_order_relaxed);
    return n;
}

/* Count a new proc of [h], or of no host, as live (hosted ones are never
 * daemons). */
static void live_add(march_sched_host *h, int is_daemon) {
    int64_t k = h ? atomic_load_explicit(&h->live_credit, memory_order_relaxed) : 0;
    if (k > 0) {
        atomic_store_explicit(&h->live_credit, k - 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_add_explicit(&g_live_procs, 1, memory_order_relaxed);
    if (!is_daemon)
        atomic_fetch_add_explicit(&g_live_nondaemon, 1, memory_order_relaxed);
}

/* Undo live_add at the reap; [h] is the host reaping it on its own thread. */
static void live_sub(march_sched_host *h, int is_daemon) {
    int64_t k = h ? atomic_load_explicit(&h->live_credit, memory_order_relaxed) : 0;
    if (h && !h->closed && k < HOST_CREDIT_MAX) {
        atomic_store_explicit(&h->live_credit, k + 1, memory_order_relaxed);
        return;
    }
    atomic_fetch_sub_explicit(&g_live_procs, 1, memory_order_release);
    if (!is_daemon)
        atomic_fetch_sub_explicit(&g_live_nondaemon, 1, memory_order_release);
}

/* Return every pin [h] is keeping.  Any thread. */
static void host_pins_drop(march_sched_host *h) {
    uint64_t w = atomic_exchange_explicit(&h->pin_credit, 0, memory_order_seq_cst);
    for (uint32_t n = (uint32_t)w; n > 0; n--) march_epoch_unpin((uint32_t)(w >> 32));
}

void march_sched_hosts_drop_pins(void) {
    atomic_thread_fence(memory_order_seq_cst);   /* pairs with host_pin_put */
    for (march_sched_host *h = atomic_load_explicit(&g_hosts, memory_order_acquire);
         h; h = h->next_host)
        host_pins_drop(h);
}

/* A pin on the current epoch that [h] was keeping, or 0.  Host's thread. */
static uint32_t host_pin_take(march_sched_host *h) {
    uint64_t w = atomic_load_explicit(&h->pin_credit, memory_order_acquire);
    while ((uint32_t)w > 0 && (uint32_t)(w >> 32) == march_epoch_current())
        if (atomic_compare_exchange_weak_explicit(&h->pin_credit, &w, w - 1,
                memory_order_seq_cst, memory_order_acquire))
            return (uint32_t)(w >> 32);
    return 0;
}

/* Keep a dead proc's pin on [e] for the next spawn; 0 if the caller must
 * unpin it.  Only the current epoch is kept.  An advance may land between
 * that check and the store: we store the credit, then read the epoch again;
 * march_epoch_advance stores the epoch, then takes every host's credit.  One
 * of the two sees the other, so an old pin is never left behind. */
static int host_pin_put(march_sched_host *h, uint32_t e) {
    if (h->closed || e != march_epoch_current()) return 0;
    uint64_t w = atomic_load_explicit(&h->pin_credit, memory_order_relaxed);
    do {
        if ((uint32_t)w >= HOST_CREDIT_MAX
                || ((uint32_t)w > 0 && (uint32_t)(w >> 32) != e))
            return 0;
    } while (!atomic_compare_exchange_weak_explicit(&h->pin_credit, &w,
                 ((uint64_t)e << 32) | ((uint32_t)w + 1),
                 memory_order_seq_cst, memory_order_relaxed));
    atomic_thread_fence(memory_order_seq_cst);
    if (march_epoch_current() != e) host_pins_drop(h);
    return 1;
}

/* Put [p] on its host's run queue.  The only enqueue a hosted proc ever
 * gets: it is never in a deque, the global runq or the pin queue, so it is
 * only ever dispatched by its host, on the host's thread.
 *
 * notify is skipped when the pusher is the host's own thread mid-dispatch
 * (a proc that yields or parks-and-is-woken while march_sched_host_run is on
 * the stack): march_sched_host_run reports a non-empty queue itself.
 * noinline: it reads tl_sched, and is called from paths that may have
 * switched (march_sched_wake from a green thread that migrated). */
__attribute__((noinline))
static void host_push(march_sched_host *h, march_proc *p) {
    dbg_mark_enqueued(p, "host_push");
    p->next = NULL;
    const int from_host = tl_sched == &h->sched;
    pthread_mutex_lock(&h->mu);
    if (h->tail) h->tail->next = p;
    else         h->head = p;
    h->tail = p;
    if (!from_host && !h->signalled && !h->closed) {
        h->signalled = 1;
        if (h->notify) h->notify(h->notify_arg);
    }
    pthread_mutex_unlock(&h->mu);
}

/* Enqueue a proc a waker just moved WAITING -> RUNNABLE (march_sched_wake,
 * and sched_loop's PARKED handoff): its host's queue, the pin queue, or the
 * global run queue.  Never a deque -- see march_sched_wake. */
static inline void proc_enqueue_woken(march_proc *p) {
    if (p->host)                 host_push(p->host, p);
    else if (proc_is_pinned(p))  pin_runq_push(p);
    else                         global_runq_push(p);
}

/* ── Run next ──────────────────────────────────────────────────────────
 * A wake goes to the global run queue and signals an idle scheduler, which
 * leaves the kernel, takes the proc and, once it parks, sleeps again: on
 * macOS about 20 us of system time per hand-off.  For the commonest wake --
 * a green thread sends to an actor or replies to a caller and then parks --
 * that is all waste: the waker's own scheduler is about to be free.  So a
 * wake made by a green thread running on a scheduler puts the target in
 * that scheduler's run-next slot instead (no signal), and the scheduler
 * runs it as soon as the waker switches out.  An actor call and its reply
 * then stay on one thread.  Measured on macOS with a DB pool smaller than
 * the requests in flight (every checkout a round trip through the pool
 * actor): 5.3 global pushes per request, each one an idle-scheduler wake.
 *
 * Fairness: after RUNNEXT_STREAK_MAX run-next dispatches in a row the
 * scheduler looks at the global queue first, so a ping-pong pair cannot
 * starve it.  Latency: a waker that keeps running delays its target until
 * it switches out or an idle scheduler, which looks in every slot before it
 * sleeps (at least once a millisecond), takes it.  MARCH_SCHED_RUNNEXT=0
 * turns it off. */
#define RUNNEXT_STREAK_MAX 16

static int g_runnext_on = -1;   /* -1: read MARCH_SCHED_RUNNEXT on first use */

static int runnext_enabled(void) {
    int v = __atomic_load_n(&g_runnext_on, __ATOMIC_RELAXED);
    if (v < 0) {
        const char *e = getenv("MARCH_SCHED_RUNNEXT");
        v = !(e && (strcmp(e, "0") == 0 || strcmp(e, "false") == 0 || strcmp(e, "no") == 0));
        __atomic_store_n(&g_runnext_on, v, __ATOMIC_RELAXED);
    }
    return v;
}

/* Try to put [target] (just moved WAITING -> RUNNABLE by this waker) in the
 * calling scheduler's run-next slot.  0 when the caller is not a green
 * thread on a real scheduler (a loop host, a foreign thread, sched_loop
 * itself) or the target belongs on a host or the pin queue: the caller
 * enqueues it as usual.  noinline: reads tl_sched, and its callers may
 * switch afterwards (see host_push). */
__attribute__((noinline))
static int runnext_put(march_proc *target) {
    march_scheduler *s = tl_sched;
    if (!s || s->host || !s->current || target->host || proc_is_pinned(target)
            || !runnext_enabled())
        return 0;
    dbg_mark_enqueued(target, "runnext_put");
    march_proc *old = atomic_exchange_explicit(&s->runnext, target, memory_order_acq_rel);
    /* Displaced: the earlier target goes where it would have gone. */
    if (old) global_runq_push(old);
    return 1;
}

/* Take the proc in scheduler [s]'s run-next slot, or NULL.  Any scheduler
 * thread: the exchange makes exactly one taker. */
static march_proc *sched_take_runnext(march_scheduler *s) {
    if (atomic_load_explicit(&s->runnext, memory_order_relaxed) == NULL) return NULL;
    march_proc *p = atomic_exchange_explicit(&s->runnext, NULL, memory_order_acq_rel);
    if (p) dbg_mark_dequeued(p, "runnext_take");
    return p;
}

/* Definition of the sentinel exported via march_scheduler.h. */
int march_recv_no_msg_sentinel;

/* Cached OS page size.  Used by the SIGSEGV handler (sysconf is not
 * async-signal-safe), so it is cached ahead of time -- and by the stack
 * helpers, which must never see 0: a spawn can come BEFORE march_sched_init
 * (march_hcr_drain arms its hard-deadline proc from whatever thread runs
 * the reload server, and a C harness may never init the scheduler at all).
 * With page 0, stack_alloc_lazy reserved MARCH_STACK_MAX bytes with no
 * guard page and then mprotect'ed the page just PAST its own reservation
 * read/write: whatever mapping sat directly above it (on Linux, mmap hands
 * out addresses top-down, so typically the most recent one -- e.g. a
 * just-dlopen'd hot patch's text page) lost PROT_EXEC.  Always read it
 * through sched_page_size() outside the signal handler; every stack exists
 * only after that call, so the handler never reads it as 0. */
static size_t g_page_size = 0;
static pthread_once_t g_page_size_once = PTHREAD_ONCE_INIT;

static void page_size_init(void) {
    g_page_size = (size_t)sysconf(_SC_PAGE_SIZE);
}

static size_t sched_page_size(void) {
    pthread_once(&g_page_size_once, page_size_init);
    return g_page_size;
}

/* ── Process registry (for march_sched_find) ──────────────────────────── */

/* pid -> proc, for every proc not yet reaped.  Pids come from a reg_source
 * (below) and are never reused, so the key space grows with every spawn while the live
 * set stays small (a server spawns a task per pooled query).
 *
 * Two levels: a directory of chunk pointers, and chunks of MARCH_REG_CHUNK
 * slots.  A chunk is owned by the reg_source handing out its pids; it is
 * retired once that source has handed out the last one AND every proc in it
 * is gone, which is when its [live] count reaches zero.  Memory is O(live
 * chunks) plus a directory of one pointer per chunk ever handed out.
 *
 * There is one source for ordinary spawns, under g_registry_mu, and one per
 * loop host, used by the host's thread alone.  A host spawns a proc per HTTP
 * batch, so with one shared source every request on every core took the mutex
 * to register and again to unregister; with its own chunk a host takes it
 * once per MARCH_REG_CHUNK procs.
 *
 * Until 2026-12-07 this was one flat slots[pid] array that doubled with the
 * highest pid and leaked every superseded array: about 16 bytes of RSS per
 * proc ever spawned, never returned (forgepm's pooled queries, one task
 * each, grew 66 MB over 2.5M requests).
 *
 * Readers (march_sched_find and the MARCH_DEBUG signal-context walker) load
 * the directory pointer, then a chunk pointer, then a slot, each with
 * acquire, and bound every index by THAT directory snapshot's size.  Every
 * march_sched_find caller is inside a reclaim critical section (scheduler
 * threads are always in one between quiescent points), so a chunk or a
 * superseded directory that a reader may still hold is retired to
 * march_reclaim, never freed in place.  The signal-context walker cannot
 * enter one; it runs only on MARCH_DEBUG's way to _exit, the same accepted
 * cost as reading procs there.
 *
 * g_registry_mu guards the directory (growing it, linking and unlinking a
 * chunk) and the shared source.  Slots are written without it.  The walkers
 * (march_sched_wait_idle, wake_idle_daemons, march_sched_stop_epoch) hold it
 * so no chunk is unlinked under them, AND stay inside a reclaim critical
 * section, which is what keeps a proc they have loaded from being freed. */
#define MARCH_REG_SHIFT   9
#define MARCH_REG_CHUNK   ((int64_t)1 << MARCH_REG_SHIFT)   /* 512 pids, 4 KB */
#define MARCH_REG_MASK    (MARCH_REG_CHUNK - 1)
/* Initial directory size: 64K pids (1 KB of pointers), the old flat array's
 * initial capacity. */
#define MARCH_REG_INITIAL_CHUNKS 128

typedef struct march_reg_chunk {
    int64_t          index;  /* this chunk's place in the directory */
    _Atomic int64_t  live;   /* registered procs, +1 while a source uses it */
    /* Atomic: march_sched_find reads a slot with no lock while the reaper
     * NULLs it (ThreadSanitizer found the plain-load race
     * on the kill-then-respawn fixture).  Publication is release (add) /
     * acquire (find); NULLing is release, and is sequenced before the reap's
     * march_reclaim_retire, which is what makes a NULL-or-live result safe
     * inside a critical section. */
    march_proc *_Atomic slots[MARCH_REG_CHUNK];
} march_reg_chunk;

typedef struct {
    int64_t                     nchunks;
    march_reg_chunk *_Atomic    chunks[];
} march_registry;

static _Atomic(march_registry *) g_registry = NULL;
static int64_t     g_reg_next_chunk = 0;   /* under g_registry_mu */

/* Guards the directory and the shared source; see the discipline note above. */
static pthread_mutex_t g_registry_mu = PTHREAD_MUTEX_INITIALIZER;

static reg_source g_reg_source;   /* ordinary spawns; under g_registry_mu */

static march_registry *registry_alloc(int64_t nchunks) {
    march_registry *r = (march_registry *)calloc(
        1, sizeof(march_registry) + (size_t)nchunks * sizeof(march_reg_chunk *));
    if (!r) {
        fputs("march_sched: out of memory (registry alloc)\n", stderr);
        march_abort(__func__);
    }
    r->nchunks = nchunks;
    return r;
}

/* The chunk holding [pid] in directory [r], or NULL.  Any reader. */
static inline march_reg_chunk *registry_chunk(march_registry *r, int64_t pid,
                                              memory_order mo) {
    int64_t ci = pid >> MARCH_REG_SHIFT;
    if (!r || pid < 0 || ci >= r->nchunks) return NULL;
    return atomic_load_explicit(&r->chunks[ci], mo);
}

/* Link a fresh chunk into the directory for [src].  Under g_registry_mu;
 * returns a superseded directory for the caller to retire after unlocking (a
 * retire may poll, and a poll runs free functions that must not run under our
 * lock). */
static march_registry *reg_source_refill(reg_source *src) {
    march_registry *old_dir = NULL;
    march_registry *r = atomic_load_explicit(&g_registry, memory_order_relaxed);
    int64_t ci = g_reg_next_chunk++;
    if (!r || ci >= r->nchunks) {
        int64_t old_n = r ? r->nchunks : 0;
        int64_t new_n = old_n * 2;
        if (new_n < ci + 1) new_n = ci + 1;
        if (new_n < MARCH_REG_INITIAL_CHUNKS) new_n = MARCH_REG_INITIAL_CHUNKS;
        march_registry *nr = registry_alloc(new_n);
        for (int64_t i = 0; i < old_n; i++)   /* under g_registry_mu */
            atomic_store_explicit(&nr->chunks[i],
                atomic_load_explicit(&r->chunks[i], memory_order_relaxed),
                memory_order_relaxed);
        atomic_store_explicit(&g_registry, nr, memory_order_release);
        old_dir = r;   /* an unlocked reader may still hold it: retire it */
        r = nr;
    }
    /* Non-NULL only after a re-init, which empties chunks in place. */
    march_reg_chunk *c = atomic_load_explicit(&r->chunks[ci], memory_order_relaxed);
    int fresh = c == NULL;
    if (fresh) {
        c = (march_reg_chunk *)calloc(1, sizeof *c);
        if (!c) {
            fputs("march_sched: out of memory (registry chunk)\n", stderr);
            march_abort(__func__);
        }
        c->index = ci;
    }
    atomic_store_explicit(&c->live, 1, memory_order_relaxed);   /* the source's */
    if (fresh) atomic_store_explicit(&r->chunks[ci], c, memory_order_release);
    src->chunk = c;
    src->used  = 0;
    return old_dir;
}

/* Drop one count of [c]; the last one unlinks and retires it. */
static void reg_chunk_put(march_reg_chunk *c) {
    if (atomic_fetch_sub_explicit(&c->live, 1, memory_order_acq_rel) != 1) return;
    pthread_mutex_lock(&g_registry_mu);
    march_registry *r = atomic_load_explicit(&g_registry, memory_order_relaxed);
    atomic_store_explicit(&r->chunks[c->index], NULL, memory_order_release);
    pthread_mutex_unlock(&g_registry_mu);
    march_reclaim_retire(c, free);
}

/* Give [p] the next pid of [own] (a host's source, used by this thread only),
 * or of the shared source when [own] is NULL, and publish it. */
static void registry_add(march_proc *p, reg_source *own) {
    reg_source     *src     = own ? own : &g_reg_source;
    march_registry *old_dir = NULL;
    if (!own || !src->chunk) {
        pthread_mutex_lock(&g_registry_mu);
        if (!src->chunk) old_dir = reg_source_refill(src);
        if (own) pthread_mutex_unlock(&g_registry_mu);
    }
    march_reg_chunk *c = src->chunk;
    int i = src->used++;
    p->pid       = (c->index << MARCH_REG_SHIFT) + i;
    p->reg_chunk = c;
    /* The last slot: the proc takes over the source's count. */
    if (src->used == MARCH_REG_CHUNK) src->chunk = NULL;
    else atomic_fetch_add_explicit(&c->live, 1, memory_order_relaxed);
    atomic_store_explicit(&c->slots[i], p, memory_order_release);
    if (!own) pthread_mutex_unlock(&g_registry_mu);
    if (old_dir) march_reclaim_retire(old_dir, free);
}

static void registry_remove(march_proc *p) {
    march_reg_chunk *c = (march_reg_chunk *)p->reg_chunk;
    atomic_store_explicit(&c->slots[p->pid & MARCH_REG_MASK], NULL,
                          memory_order_release);
    reg_chunk_put(c);
}

/* ── Stack allocation helpers (Phase 4: lazy virtual-memory growth) ───── */

/*
 * Layout of the full mmap reservation (total = MARCH_STACK_MAX + page):
 *
 *   [mmap_base,              mmap_base + page)           PROT_NONE  — permanent guard
 *   [mmap_base + page,       mmap_base + MARCH_STACK_MAX) PROT_NONE  — reserved, grows down
 *   [mmap_base + MARCH_STACK_MAX, mmap_base + total)      PROT_R|W   — initial usable (4 KiB)
 *
 * stack_base   = mmap_base + MARCH_STACK_MAX  (initial bottom of usable region; decreases on growth)
 * stack_top    = mmap_base + total            (initial SP; never changes)
 *
 * On each guard-page fault the signal handler calls mprotect to extend the
 * usable region downward and updates p->stack_base.  The faulting instruction
 * is automatically retried by the CPU when the handler returns.
 *
 * Returns the initial stack_base (ss_sp for makecontext), or NULL on failure.
 * Sets *alloc_size to the total reservation size and *mmap_base_out to the
 * base of the mmap (for munmap on process death).
 */
static void *stack_alloc_sized(size_t max, size_t *alloc_size, void **mmap_base_out) {
    size_t page  = sched_page_size();
    size_t total = max + page;   /* guard page + max usable */

    /* Reserve the full range as PROT_NONE. */
    void *mem = mmap(NULL, total, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) return NULL;

    /* Make the top MARCH_STACK_INITIAL bytes read/write — the initial usable stack. */
    void *usable_start = (char *)mem + max;   /* = mem + total - page */
    if (mprotect(usable_start, MARCH_STACK_INITIAL, PROT_READ | PROT_WRITE) != 0) {
        munmap(mem, total);
        return NULL;
    }

    *alloc_size    = total;
    *mmap_base_out = mem;
    return usable_start;   /* initial stack_base (bottom of usable region) */
}

static void *stack_alloc_lazy(size_t *alloc_size, void **mmap_base_out) {
    return stack_alloc_sized(MARCH_STACK_MAX, alloc_size, mmap_base_out);
}

/* The compiled `main` green thread gets a larger reservation than every
 * other proc: MARCH_MAIN_STACK_MAX, or MARCH_MAIN_STACK_MB megabytes from
 * the environment.  A program that recurses over its input (a parser, a
 * tree printer) does so on main, and 1 MiB ends at a few thousand levels.
 * Only address space is reserved; pages are committed as the stack grows,
 * exactly as for the others.  There is one main, so the cost is one
 * mapping; the uniform size of all other reservations, which the free-list,
 * the warm list and the host cache rely on, is untouched: a main stack is
 * never put on any of them (reap_dead_proc unmaps it).
 *
 * Called once, from march_sched_spawn_main, before `main` runs, so the
 * getenv here cannot race a setenv from March code. */
static size_t main_stack_max(void) {
    size_t max = MARCH_MAIN_STACK_MAX;
    const char *e = getenv("MARCH_MAIN_STACK_MB");
    if (e && *e) {
        char *end = NULL;
        long mb = strtol(e, &end, 10);
        if (end && *end == '\0' && mb >= 1 && mb <= 65536)
            max = (size_t)mb * 1024 * 1024;
    }
    if (max < MARCH_STACK_MAX) max = MARCH_STACK_MAX;
    size_t page = sched_page_size();
    return (max + page - 1) & ~(page - 1);
}

/* 1 for a reservation of the uniform size, which may be recycled. */
static int stack_is_uniform(size_t alloc) {
    return alloc == MARCH_STACK_MAX + sched_page_size();
}

/* ── Stack free-list (Task 12: recycle reservations on proc death) ─────
 *
 * Every dead proc used to leak its ~1MiB+guard mmap reservation forever
 * (see the "Deliberately NOT munmap ... / free(p)" comment on the PROC_DEAD
 * reap branch below for why the march_proc STRUCT still must leak). The
 * STACK mapping does not share that constraint: nothing outside the dead
 * proc's own execution ever dereferences its stack memory.
 *
 * Safety argument (also referenced from the PROC_DEAD reap branch):
 * after sched_loop observes PROC_DEAD for a reaped proc, that proc's stack
 * can never be touched again. The proc never runs again — PROC_DEAD is
 * terminal, and the dispatch CAS's DEAD→RUNNING exception applies only to
 * march_task_cancel_by_id's pre-completion store, which cannot occur after
 * the trampoline's own DEAD store because the proc has already exited by
 * then. Stale cross-thread readers of a leaked march_proc (march_actor_meta
 * .green_thread etc.) only ever touch p->status / p->pid / mailbox fields —
 * never the stack pointers or the mapped memory itself. The SIGSEGV handler
 * reads `s->current->stack_*` — only for the RUNNING proc on the handling
 * thread, so it can never observe a proc whose stack was just retired (a
 * proc must be RUNNING to fault on its own stack, and RUNNING procs are not
 * reaped). The MARCH_DEBUG fatal walker reads `q->stack_mmap_base` with no
 * lock; we NULL it before returning the mapping to the free-list, and the
 * walker already skips NULL entries (`if (!q || !q->stack_mmap_base)
 * continue;`), so a walker racing the retire either sees the old mapping
 * (still valid — mprotect/madvise below don't run until the pointer has
 * been claimed by a new spawn) or sees NULL and skips it.
 *
 * Reservations are uniform (MARCH_STACK_MAX + one guard page), so a plain
 * LIFO free-list suffices — no need to track per-entry sizes. Nodes are a
 * small malloc'd struct (one alloc per churn event, not per message), kept
 * deliberately separate from the mmap'd stack memory itself so we never
 * need to make any part of a PROT_NONE-by-default reservation temporarily
 * readable just to link it into a list. */
typedef struct stack_free_node {
    void *mmap_base;
    struct stack_free_node *next;
} stack_free_node;
static pthread_mutex_t  g_stack_free_mu = PTHREAD_MUTEX_INITIALIZER;
static stack_free_node *g_stack_free = NULL;

/* Pop a reservation off the free-list and re-arm it to the initial state
 * (guard page + PROT_NONE growable body + top MARCH_STACK_INITIAL
 * committed), exactly as stack_alloc_lazy would hand out a fresh one.
 * Returns NULL if the free-list is empty (caller falls back to a fresh
 * mmap via stack_alloc_lazy) or if re-arming fails (rare; we then munmap
 * the bad reservation outright rather than leave it half-configured on
 * the free-list). */
static void *stack_reuse(size_t *alloc_size, void **mmap_base_out) {
    pthread_mutex_lock(&g_stack_free_mu);
    stack_free_node *n = g_stack_free;
    if (n) g_stack_free = n->next;
    pthread_mutex_unlock(&g_stack_free_mu);
    if (!n) return NULL;

    void *mem = n->mmap_base;
    free(n);

    size_t page  = sched_page_size();
    size_t total = MARCH_STACK_MAX + page;
    /* stack_retire already overlaid the whole range with fresh PROT_NONE
     * memory (no pages, no old protections): re-commit the top
     * MARCH_STACK_INITIAL window — stack_alloc_lazy's fresh-mmap layout
     * exactly, so nothing downstream can tell a recycled stack from a new
     * one. */
    if (mprotect((char *)mem + MARCH_STACK_MAX, MARCH_STACK_INITIAL,
                 PROT_READ | PROT_WRITE) != 0) {
        munmap(mem, total);
        return NULL;                      /* fall back to a fresh mmap */
    }
    *alloc_size    = total;
    *mmap_base_out = mem;
    return (char *)mem + MARCH_STACK_MAX;
}

/* ── Warm stacks: dead procs' stacks kept as they are ───────────────── *
 *
 * A host keeps its own dead procs' stacks and contexts (march_sched_host.
 * cache), but only for procs that die on the host.  A hosted proc that
 * parks is released to the schedulers and dies there -- every HTTP request
 * that waits on a database socket -- so its stack went through
 * stack_retire's overlay mmap and the next spawn's mprotect, and its context
 * was freed and rebuilt: about a tenth of the scheduler thread's time
 * under a /db load on macOS.  The warm list is the same cache, shared under
 * g_stack_free_mu so any thread can put and any thread can take: the stack
 * keeps its pages and protections (stack_base is its committed low end) and
 * the context is rebuilt by makecontext at the next spawn, exactly as for a
 * host-cached one.  Bounded by memory: at most STACK_WARM_BYTES committed in
 * all, in at most STACK_WARM_MAX stacks of at most HOST_CACHE_COMMIT_MAX
 * each; anything else is retired as before.  Handlers that wait do so by the
 * hundred (one HTTP/2 connection can have 100 requests parked), and they
 * finish by the hundred too, so a list of a few dozen overflows on every
 * round and most stacks still paid for the round trip through the kernel.  The argument that
 * nothing touches a dead proc's stack (stack_reuse, above) is the same. */
#define STACK_WARM_MAX   1024
#define STACK_WARM_BYTES (8 * 1024 * 1024)
static struct {
    void       *mmap_base;
    char       *stack_base;
    march_ctx  *ctx;
} g_stack_warm[STACK_WARM_MAX];
static int    g_stack_warm_n = 0;       /* under g_stack_free_mu */
static size_t g_stack_warm_bytes = 0;   /* committed in them all; likewise */

static int stack_warm_put(void *mmap_base, char *stack_base, size_t alloc,
                          march_ctx *ctx) {
    size_t bytes = (size_t)((char *)mmap_base + alloc - stack_base);
    if (bytes > HOST_CACHE_COMMIT_MAX) return 0;
    int ok = 0;
    pthread_mutex_lock(&g_stack_free_mu);
    if (g_stack_warm_n < STACK_WARM_MAX && g_stack_warm_bytes + bytes <= STACK_WARM_BYTES) {
        g_stack_warm[g_stack_warm_n].mmap_base  = mmap_base;
        g_stack_warm[g_stack_warm_n].stack_base = stack_base;
        g_stack_warm[g_stack_warm_n].ctx        = ctx;
        g_stack_warm_n++;
        g_stack_warm_bytes += bytes;
        ok = 1;
    }
    pthread_mutex_unlock(&g_stack_free_mu);
    return ok;
}

static int stack_warm_take(void **mmap_base, char **stack_base, march_ctx **ctx) {
    int ok = 0;
    pthread_mutex_lock(&g_stack_free_mu);
    if (g_stack_warm_n > 0) {
        g_stack_warm_n--;
        *mmap_base  = g_stack_warm[g_stack_warm_n].mmap_base;
        *stack_base = g_stack_warm[g_stack_warm_n].stack_base;
        *ctx        = g_stack_warm[g_stack_warm_n].ctx;
        g_stack_warm_bytes -= (size_t)((char *)*mmap_base + MARCH_STACK_MAX
                                       + sched_page_size() - *stack_base);
        ok = 1;
    }
    pthread_mutex_unlock(&g_stack_free_mu);
    return ok;
}

/* Return a dead proc's stack reservation to the free-list for reuse by a
 * future spawn. Never called under MARCH_ASAN_BUILD — see the call site. */
static void stack_retire(void *mmap_base) {
    /* Give the dead stack's pages back now, not when (if ever) a later
     * spawn reuses it: overlaying the reservation with fresh PROT_NONE
     * memory discards them (madvise MADV_FREE leaves them counted until
     * memory pressure on macOS).  stack_reuse re-commits the top. */
    stack_free_node *n = NULL;
    if (mmap(mmap_base, MARCH_STACK_MAX + sched_page_size(), PROT_NONE,
             MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) != MAP_FAILED)
        n = (stack_free_node *)malloc(sizeof *n);
    if (!n) {
        /* Can't reset it or record it on the free-list; don't leak the
         * mapping either. */
        munmap(mmap_base, MARCH_STACK_MAX + sched_page_size());
        return;
    }
    n->mmap_base = mmap_base;
    pthread_mutex_lock(&g_stack_free_mu);
    n->next = g_stack_free;
    g_stack_free = n;
    pthread_mutex_unlock(&g_stack_free_mu);
}

/* ── Trimming a parked proc's stack ─────────────────────────────────── */

/* A green stack only grows: a handler that went deep once (a TLS
 * handshake, a big frame, a deep recursion) keeps those pages for the rest
 * of its life, though it may then spend hours parked near the top waiting
 * on a socket.  stack_trim_idle, run by the proc itself right before it
 * parks, gives back every page below the one it is using (with
 * STACK_TRIM_SLACK bytes of headroom for the park itself): it overlays them
 * with fresh PROT_NONE memory, which discards them (on macOS too, where
 * madvise leaves them counted), and moves stack_base up, so a later deep
 * call grows the stack again through the SIGSEGV handler like any other
 * growth.  Everything below the stack pointer is dead, and no other thread
 * touches a running proc's stack, so this is safe without a lock.
 *
 * Rate: at most once per STACK_TRIM_GAP_MS per proc when it parks (a busy
 * socket that goes deep on every message must not re-grow its stack on
 * every message), plus whenever a wait has already lasted a full chunk
 * (march_sched_wait_fd), so a proc that went idle right after a burst is
 * still trimmed within a minute. */
#define STACK_TRIM_SLACK  4096
#define STACK_TRIM_GAP_MS 1000

__attribute__((noinline))
static void stack_trim_idle(march_proc *p, int force) {
#ifndef MARCH_ASAN_BUILD
    if (!p || !p->stack_mmap_base) return;
    int64_t now = march_now_ms();
    if (!force && now - p->stack_trim_ms < STACK_TRIM_GAP_MS) return;
    p->stack_trim_ms = now;
    size_t page = sched_page_size();
    char  probe;
    char *sp   = (char *)&probe;
    char *keep = (char *)(((uintptr_t)(sp - STACK_TRIM_SLACK)) & ~(uintptr_t)(page - 1));
    char *lo   = (char *)p->stack_base;
    char *top  = (char *)p->stack_mmap_base + p->stack_alloc;
    if (sp <= lo || sp > top || keep <= lo) return;   /* not on this stack, or nothing to give */
    if (mmap(lo, (size_t)(keep - lo), PROT_NONE,
             MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) == MAP_FAILED)
        return;
    p->stack_base = keep;
#else
    (void)p; (void)force;
#endif
}

/* ── SIGSEGV handler for lazy stack growth ───────────────────────────── */

/*
 * Per-thread alternate signal stack.  Each scheduler OS-thread allocates one
 * in sched_loop() before running any green threads.  The SA_ONSTACK flag
 * directs SIGSEGV delivery here, which is necessary because the green
 * thread's own stack may be exhausted when the fault fires.
 */
#define MARCH_SIGALTSTACK_SIZE  (64 * 1024)   /* 64 KiB — plenty for the handler */

/* ASAN installs its own mmap'd alternate signal stack on every thread and, at
 * thread exit, AsanThread::Destroy → UnsetAlternateSignalStack blindly
 * munmap()s whatever altstack is then current.  If we replace it with our
 * malloc'd (non-page-aligned) buffer, that munmap fails with EINVAL and ASAN
 * aborts the process (SIGTRAP, exit 133) — after correct output, at teardown.
 * Under ASAN we therefore keep ASAN's altstack: it is SA_ONSTACK-capable and
 * large enough for the stack-growth handler, so lazy growth still works. */
#if defined(__has_feature)
#  if __has_feature(address_sanitizer)
#    define MARCH_ASAN 1
#  endif
#endif
#if !defined(MARCH_ASAN) && defined(__SANITIZE_ADDRESS__)
#  define MARCH_ASAN 1
#endif

static _Thread_local char *tl_alt_stack = NULL;

static void setup_alt_stack(void) {
#ifdef MARCH_ASAN
    return;   /* use ASAN's per-thread altstack; ours would break its teardown */
#else
    if (tl_alt_stack) return;   /* already set up for this thread */
    char *alt = (char *)malloc(MARCH_SIGALTSTACK_SIZE);
    if (!alt) { fputs("march_sched: OOM (sigaltstack)\n", stderr); march_abort(__func__); }
    stack_t ss;
    ss.ss_sp    = alt;
    ss.ss_size  = MARCH_SIGALTSTACK_SIZE;
    ss.ss_flags = 0;
    if (sigaltstack(&ss, NULL) != 0) {
        perror("march_sched: sigaltstack");
        /* Non-fatal: stack growth will crash instead of growing, but the
         * scheduler itself still works for shallow stacks. */
    }
    tl_alt_stack = alt;
#endif
}

/*
 * SIGSEGV handler.  Called when a green thread touches a PROT_NONE page.
 *
 * If the fault address is in the growable region of the currently running
 * process's stack reservation, we extend the accessible window with mprotect
 * and return — the CPU retries the faulting instruction and succeeds.
 *
 * If the fault is outside any known stack reservation (a real bad pointer), we
 * terminate the process at the `fatal:` label below with _exit(128 + signo)
 * (see the long comment there for why re-raising the signal is unsafe from a
 * green-thread altstack context).
 */
/* ── Fatal-fault report (async-signal-safe) ──────────────────────────────
 *
 * A non-stack-growth fault used to end in a bare _exit(139) with nothing on
 * stderr, in every build but MARCH_DEBUG.  An intermittent CI crash therefore
 * carried no information at all: native_actor_monitor_down_reason died with
 * 139 twice on the Linux amd64 leg, after correct output, and neither
 * sighting said where (specs/todos/2026-09-04-actor-monitor-down-reason-
 * sigsegv-on-linux.md).  This writes ONE line with what a triage needs first:
 * the signal, si_code, fault address, faulting pc, the scheduler and green
 * thread that were running, and where the address sits relative to that
 * green thread's stack reservation.
 *
 * Signal context, possibly on a corrupted heap, so: write(2) only, a fixed
 * stack buffer, hand-rolled hex, no stdio, no locks, no allocation, and only
 * fields of the CURRENT proc (the MARCH_DEBUG path's registry walk stays
 * debug-only). */
static size_t fatal_put_str(char *buf, size_t at, size_t cap, const char *s) {
    while (*s && at + 1 < cap) buf[at++] = *s++;
    return at;
}

static size_t fatal_put_hex(char *buf, size_t at, size_t cap, uint64_t v) {
    char tmp[16];
    int n = 0;
    do { tmp[n++] = "0123456789abcdef"[v & 0xf]; v >>= 4; } while (v && n < 16);
    at = fatal_put_str(buf, at, cap, "0x");
    while (n > 0 && at + 1 < cap) buf[at++] = tmp[--n];
    return at;
}

static size_t fatal_put_dec(char *buf, size_t at, size_t cap, int64_t v) {
    char tmp[24];
    int n = 0;
    uint64_t u = v < 0 ? (uint64_t)(-(v + 1)) + 1 : (uint64_t)v;
    do { tmp[n++] = (char)('0' + u % 10); u /= 10; } while (u && n < 24);
    if (v < 0 && at + 1 < cap) buf[at++] = '-';
    while (n > 0 && at + 1 < cap) buf[at++] = tmp[--n];
    return at;
}

static uint64_t fatal_fault_pc(void *uctx) {
    if (!uctx) return 0;
    ucontext_t *uc = (ucontext_t *)uctx;
#if defined(__APPLE__) && defined(__aarch64__)
    return uc->uc_mcontext ? (uint64_t)uc->uc_mcontext->__ss.__pc : 0;
#elif defined(__APPLE__) && defined(__x86_64__)
    return uc->uc_mcontext ? (uint64_t)uc->uc_mcontext->__ss.__rip : 0;
#elif defined(__linux__) && defined(__x86_64__)
    return (uint64_t)uc->uc_mcontext.gregs[REG_RIP];
#elif defined(__linux__) && defined(__aarch64__)
    return (uint64_t)uc->uc_mcontext.pc;
#else
    (void)uc;
    return 0;
#endif
}

static void march_report_fatal_fault(int sig, siginfo_t *info, void *uctx) {
    char buf[512];
    size_t cap = sizeof buf, at = 0;
    at = fatal_put_str(buf, at, cap, "march: fatal ");
    at = fatal_put_str(buf, at, cap, sig == SIGSEGV ? "SIGSEGV" : sig == SIGBUS ? "SIGBUS"
                                     : sig == SIGILL ? "SIGILL" : sig == SIGTRAP ? "SIGTRAP" : "signal");
    at = fatal_put_str(buf, at, cap, " si_code=");
    at = fatal_put_dec(buf, at, cap, info ? info->si_code : -1);
    at = fatal_put_str(buf, at, cap, " addr=");
    at = fatal_put_hex(buf, at, cap, info ? (uint64_t)(uintptr_t)info->si_addr : 0);
    at = fatal_put_str(buf, at, cap, " pc=");
    at = fatal_put_hex(buf, at, cap, fatal_fault_pc(uctx));
    march_scheduler *s = tl_sched;
    at = fatal_put_str(buf, at, cap, " sched=");
    at = fatal_put_dec(buf, at, cap, s ? s->id : -1);
    march_proc *p = s ? s->current : NULL;
    at = fatal_put_str(buf, at, cap, " pid=");
    at = fatal_put_dec(buf, at, cap, p ? p->pid : -1);
    if (p) {
        at = fatal_put_str(buf, at, cap, " status=");
        at = fatal_put_dec(buf, at, cap,
                           (int64_t)atomic_load_explicit(&p->status, memory_order_acquire));
        char *lo = (char *)p->stack_mmap_base;
        char *addr = info ? (char *)info->si_addr : NULL;
        const char *where = "outside its stack";
        if (lo && addr) {
            if (addr >= lo && addr < lo + g_page_size) where = "in its stack guard page (overflow)";
            else if (addr >= lo && addr < (char *)p->stack_base) where = "in its uncommitted stack region";
            else if (addr >= lo && addr < lo + p->stack_alloc) where = "inside its committed stack";
        }
        at = fatal_put_str(buf, at, cap, " fault ");
        at = fatal_put_str(buf, at, cap, where);
    } else {
        at = fatal_put_str(buf, at, cap, " (no green thread running on this scheduler)");
    }
    buf[at++] = '\n';
    ssize_t ignored = write(2, buf, at);
    (void)ignored;
}

static void march_sigsegv_handler(int sig, siginfo_t *info, void *uctx) {
    (void)uctx;

    /* A lazy-stack-growth fault lands on a PROT_NONE guard page inside a
     * green thread's reserved-but-not-yet-committed stack region.  How the
     * kernel classifies that access is NOT portable, so we must NOT gate on
     * si_code — the address-range check below is the real (and exact) safety
     * gate:
     *
     *   - Bare-metal / faithful-KVM Linux: SIGSEGV, si_code SEGV_ACCERR
     *     (the page exists but is PROT_NONE — an access-permission fault).
     *   - Virtualized / emulated x86-64 (qemu-user, and some hypervisor VM
     *     configurations — including CI runners): SIGSEGV, si_code
     *     SEGV_MAPERR ("address not mapped").  Verified: on this exact code an
     *     emulated x86-64 guest reports MAPERR for a PROT_NONE access while a
     *     native aarch64 host reports ACCERR for the identical mmap+access.
     *   - macOS: the Mach exception EXC_BAD_ACCESS / KERN_PROTECTION_FAILURE
     *     is translated to SIGBUS (not SIGSEGV), with a BUS_* si_code.
     *
     * The old `SIGSEGV && si_code != SEGV_ACCERR` gate handled only the first
     * case, so a stack that grew past its initial 4 KiB died with an
     * unhandled fault on any MAPERR-reporting Linux — flaky (whether a given
     * run recurses deep enough to grow the stack is timing/data-dependent, and
     * concurrent scheduling perturbs it) and Linux-only (macOS SIGBUS was
     * already accepted unconditionally).  That asymmetry — "passes on macOS,
     * intermittently SIGSEGVs on Linux" under stack-heavy parallel/distributed
     * workloads (List.pmap, msgpack RPC) — is exactly this bug.
     *
     * Fix: classify a stack-growth fault purely by the address-range check
     * below, for SIGSEGV and SIGBUS alike.  A genuine wild-pointer fault has an
     * address outside every proc's growable region and still `goto fatal`s; a
     * fault whose address is in range but whose backing mmap is somehow gone
     * makes the mprotect fail and also `goto fatal`s.  No si_code gate needed. */

    {
        size_t page       = g_page_size;
        char  *fault_addr = (char *)info->si_addr;

        /* Identify the running process on this scheduler thread. */
        march_scheduler *s = tl_sched;
        if (!s || !s->current) goto fatal;

        march_proc *p        = s->current;
        char       *mmap_base = (char *)p->stack_mmap_base;
        /* Growable region: above the permanent guard page, below current usable bottom. */
        char       *grow_lo  = mmap_base + page;          /* first growable address */
        char       *grow_hi  = (char *)p->stack_base;     /* current usable bottom  */

        if (fault_addr < grow_lo || fault_addr >= grow_hi) goto fatal;

        /* Align fault address down to a page boundary and extend from there
         * up to the current usable bottom in one mprotect call.  This covers
         * large stack frames (e.g. a 8 KiB local array) in a single fault. */
        char  *new_bottom = (char *)((uintptr_t)fault_addr & ~(page - 1));
        size_t grow_size  = (size_t)(grow_hi - new_bottom);

        if (mprotect(new_bottom, grow_size, PROT_READ | PROT_WRITE) != 0) goto fatal;

        /* Record the new usable bottom so future faults are classified correctly. */
        p->stack_base = new_bottom;
        return;   /* CPU retries faulting instruction */
    }

fatal:
#ifdef MARCH_DEBUG
    /* Debug-build fatal-fault triage: report where the fault landed relative
     * to every known green-thread stack, plus each involved proc's state.
     * fprintf is not async-signal-safe, but this is a crashing debug build —
     * the diagnostic value outweighs the formal UB. */
    {
        march_scheduler *s = tl_sched;
#if defined(__APPLE__) && defined(__aarch64__)
        if (uctx) {
            ucontext_t *uc = (ucontext_t *)uctx;
            extern intptr_t _dyld_get_image_vmaddr_slide(uint32_t);
            fprintf(stderr,
                    "march_sched[DBG-FATAL]: pc=%p lr=%p sp=%p fp=%p slide=0x%lx\n",
                    (void *)(uintptr_t)uc->uc_mcontext->__ss.__pc,
                    (void *)(uintptr_t)uc->uc_mcontext->__ss.__lr,
                    (void *)(uintptr_t)uc->uc_mcontext->__ss.__sp,
                    (void *)(uintptr_t)uc->uc_mcontext->__ss.__fp,
                    (unsigned long)_dyld_get_image_vmaddr_slide(0));
        }
#endif
        fprintf(stderr,
                "march_sched[DBG-FATAL]: sig=%d si_code=%d si_addr=%p sched=%d "
                "cur_pid=%lld cur_status=%d\n",
                sig, info->si_code, (void *)info->si_addr, s ? s->id : -1,
                (s && s->current) ? (long long)s->current->pid : (long long)-1,
                (s && s->current)
                    ? (int)atomic_load_explicit(&s->current->status, memory_order_acquire)
                    : -1);
        /* Signal context: cannot take g_registry_mu. Load the registry
         * pointer once with acquire and bound the walk by THAT snapshot's
         * own cap — safe even if a growth is racing this handler, because
         * the old array (if that's what we see) is never freed, only
         * superseded.
         *
         * Proc reclamation: on a scheduler thread (the usual faulting
         * thread) this runs inside that thread's implicit critical section,
         * so no proc it reads can be freed under it.  On any other thread it
         * cannot enter one (march_reclaim_enter may allocate, which is not
         * async-signal-safe), and a proc reaped concurrently could be freed
         * mid-read: accepted for a MARCH_DEBUG-only diagnostic printed on
         * the way to _exit. */
        march_registry *reg = atomic_load_explicit(&g_registry, memory_order_acquire);
        for (int64_t i = 0; reg && i < reg->nchunks * MARCH_REG_CHUNK; i++) {
            march_reg_chunk *rc = registry_chunk(reg, i, memory_order_acquire);
            if (!rc) { i |= MARCH_REG_MASK; continue; }   /* skip the whole chunk */
            march_proc *q = atomic_load_explicit(&rc->slots[i & MARCH_REG_MASK],
                                                 memory_order_acquire);
            if (!q || !q->stack_mmap_base) continue;
            char *lo = (char *)q->stack_mmap_base;
            char *hi = lo + q->stack_alloc;
            if ((char *)info->si_addr >= lo && (char *)info->si_addr < hi) {
                fprintf(stderr,
                        "  fault inside stack of pid %lld (status=%d "
                        "running_on=%d queued=%d mmap_base=%p usable_bottom=%p)\n",
                        (long long)q->pid,
                        (int)atomic_load_explicit(&q->status, memory_order_acquire),
                        atomic_load_explicit(&q->dbg_running_on, memory_order_acquire),
                        atomic_load_explicit(&q->dbg_queued, memory_order_acquire),
                        (void *)lo, (void *)q->stack_base);
            }
        }
        /* NOT abort(): abort() raises SIGABRT, whose default action wedges
         * the same way the fatal signal itself does over this alt-stack +
         * green-thread-ucontext state (see the non-debug path below).  Use
         * the same un-wedge-able _exit primitive so a MARCH_DEBUG crash also
         * always terminates. */
        _exit(128 + sig);
    }
#endif
    /* Not a stack-growth fault — terminate the process, un-wedge-ably.
     *
     * We deliberately do NOT re-raise the signal.  The obvious "reset to
     * SIG_DFL and raise(sig)" (or abort()) does NOT reliably kill here: the
     * interrupted context is a green thread's ucontext (swapcontext'd stack)
     * and this handler ran on the per-thread alternate signal stack, so the
     * kernel's default terminate-by-signal action — which walks the thread
     * state to generate a Mach exception / core dump — wedges the thread in
     * an UNINTERRUPTIBLE in-kernel wait (macOS `ps` state `UE`): pinned at
     * the faulting instruction, immune even to SIGKILL, unreapable without a
     * reboot.  Verified 2026-07-10 on the sort-RC-underflow family (a garbage
     * pointer reaching march_incrc from a lambda apply): the handler ran
     * (its diagnostic printed), then raise()/abort()/pthread_kill(self)
     * every one hung the process forever instead of killing it.  Because the
     * re-raise blocks in-kernel, any code AFTER it (an _exit backstop) never
     * runs — so the re-raise must be dropped entirely.
     *
     * _exit(2) is the only primitive that always works from here: a single
     * syscall that cannot fault, block, recurse, or be masked.  We exit with
     * the conventional 128+signo status (139 for SIGSEGV, 138 for SIGBUS),
     * exactly the code a shell reports for a signal death, so `$?`-based
     * callers still see "crashed."  The one thing lost vs a true signal death
     * is WIFSIGNALED / a core dump — an acceptable trade for a fault path
     * that must never hang.  The oracle sweep's is_divergence treats a
     * 128+fatal-signo exit as a crash divergence to match. */
    march_report_fatal_fault(sig, info, uctx);
    _exit(128 + sig);
}

/* ── Fatal trap report: SIGILL / SIGTRAP ──────────────────────────────────
 *
 * An illegal or trap instruction used to kill a compiled program with no
 * output at all: nothing handled SIGILL or SIGTRAP, so the only trace was the
 * shell's exit status.  native_actor_state_released died that way on macOS CI
 * (status 132, SIGILL) several times, and never locally, so the status was
 * all there was to go on (specs/todos/2026-10-07-flake-actor-state-released-
 * macos-exit.md).  On arm64 a `brk` (__builtin_trap, llvm.trap, an
 * `unreachable` lowered as a trap) raises SIGTRAP; SIGILL means the CPU ran a
 * word that is not an instruction, i.e. control reached a bad address that
 * happens to be executable (zeros, a constant, a string in __TEXT).
 *
 * This writes the march_report_fatal_fault line, then one line with the
 * faulting pc, lr and fp in both runtime and STATIC (image-relative, for
 * `lldb <binary>` + `image lookup -a`) form, then a frame-pointer walk of the
 * interrupted context, also static.  All of that is write(2) and hand-rolled
 * hex.  With MARCH_FATAL_BACKTRACE=1 (read at install time; the fixture's
 * dune rule sets it) the walked frames are also symbolised with
 * backtrace_symbols_fd, which is not async-signal-safe (dladdr) but is on the
 * way to _exit, and the binary that trapped on CI is not kept, so names are
 * the only thing that survives the run.  Then _exit(128 + sig), for the same
 * reason the SIGSEGV path never re-raises (see its `fatal:` comment). */
/* musl has no <execinfo.h>: there, the frames are written unsymbolised and
 * MARCH_FATAL_BACKTRACE has no effect (the condition march_runtime.c uses
 * for MARCH_HAVE_EXECINFO).  Unguarded, this include broke every compile
 * on Alpine, caught by build.yml's --static scratch-container check. */
#if !defined(__linux__) || defined(__GLIBC__)
#define MARCH_SCHED_HAVE_EXECINFO 1
#include <execinfo.h>
#endif
#if defined(__APPLE__)
extern intptr_t _dyld_get_image_vmaddr_slide(uint32_t image_index);
#endif

static int g_fatal_backtrace_symbols = 0;

static void fatal_fault_regs(void *uctx, uint64_t *lr, uint64_t *fp) {
    *lr = 0;
    *fp = 0;
    if (!uctx) return;
    ucontext_t *uc = (ucontext_t *)uctx;
#if defined(__APPLE__) && defined(__aarch64__)
    if (uc->uc_mcontext) {
        *lr = (uint64_t)uc->uc_mcontext->__ss.__lr;
        *fp = (uint64_t)uc->uc_mcontext->__ss.__fp;
    }
#elif defined(__APPLE__) && defined(__x86_64__)
    if (uc->uc_mcontext) *fp = (uint64_t)uc->uc_mcontext->__ss.__rbp;
#elif defined(__linux__) && defined(__x86_64__)
    *fp = (uint64_t)uc->uc_mcontext.gregs[REG_RBP];
#elif defined(__linux__) && defined(__aarch64__)
    *lr = (uint64_t)uc->uc_mcontext.regs[30];
    *fp = (uint64_t)uc->uc_mcontext.regs[29];
#else
    (void)uc;
#endif
}

static uint64_t fatal_image_slide(void) {
#if defined(__APPLE__)
    return (uint64_t)_dyld_get_image_vmaddr_slide(0);
#else
    return 0;   /* Linux: no static form; pc - load base via /proc/self/maps */
#endif
}

#define MARCH_FATAL_MAX_FRAMES 32

static void march_fatal_trap_handler(int sig, siginfo_t *info, void *uctx) {
    march_report_fatal_fault(sig, info, uctx);

    char buf[768];
    size_t cap = sizeof buf, at = 0;
    uint64_t pc = fatal_fault_pc(uctx), lr, fp;
    fatal_fault_regs(uctx, &lr, &fp);
    uint64_t slide = fatal_image_slide();
    at = fatal_put_str(buf, at, cap, "march: fatal ");
    at = fatal_put_str(buf, at, cap, sig == SIGILL ? "SIGILL" : sig == SIGTRAP ? "SIGTRAP" : "signal");
    at = fatal_put_str(buf, at, cap, " static pc=");
    at = fatal_put_hex(buf, at, cap, pc - slide);
    at = fatal_put_str(buf, at, cap, " lr=");
    at = fatal_put_hex(buf, at, cap, lr ? lr - slide : 0);
    at = fatal_put_str(buf, at, cap, " (runtime lr=");
    at = fatal_put_hex(buf, at, cap, lr);
    at = fatal_put_str(buf, at, cap, " fp=");
    at = fatal_put_hex(buf, at, cap, fp);
    at = fatal_put_str(buf, at, cap, " slide=");
    at = fatal_put_hex(buf, at, cap, slide);
    at = fatal_put_str(buf, at, cap, ")");
#if defined(__aarch64__)
    /* The word at pc, when pc is plausibly mapped code (the kernel already
     * fetched it to raise SIGILL/SIGTRAP, so reading it cannot fault). */
    if (pc && (pc & 3) == 0) {
        at = fatal_put_str(buf, at, cap, " insn=");
        at = fatal_put_hex(buf, at, cap, (uint64_t)*(volatile uint32_t *)(uintptr_t)pc);
    }
#endif
    buf[at++] = '\n';
    ssize_t ignored = write(2, buf, at);

    /* Frame-pointer walk of the interrupted context: [fp] = caller's fp,
     * [fp + 8] = return address.  Stops at the first implausible fp (zero,
     * misaligned, not strictly increasing, or a jump of over 8 MiB), so a
     * corrupted chain ends the walk rather than faulting in it. */
    void *frames[MARCH_FATAL_MAX_FRAMES + 2];
    int nf = 0;
    if (pc) frames[nf++] = (void *)(uintptr_t)pc;
    if (lr) frames[nf++] = (void *)(uintptr_t)lr;
    /* Walk only inside a stack we know is mapped: the running green
     * thread's reservation, else this OS thread's own stack. */
    uint64_t lo = 0, hi = 0;
    march_scheduler *s = tl_sched;
    march_proc *p = s ? s->current : NULL;
    if (p && p->stack_mmap_base) {
        lo = (uint64_t)(uintptr_t)p->stack_base;
        hi = (uint64_t)(uintptr_t)p->stack_mmap_base + p->stack_alloc;
    }
#if defined(__APPLE__)
    if (!(fp >= lo && fp < hi)) {
        pthread_t me = pthread_self();
        hi = (uint64_t)(uintptr_t)pthread_get_stackaddr_np(me);
        lo = hi - pthread_get_stacksize_np(me);
    }
#endif
    uint64_t f = fp;
    while (nf < MARCH_FATAL_MAX_FRAMES && f >= lo && f + 16 <= hi && (f & 7) == 0) {
        uint64_t next = ((volatile uint64_t *)(uintptr_t)f)[0];
        uint64_t ret  = ((volatile uint64_t *)(uintptr_t)f)[1];
        if (!ret) break;
        frames[nf++] = (void *)(uintptr_t)ret;
        if (next <= f) break;
        f = next;
    }
    at = 0;
    at = fatal_put_str(buf, at, cap, "march: fatal trap frames (static):");
    for (int i = 0; i < nf; i++) {
        at = fatal_put_str(buf, at, cap, " ");
        at = fatal_put_hex(buf, at, cap, (uint64_t)(uintptr_t)frames[i] - slide);
    }
    buf[at++] = '\n';
    ignored = write(2, buf, at);
    (void)ignored;
#ifdef MARCH_SCHED_HAVE_EXECINFO
    if (g_fatal_backtrace_symbols && nf > 0)
        backtrace_symbols_fd(frames, nf, 2);
#endif
    _exit(128 + sig);
}

static void install_fatal_trap_handler(void) {
    const char *v = getenv("MARCH_FATAL_BACKTRACE");
    g_fatal_backtrace_symbols = v && *v && strcmp(v, "0") != 0;
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = march_fatal_trap_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    /* Only over the default disposition: a host (or a sanitizer runtime)
     * that installed its own handler keeps it. */
    struct sigaction old;
    if (sigaction(SIGILL, NULL, &old) == 0 && old.sa_handler == SIG_DFL)
        (void)sigaction(SIGILL, &sa, NULL);
    if (sigaction(SIGTRAP, NULL, &old) == 0 && old.sa_handler == SIG_DFL)
        (void)sigaction(SIGTRAP, &sa, NULL);
}

static _Atomic int g_sigsegv_installed = 0;

static void install_stack_growth_handler(void) {
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(
            &g_sigsegv_installed, &expected, 1,
            memory_order_acquire, memory_order_relaxed))
        return;   /* already installed */

    struct sigaction sa;
    sa.sa_sigaction = march_sigsegv_handler;
    sigemptyset(&sa.sa_mask);
    /* SA_SIGINFO: give us siginfo_t with si_addr.
     * SA_ONSTACK: run on the alt stack (green-thread stack may be full). */
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    if (sigaction(SIGSEGV, &sa, NULL) != 0) {
        perror("march_sched: sigaction(SIGSEGV)");
    }
    /* macOS reports PROT_NONE guard-page hits as SIGBUS, not SIGSEGV, so the
     * lazy-stack-growth handler must cover SIGBUS as well or green stacks can
     * never grow past their initial size on Darwin. */
    if (sigaction(SIGBUS, &sa, NULL) != 0) {
        perror("march_sched: sigaction(SIGBUS)");
    }
    install_fatal_trap_handler();
}

/* ── Mailbox spinlock ────────────────────────────────────────────────── */

static inline void mbox_lock_acquire(march_proc *p) {
    int exp = 0;
    while (!atomic_compare_exchange_weak_explicit(
               &p->mbox_lock, &exp, 1,
               memory_order_acquire, memory_order_relaxed)) {
        exp = 0;
    }
}

static inline void mbox_lock_release(march_proc *p) {
    atomic_store_explicit(&p->mbox_lock, 0, memory_order_release);
}

/* ── Mailbox helpers (FIFO) ──────────────────────────────────────────── */

uint32_t march_epoch_current(void);   /* march_dispatch.c (weak fallback below) */

/* D29: the stamp a message sent from here carries -- the sending proc's code
 * epoch, or the current epoch when the sender is a maintenance daemon or not a
 * proc at all (the event loop, a foreign thread). */
_Atomic(uint32_t) march_sched_test_stamp = 0;

uint32_t march_sched_send_epoch(void) {
    uint32_t forced = atomic_load_explicit(&march_sched_test_stamp,
                                           memory_order_relaxed);
    if (forced) return forced;
    uint32_t e = march_sched_current_epoch();
    return e ? e : march_epoch_current();
}

/* Follow-up 1: the origin of the remote delivery being routed on this
 * thread, 0/0 when none is (see march_sched_delivery_origin_set). */
static _Thread_local int64_t tl_origin_conn = 0, tl_origin_seq = 0;

void march_sched_delivery_origin_set(int64_t conn, int64_t seq) {
    tl_origin_conn = conn; tl_origin_seq = seq;
}

void march_sched_delivery_origin_clear(void) {
    tl_origin_conn = 0; tl_origin_seq = 0;
}

static march_mbox_node *mbox_node_new(void *msg) {
    march_mbox_node *node = malloc(sizeof(march_mbox_node));
    if (!node) { fputs("march_sched: OOM (mbox node)\n", stderr); march_abort(__func__); }
    node->msg = msg;
    node->next = NULL;
    node->epoch = march_sched_send_epoch();
    node->marker = 0;
    node->origin_conn = tl_origin_conn;
    node->origin_seq = tl_origin_seq;
    return node;
}

/* Bumped (seq_cst) AFTER every event that creates work some other proc must
 * still do: a message landing in a mailbox (mbox_push_node, the batch
 * requeue) and a proc being published (sched_spawn_common).
 * march_sched_wait_idle reads it before and after its scan, because the scan
 * is not a snapshot: it reads one proc at a time, so proc B can be read idle
 * (empty mailbox) just before proc A -- still running -- sends to B and goes
 * WAITING, and A is then read idle too.  Every proc looked idle, but a
 * message was in flight, and run_until_idle() returned mid ping-pong
 * (specs/progress/2026-09-28-run-until-idle-returned-mid-ping-pong.md).  An
 * unchanged counter across the scan means no such event happened during it;
 * the bump comes after the push, so a scan that starts after the bump sees
 * the message itself. */
static _Atomic uint64_t g_sched_activity = 0;

static inline void sched_note_activity(void) {
    atomic_fetch_add_explicit(&g_sched_activity, 1, memory_order_seq_cst);
}

/* Green threads inside march_sched_wait_idle: the counter's only readers. */
static _Atomic int g_idle_scanners = 0;

/* A hosted proc was just registered.  As sched_note_activity, but free of
 * shared writes while nobody scans (a host spawns a proc per HTTP batch).
 * The fences pair with march_sched_wait_idle's: it counts itself, then reads
 * the slots; we filled a slot, then read the count.  Either we see it and
 * bump, or its scan sees our proc. */
static inline void sched_note_hosted_spawn(void) {
    atomic_thread_fence(memory_order_seq_cst);
    if (atomic_load_explicit(&g_idle_scanners, memory_order_relaxed) != 0)
        sched_note_activity();
}

static void mbox_push_node(march_proc *p, march_mbox_node *node,
                           int is_control) {
    march_mbox_node **head = is_control ? &p->control_mailbox : &p->mailbox;
    march_mbox_node **tail = is_control ? &p->control_mbox_tail : &p->mbox_tail;
    node->enqueue_seq = p->mbox_next_seq++;
    if (*tail) {
        (*tail)->next = node;
    } else {
        *head = node;
    }
    *tail = node;
    atomic_fetch_add_explicit(&p->mbox_count, 1, memory_order_relaxed);
    if (!is_control)
        atomic_fetch_add_explicit(&p->user_mbox_count, 1,
                                  memory_order_relaxed);
    sched_note_activity();
}

/* Unlink [node] (whose predecessor is [prev], NULL for the head) from a
 * queue, fix the counts, and return it; the caller frees it. */
static march_mbox_node *mbox_unlink(march_proc *p, march_mbox_node **head,
                                    march_mbox_node **tail,
                                    march_mbox_node *prev,
                                    march_mbox_node *node, int is_control) {
    if (prev) prev->next = node->next; else *head = node->next;
    if (*tail == node) *tail = prev;
    node->next = NULL;
    atomic_fetch_sub_explicit(&p->mbox_count, 1, memory_order_relaxed);
    if (!is_control) {
        atomic_fetch_sub_explicit(&p->user_mbox_count, 1,
                                  memory_order_relaxed);
        if (node->marker)
            atomic_fetch_sub_explicit(&p->mbox_markers, 1, memory_order_relaxed);
    }
    return node;
}

/* The first user-mailbox node a receive can see: markers are skipped, since
 * only the actor loop consumes them.  NULL = no visible user message (a NULL
 * msg is a legitimate message value, so emptiness is always decided on the
 * node, never on the payload). */
static march_mbox_node *mbox_user_visible(march_proc *p,
                                          march_mbox_node **prev_out) {
    march_mbox_node *prev = NULL, *n = p->mailbox;
    if (atomic_load_explicit(&p->mbox_markers, memory_order_relaxed))
        while (n && n->marker) { prev = n; n = n->next; }
    if (prev_out) *prev_out = prev;
    return n;
}

static void *mbox_take_node_msg(march_proc *p, march_mbox_node *node) {
    void *msg = node->msg;
    p->last_recv_epoch = node->epoch;
    free(node);
    return msg;
}

static void *mbox_pop_queue(march_proc *p, march_mbox_node **head,
                            march_mbox_node **tail, int is_control) {
    march_mbox_node *node = *head;
    if (!node) return NULL;
    return mbox_take_node_msg(p, mbox_unlink(p, head, tail, NULL, node,
                                             is_control));
}

/* Pop the oldest VISIBLE user message (markers stay queued, in place). */
static void *mbox_pop_user(march_proc *p) {
    march_mbox_node *prev;
    march_mbox_node *node = mbox_user_visible(p, &prev);
    if (!node) return NULL;
    return mbox_take_node_msg(p, mbox_unlink(p, &p->mailbox, &p->mbox_tail,
                                             prev, node, 0));
}

/* A receive's pop of a user message: counted in msgs_in.  (mbox_pop_user
 * itself is also the DROP_OLD eviction, run by a sender; that is not a
 * delivery and must not write the receiver's counter.) */
static void *mbox_recv_user(march_proc *p) {
    if (mbox_user_visible(p, NULL)) march_proc_bump(p->msgs_in);
    return mbox_pop_user(p);
}

/* Receivers only. */
static void *mbox_pop_any(march_proc *p) {
    march_mbox_node *uh = mbox_user_visible(p, NULL);
    if (p->control_mailbox
            && (!uh
                || p->control_mailbox->enqueue_seq < uh->enqueue_seq))
        return mbox_pop_queue(p, &p->control_mailbox,
                              &p->control_mbox_tail, 1);
    return mbox_recv_user(p);
}

/* Pop for a receive: user-only or any plane.  When seq_out is non-NULL and a
 * USER message is popped, its enqueue_seq is written there so the message can
 * later be put back exactly where it was (march_sched_requeue_user_front). */
static void *mbox_pop_for_recv(march_proc *p, int user_only, uint64_t *seq_out) {
    if (seq_out && user_only) {
        march_mbox_node *uh = mbox_user_visible(p, NULL);
        if (uh) *seq_out = uh->enqueue_seq;
    }
    return user_only ? mbox_recv_user(p) : mbox_pop_any(p);
}

/* A receive has something to pop (see mbox_user_visible). */
static int mbox_recv_ready(march_proc *p, int user_only) {
    return mbox_user_visible(p, NULL) != NULL
        || (!user_only && p->control_mailbox != NULL);
}

static int64_t mbox_user_count(march_proc *p) {
    return atomic_load_explicit(&p->user_mbox_count, memory_order_relaxed);
}

/* User MESSAGES (markers excluded): what mbox_limit and the BLOCK low-water
 * mark are about.  Under mbox_lock. */
static int64_t mbox_user_msgs(march_proc *p) {
    return mbox_user_count(p)
         - atomic_load_explicit(&p->mbox_markers, memory_order_relaxed);
}

/* A WAITING proc has something its receive can take.  The actor loop (wait
 * mode 2) takes epoch markers as well as user messages.  Any other wait (a
 * nested receive() inside a handler, or a proc not in a mailbox wait) can
 * take user MESSAGES and control-plane values, never a marker: markers stay
 * queued until the actor loop reaches them (DD step 6, deviation 13).
 * Counting marker nodes here made shutdown's wake_idle_daemons skip, and
 * march_sched_wait_idle count as busy, an actor parked in a nested receive()
 * after any deploy, so the process never exited
 * (specs/progress/2026-09-25-dd-review-marker-blocks-shutdown-in-nested-receive.md).
 * Lock-free relaxed reads, like the counters they replace: a racing send is
 * resolved by the send's own wake. */
static int mbox_waiting_has_deliverable(march_proc *p) {
    int mode = atomic_load_explicit(&p->mbox_wait_mode, memory_order_relaxed);
    int64_t user_nodes = mbox_user_count(p);
    if (mode == 2) return user_nodes > 0;
    int64_t markers = atomic_load_explicit(&p->mbox_markers, memory_order_relaxed);
    int64_t control = atomic_load_explicit(&p->mbox_count, memory_order_relaxed)
                    - user_nodes;
    return user_nodes - markers > 0 || control > 0;
}

/* Forward declaration: the registered message disposer (defined further
 * down, alongside march_sched_set_msg_dtor) is needed by sched_loop's
 * PROC_DEAD reap branch, which appears earlier in this file. */
static void march_mbox_dispose(void *msg);
static void (*g_marker_dispose)(void *, uint32_t) = NULL;
void march_sched_set_marker_dtor(void (*fn)(void *msg, uint32_t epoch)) {
    g_marker_dispose = fn;
}
static void march_marker_dispose(void *msg, uint32_t epoch) {
    if (g_marker_dispose) g_marker_dispose(msg, epoch);
}

/* ── Task 8: MARCH_MBOX_BLOCK sender-parking helpers ────────────────────
 *
 * Called by every receive-side call site (march_sched_recv,
 * march_sched_try_recv, march_sched_try_recv2, march_sched_recv_until)
 * immediately after a successful mbox_pop, and by sched_loop's PROC_DEAD
 * reap branch -- in ALL cases while STILL HOLDING p's own mbox_lock, and
 * NOT releasing it until this function returns. If that pop (or death)
 * crossed the BLOCK policy's low-water mark (depth <= limit/2, or the
 * proc died), unlinks the waiter list from p->mbox_send_waiters and wakes
 * every entry, ENTIRELY under the lock.
 *
 * Wake-ALL, not wake-one: every woken waiter re-enters march_sched_send's
 * retry loop and re-checks capacity there, re-parking if the mailbox
 * filled back up before it got scheduled. The resulting thundering herd is
 * bounded by the waiter count, which is simpler than a single-handoff
 * protocol (design locked in the task-8 brief).
 *
 * CORRECTNESS-CRITICAL: waking under the lock, not after releasing it.
 * An earlier version of this code detached the list under the lock but
 * called march_sched_wake on each entry AFTER releasing it, to avoid
 * holding mbox_lock across march_sched_wake's PROC_PARKED spin (since removed; a
 * liveness/performance concern, not a correctness one -- see the old
 * comment this replaced). That left a real, deterministic-once-triggered
 * race: a waiter can be woken by a source that has NOTHING to do with
 * this drain -- another sender targeting IT directly, a stale timer, a
 * supervised-death wake -- while it is still sitting in the JUST-DETACHED
 * (no longer reachable from p->mbox_send_waiters, but not yet fully
 * walked) local list. That waiter resumes, finds itself no longer
 * discoverable via ANY target's live mbox_send_waiters (this function
 * already NULLed p->mbox_send_waiters before any of this), concludes
 * (correctly, per mbox_unlink_send_waiter's contract) that it has nothing
 * to unlink, and retries -- possibly re-registering on a mailbox (this
 * one or a different one) and WRITING its own send_wait_next field at the
 * exact moment THIS function's traversal was still READING that same
 * field (`next = w->send_wait_next`) to find where to continue -- an
 * unsynchronized read/write race on send_wait_next that can sever the
 * remainder of the chain (orphaning every waiter after the raced-on node,
 * a silent lost wakeup) or hand back garbage.
 *
 * Doing the ENTIRE walk (read next, wake) under p's mbox_lock removes the
 * window: every node on this chain either (a) is genuinely PARKED/WAITING
 * and cannot touch its own send_wait_next until march_sched_wake actually
 * resumes it -- which THIS loop hasn't called yet for that node -- or (b)
 * is a proc trying to REGISTER on some mailbox, which requires acquiring
 * THAT mailbox's mbox_lock first. If the mailbox it wants to register on
 * is `p` itself, that acquire blocks until this function returns (we hold
 * p's lock the whole time). If it's registering on a DIFFERENT proc's
 * mailbox, that requires the OTHER proc's mbox_lock, which doesn't
 * synchronize with this one directly -- but a proc can only be READING or
 * WRITING send_wait_next while attempting to join/leave exactly ONE list
 * at a time, and mbox_unlink_send_waiter (called right after every park
 * returns, before any re-registration attempt) always tries to remove
 * itself from its PREVIOUS target first; since that previous target here
 * is `p`, and `p`'s lock is held for this whole function, that unlink
 * cannot proceed until we release it -- so the re-registration write
 * cannot happen until after this loop has moved past that node. This
 * cannot deadlock: march_sched_wake never waits on its target (a PARKED
 * target is enqueued by its own scheduler once parked; see sched_loop), and
 * it touches only the TARGET's status/wake_pending, not p's mbox_lock. The cost is
 * pure serialization -- other senders trying to register on p, or other
 * receive-side pops on p, wait for this loop to finish -- bounded by the
 * waiter count, same bound the wake-all design already accepts. */
static void mbox_wake_send_waiters_if_low(march_proc *p) {
    if (!p->mbox_send_waiters
            || !(p->mbox_limit == 0
                 || mbox_user_msgs(p) <= p->mbox_limit / 2))
        return;
    march_proc *w = p->mbox_send_waiters;
    p->mbox_send_waiters = NULL;
    while (w) {
        march_proc *next = w->send_wait_next;
        w->send_wait_next = NULL;
        /* After the last touch of w's link: see march_proc.send_wait_linked. */
        atomic_store_explicit(&w->send_wait_linked, 0, memory_order_release);
        march_sched_wake(w);
        w = next;
    }
}

/* Remove `self` from `target->mbox_send_waiters` if it is still linked
 * there. MUST be called under target's mbox_lock (acquired by the
 * caller); does not itself acquire or release it. Called by
 * mbox_block_register_and_park immediately after march_sched_park_self
 * returns, UNCONDITIONALLY, before any retry/re-registration.
 *
 * self will usually already be absent: the common case is a normal
 * drain-triggered wake, and mbox_wake_send_waiters_if_low above already
 * fully unlinked (and NULLed the link field of) every waiter it woke,
 * entirely under this same lock, before ever calling march_sched_wake --
 * so by the time a normally-woken self resumes and gets here, there is
 * nothing left to do, and that is treated as success (a target that died
 * while we were parked -- see the PROC_DEAD reap branch in sched_loop --
 * also already ran this exact drain-and-wake, so it's the same case).
 *
 * self will be FOUND here only when park_self returned for a reason OTHER
 * than this target's own drain -- a spurious wake: another sender
 * targeting self directly, a stale march_sched_recv_until timer entry
 * firing late, or a supervised actor-death wake -- while self was still
 * genuinely linked in target->mbox_send_waiters, never drained. Without
 * this unconditional unlink, retrying while still linked would
 * re-register self ON TOP of its own still-present entry
 * (self->send_wait_next = target->mbox_send_waiters, which already
 * equals self or points through self), corrupting the chain into a
 * self-loop or an orphaned tail -- deterministic on the very first
 * spurious wake while linked, no race required to trigger it (distinct
 * from, and in addition to, the race mbox_wake_send_waiters_if_low's
 * comment above addresses). */
static void mbox_unlink_send_waiter(march_proc *target, march_proc *self) {
    march_proc **link = &target->mbox_send_waiters;
    while (*link) {
        if (*link == self) {
            *link = self->send_wait_next;
            self->send_wait_next = NULL;
            atomic_store_explicit(&self->send_wait_linked, 0, memory_order_release);
            return;
        }
        link = &(*link)->send_wait_next;
    }
    /* Not found: already taken (and woken, under the same lock, by
     * mbox_wake_send_waiters_if_low or the PROC_DEAD reap branch) --
     * nothing to do. */
}

/* ── Trampoline ───────────────────────────────────────────────────────── */

#ifdef MARCH_TSAN_BUILD
/* TSAN runs a deferred signal handler (the preempt tick) on the green stack
 * with every signal blocked, so the stack cannot grow by SIGSEGV there: a tick
 * near a page boundary killed the process.  Grow it now, while it can. */
__attribute__((noinline))
static void proc_reach_down(void) {
    volatile char deep[64 * 1024];
    for (size_t i = sizeof deep; i > 0; i -= 1024) deep[i - 1] = 0;
}
#else
#  define proc_reach_down() ((void)0)
#endif

static void proc_run(void *arg) {
    march_proc *proc = (march_proc *)arg;

    /* This proc's very first execution resumes here (via makecontext), not
     * at "the instruction after its own swapcontext-away call" like every
     * later resume — so it must complete the handoff that sched_loop's
     * MARCH_ASAN_SWITCH_TO_PROC started, exactly once, before it can safely
     * start its own switch-away later (else ASan sees back-to-back
     * start_switch_fiber calls with no finish in between and aborts with
     * "starting fiber switch while in fiber switch"). */
    MARCH_ASAN_SWITCH_DONE(proc);

    proc_reach_down();

    /* Run the user-supplied function. */
    proc->fn(proc->arg);

    /* Function returned — mark dead and hand control back to the scheduler.
     * This proc never resumes after this switch, so there is no matching
     * MARCH_ASAN_SWITCH_DONE call. */
    march_sched_exit();
    /* If we ever return here the OS context is gone — abort defensively. */
    march_abort(__func__);
}

#if !MARCH_FAST_CTX
/* makecontext() accepts only int-sized variadic arguments.  We split the
 * 64-bit proc pointer into high/low 32-bit halves for portability. */
static void proc_trampoline(int arg_hi, int arg_lo) {
    /* Reassemble the pointer without sign-extension hazards. */
    uintptr_t addr = ((uintptr_t)(uint32_t)arg_hi << 32)
                   | ((uintptr_t)(uint32_t)arg_lo);
    proc_run((void *)addr);
}
#endif

/* ── Public API ───────────────────────────────────────────────────────── */

/* Read a cgroup CPU quota as a whole number of CPUs, or 0 if there is no
 * quota (or it cannot be read).  Rounds UP, so a 1.5-CPU limit gets 2
 * schedulers rather than 1 -- the scheduler count is a parallelism budget,
 * not a hard cap, and rounding down would leave a fractional allowance
 * permanently unusable. */
#if defined(__linux__)
static int cgroup_quota_cpus(void) {
    /* cgroup v2: "$MAX $PERIOD", where MAX is "max" when unlimited. */
    FILE *f = fopen("/sys/fs/cgroup/cpu.max", "r");
    if (f) {
        char maxbuf[64];
        long long period = 0;
        int got = fscanf(f, "%63s %lld", maxbuf, &period);
        fclose(f);
        if (got == 2 && period > 0 && strcmp(maxbuf, "max") != 0) {
            long long quota = strtoll(maxbuf, NULL, 10);
            if (quota > 0) return (int)((quota + period - 1) / period);
        }
        return 0;   /* present and unlimited -- do not fall through to v1 */
    }
    /* cgroup v1: quota and period in separate files; quota -1 is unlimited. */
    long long quota = -1, period = 0;
    f = fopen("/sys/fs/cgroup/cpu/cpu.cfs_quota_us", "r");
    if (f) { if (fscanf(f, "%lld", &quota) != 1) quota = -1; fclose(f); }
    f = fopen("/sys/fs/cgroup/cpu/cpu.cfs_period_us", "r");
    if (f) { if (fscanf(f, "%lld", &period) != 1) period = 0; fclose(f); }
    if (quota > 0 && period > 0) return (int)((quota + period - 1) / period);
    return 0;
}
#endif

/* How many CPUs this PROCESS may actually use.
 *
 * Not simply sysconf(_SC_NPROCESSORS_ONLN): that reports the machine's online
 * CPUs and ignores both ways a container narrows them, which is precisely the
 * environment where oversubscribing hurts most.  Measured in a Docker
 * container pinned to one CPU: `nproc` says 1 and
 * `getconf _NPROCESSORS_ONLN` says 14.  Taking sysconf at face value there
 * would start 14 scheduler threads on one CPU -- worse than the flat default
 * of 4 this replaced, which is exactly the regression this function exists to
 * avoid.
 *
 *   - sched_getaffinity covers CPU *pinning* (docker --cpuset-cpus, k8s CPU
 *     manager static policy), which sysconf does not see.
 *   - the cgroup quota covers CPU *bandwidth* (docker --cpus, k8s CPU limits),
 *     which neither sysconf nor affinity sees.
 *
 * Take the smallest of whatever is available, floored at 1: a failing or
 * nonsensical probe must yield a slow scheduler, never a zero-thread one,
 * which would hang rather than run slowly. */
int march_sched_usable_cpus(void) {
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n < 1) n = 1;
#if defined(__linux__)
    {
        cpu_set_t set;
        CPU_ZERO(&set);
        if (sched_getaffinity(0, sizeof set, &set) == 0) {
            int aff = CPU_COUNT(&set);
            if (aff >= 1 && aff < n) n = aff;
        }
        int quota = cgroup_quota_cpus();
        if (quota >= 1 && quota < n) n = quota;
    }
#endif
    return (int)n;
}

/* One scheduler per usable CPU, clamped to the table.  At least 1. */
static int auto_sched_count(void) {
    long n = march_sched_usable_cpus();
    if (n < 1) n = 1;
    if (n > MARCH_MAX_SCHEDULERS) n = MARCH_MAX_SCHEDULERS;
    return (int)n;
}

/* The scheduler count to use when the environment says nothing.
 *
 * A build that pinned MARCH_NUM_SCHEDULERS to a positive value gets exactly
 * that -- a pin WINS over auto, because the C harnesses that pin themselves
 * to 1 or 4 are asserting properties of that specific thread count, and on a
 * single-core machine an auto default would turn them into silent no-ops.
 * Otherwise (the shipped build, where the macro is 0) track the machine. */
static int default_sched_count(void) {
#if MARCH_NUM_SCHEDULERS > 0
    int n = MARCH_NUM_SCHEDULERS;
    return (n > MARCH_MAX_SCHEDULERS) ? MARCH_MAX_SCHEDULERS : n;
#else
    return auto_sched_count();
#endif
}

void march_sched_init(void) {
    /* Cache the OS page size for use in the async-signal-safe SIGSEGV handler. */
    (void)sched_page_size();

    for (int i = 0; i < STAT_SHARDS; i++)
        atomic_store_explicit(&g_stat[i].v[MARCH_STAT_PROCS_SPAWNED], 0,
                              memory_order_relaxed);
    atomic_store_explicit(&g_all_done,       0, memory_order_relaxed);
    atomic_store_explicit(&g_live_procs,     0, memory_order_relaxed);
    atomic_store_explicit(&g_live_nondaemon, 0, memory_order_relaxed);
    atomic_store_explicit(&g_sched_shutdown, 0, memory_order_relaxed);
    atomic_store_explicit(&g_runq_head, (march_proc *)NULL, memory_order_relaxed);
    g_runq_tail = NULL;
    /* C harnesses (e.g. test_scheduler_mbox.c) call march_sched_init() and
     * then spawn/send without ever running the scheduler, so a prior test's
     * g_runq_len could still be nonzero here — reset it alongside head/tail
     * so march_sched_stat(2) starts each init at a known 0. */
    atomic_store_explicit(&g_runq_len, 0, memory_order_relaxed);
    /* Re-init (e.g. a C test harness calling march_sched_init() a second
     * time in the same process) keeps the directory and its chunks rather
     * than freeing them: an unlocked reader (march_sched_find, the
     * MARCH_DEBUG walker) may still hold a pointer.  Zeroing every slot and
     * live count is enough to make every pid look unregistered again;
     * reg_source_refill takes such a chunk over when its turn comes. */
    {
        march_registry *r = atomic_load_explicit(&g_registry, memory_order_relaxed);
        for (int64_t ci = 0; r && ci < r->nchunks; ci++) {
            march_reg_chunk *c = atomic_load_explicit(&r->chunks[ci], memory_order_relaxed);
            if (!c) continue;
            for (int64_t j = 0; j < MARCH_REG_CHUNK; j++)
                atomic_store_explicit(&c->slots[j], NULL, memory_order_relaxed);
            atomic_store_explicit(&c->live, 0, memory_order_relaxed);
        }
        g_reg_next_chunk = 0;
        g_reg_source     = (reg_source){ 0 };
    }
    g_timer_len = 0;   /* keep the heap allocation; the mutex is static */

    /* g_stack_free (Task 12) is deliberately NOT reset here. Its entries are
     * mmap reservations, which are process-wide OS state — a re-init (e.g.
     * a C test harness calling march_sched_init() a second time in the same
     * process, as test_scheduler_churn.c's reuse phase does) runs in the
     * SAME address space, so a still-mapped reservation from before the
     * re-init is exactly as valid and reusable as one retired moments ago.
     * Clearing the list here would only turn already-reusable mappings back
     * into leaks with no safety benefit. */

    /* Resolve the OS scheduler-thread count.
     *
     * MARCH_NUM_SCHEDULERS (the macro) is the DEFAULT; MARCH_NUM_SCHEDULERS
     * (the environment variable) is a REQUEST that may raise it as well as
     * lower it, bounded only by MARCH_MAX_SCHEDULERS -- the size of g_scheds.
     * Until 2026-09 the request was clamped to the compile-time default and
     * anything larger was dropped without a word, so MARCH_NUM_SCHEDULERS=14
     * ran four threads and every parallel-scaling table taken on a >4-core
     * machine was really measuring four threads against four threads.
     *
     * A request this build cannot satisfy is still clamped -- g_scheds is a
     * fixed-size table -- but it is now reported on stderr, naming both the
     * request and the bound.  Anything unusable (non-numeric, <= 0) is also
     * reported and falls back to the default rather than being silently read
     * as some other number.
     *
     * Setting it to 1 serializes all green-thread execution onto a single OS
     * thread (no concurrent March code), which is the only configuration
     * under which the current non-atomic local refcounting is race-free. */
    g_num_scheds = default_sched_count();
    {
        const char *env = getenv("MARCH_NUM_SCHEDULERS");
        if (env && *env) {
            long n;
            if (strcmp(env, "auto") == 0) {
                /* One scheduler per online CPU -- the same thing the default
                 * already does on an unpinned build, and an explicit way to
                 * ask for it on a build that pinned a count.  Always
                 * satisfiable: clamped silently, since the user asked for
                 * "whatever fits". */
                g_num_scheds = auto_sched_count();
            } else {
                char *end = NULL;
                errno = 0;
                n = strtol(env, &end, 10);
                if (end == env || (end && *end != '\0') || errno == ERANGE) {
                    fprintf(stderr,
                            "march: MARCH_NUM_SCHEDULERS=\"%s\" is not a number "
                            "or \"auto\"; using %d scheduler threads\n",
                            env, g_num_scheds);
                } else if (n < 1) {
                    fprintf(stderr,
                            "march: MARCH_NUM_SCHEDULERS=%ld is not a valid "
                            "scheduler count (minimum 1); using %d\n",
                            n, g_num_scheds);
                } else if (n > MARCH_MAX_SCHEDULERS) {
                    fprintf(stderr,
                            "march: MARCH_NUM_SCHEDULERS=%ld exceeds this "
                            "build's maximum of %d; using %d scheduler threads "
                            "(rebuild the runtime with "
                            "-DMARCH_MAX_SCHEDULERS=%ld to raise it)\n",
                            n, MARCH_MAX_SCHEDULERS, MARCH_MAX_SCHEDULERS, n);
                    g_num_scheds = MARCH_MAX_SCHEDULERS;
                } else {
                    g_num_scheds = (int)n;
                }
            }
        }
    }
    for (int i = 0; i < g_num_scheds; i++) {
        memset(&g_scheds[i], 0, sizeof(march_scheduler));
        march_deque_init(&g_scheds[i].local_queue);
        g_scheds[i].id = i;
    }

    /* Install the SIGSEGV handler that enables lazy stack growth.
     * Idempotent: a CAS inside ensures it runs at most once per process. */
    install_stack_growth_handler();
}

int march_sched_num_schedulers(void) { return g_num_scheds; }

/* The epoch pin table lives in march_dispatch.c (its reclaim condition reads
 * it).  These WEAK fallbacks let the standalone scheduler tests, which link
 * march_scheduler.c without the dispatch table, resolve the symbols: with no
 * dispatch table there is nothing to pin (same discipline as
 * march_signal_drain below). */
__attribute__((weak)) uint32_t march_epoch_current(void) { return 1; }
__attribute__((weak)) int      march_epoch_pin(uint32_t e) { (void)e; return 0; }
__attribute__((weak)) void     march_epoch_unpin(uint32_t e) { (void)e; }
__attribute__((weak)) uint32_t march_frame_epoch(void) { return 0; }
__attribute__((weak)) void march_frame_clear(void **head) { (void)head; }
__attribute__((weak)) void march_hcr_prune_migration_pins(void) {}
__attribute__((weak)) void march_dispatch_release_main_reservation(void) {}
/* march_runtime.c's open-call table; nothing to sweep without it. */
__attribute__((weak)) void march_open_calls_actor_died(int64_t pid) { (void)pid; }
static _Thread_local void *foreign_code_frames;
__attribute__((noinline)) void **march_sched_frame_slot(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    return p ? &p->code_frames : &foreign_code_frames;
}

/* ocap phase 4: same shape as march_sched_frame_slot, for march_proc.auth.
 * Code outside a green thread (the main OS thread before the scheduler runs,
 * a listener thread) gets a per-OS-thread slot that starts empty. */
/* march_handle.c's; this default serves a link that leaves the handle box
 * out (the scheduler's C unit tests), where nothing is ever entered.  A weak
 * definition, not a weak reference: macOS ld refuses an undefined one. */
__attribute__((weak)) void march_handle_leave_abandoned(void *h) { (void)h; }
static _Thread_local march_auth_state foreign_auth;
__attribute__((noinline)) march_auth_state *march_sched_auth_state(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    return p ? &p->auth : &foreign_auth;
}
/* Its own body, not a call of the one above: every capability check reads
 * the slot through this, and a second call there cost 5-8% on the frame
 * benchmarks. */
__attribute__((noinline)) void **march_sched_auth_slot(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    return p ? &p->auth.auth : &foreign_auth.auth;
}

void march_sched_hold_next_spawn(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (p) atomic_store_explicit(&p->hold_next_spawn, 1, memory_order_relaxed);
}

uint32_t march_sched_work_epoch(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    return p ? atomic_load_explicit(&p->code_epoch, memory_order_relaxed) : 0;
}
uint32_t march_sched_current_epoch(void) {
    uint32_t frame_epoch = march_frame_epoch();
    return frame_epoch ? frame_epoch : march_sched_work_epoch();
}

/* The epoch a new proc runs at: its spawner's (II.4.3: a task spawned by an
 * old handler runs old code), else the current one; with one pin taken on
 * it.  The spawner holds a pin on its own epoch, so that pin cannot fail; the
 * current epoch holds its role pin, so a failure there only means an
 * activation advanced it between the load and the pin -- reload and retry. */
static uint32_t spawn_code_epoch(int from_parent) {
    march_proc *parent = (from_parent && tl_sched) ? tl_sched->current : NULL;
    uint32_t pe = parent ? march_sched_current_epoch() : 0;
    if (pe && march_epoch_pin(pe) == 0) return pe;
    for (;;) {
        uint32_t e = march_epoch_current();
        if (march_epoch_pin(e) == 0) return e;
    }
}

/* The signal mask scheduler threads run green threads under, recorded by the
 * first sched_loop.  getcontext() stores the CALLING thread's mask in the
 * new context, and every swap into it restores that mask on the scheduler
 * thread.  A proc spawned from a thread that blocks signals (the observe and
 * shell listener threads block all of them) would therefore run with SIGSEGV
 * blocked, and the first lazy stack-growth fault on its green stack would
 * kill the whole process without a word (Linux, 4 KiB pages: 33 nested
 * 96-byte frames were enough).  sched_spawn_common gives such a proc this
 * mask instead. */
static sigset_t   g_sched_sigmask;
static _Atomic int g_sched_sigmask_set;
static _Atomic int g_sched_sigmask_claim;   /* sched_loop: who records it */

/* With the fast context (MARCH_FAST_CTX) a green thread runs under the mask
 * of whichever thread dispatches it -- nothing is restored at the switch --
 * so every such thread unblocks the synchronous fault signals the
 * stack-growth handler depends on, once, before its first dispatch: a
 * scheduler at the top of sched_loop, a loop host in march_sched_host_run.
 * Neither changes its mask afterwards while green threads can run. */
static void sched_unblock_fault_signals(void) {
#if MARCH_FAST_CTX
    static __thread int done;
    if (done) return;
    done = 1;
    sigset_t m;
    sigemptyset(&m);
    sigaddset(&m, SIGSEGV);
    sigaddset(&m, SIGBUS);
    sigaddset(&m, SIGILL);
    sigaddset(&m, SIGFPE);
    pthread_sigmask(SIG_UNBLOCK, &m, NULL);
#endif
}

/* march_runtime.c (STRONG; WEAK no-op fallbacks for the standalone scheduler
 * tests below, beside march_signal_drain's). */
void march_incrc(void *p);
void march_cap_release(void *layers);

static march_proc *sched_spawn_common(void (*fn)(void *), void *arg,
                                      int is_daemon, int pinned,
                                      int follow_current,
                                      march_sched_host *host) {
    march_proc *p = (march_proc *)calloc(1, sizeof(march_proc));
    if (!p) {
        fputs("march_sched: out of memory (process alloc)\n", stderr);
        return NULL;
    }

    p->is_daemon  = is_daemon;
    p->pinned     = pinned;
    p->host       = host;
    /* NEW→RUNNABLE: trivially single-winner (the proc is not yet published
     * to any other thread); the enqueue below is the one matching enqueue. */
    p->status     = PROC_RUNNABLE;
    p->priority   = PRIO_NORMAL;
    p->reductions = MARCH_REDUCTION_BUDGET;
    p->fn         = fn;
    p->arg        = arg;
    p->mailbox    = NULL;
    p->mbox_tail  = NULL;
    p->control_mailbox = NULL;
    p->control_mbox_tail = NULL;
    atomic_init(&p->mbox_count, 0);
    atomic_init(&p->user_mbox_count, 0);
    atomic_init(&p->mbox_markers, 0);
    atomic_init(&p->mbox_lock, 0);
    atomic_init(&p->mbox_wait_mode, 0);
    p->owner_sched = NULL;
#ifdef MARCH_TSAN_BUILD
    p->tsan_fiber = __tsan_create_fiber(0);
#endif

    /* Allocate the stack: reserve MARCH_STACK_MAX virtual memory, make only
     * the top MARCH_STACK_INITIAL bytes read/write initially.  The rest grows
     * on demand via the SIGSEGV handler.
     *
     * Prefer recycling a retired reservation from the free-list (Task 12) —
     * under spawn-churn workloads this keeps live VMA/RSS bounded near the
     * concurrency level instead of growing 1:1 with total-procs-ever-
     * spawned. Not under MARCH_ASAN_BUILD: ASan's fake-stack machinery
     * tracks per-fiber shadow state keyed by the stack's address range, and
     * handing that same range to a new, unrelated fiber right after a prior
     * one used it is exactly the kind of reuse ASan's fiber annotation
     * assumes doesn't happen — so ASan builds always take the fresh-mmap
     * path and keep leaking, same as before this task (the leak is
     * bounded and diagnostic builds are not the workload this fixes). */
    p->stack_base = NULL;
    march_ctx  *cached_ctx = NULL;   /* with a stack from host->cache */
    /* `main` (follow_current 3) takes its own, larger reservation and never a
     * recycled one; see main_stack_max.  If the address space will not give
     * that much, it falls through to an ordinary stack. */
    if (follow_current == 3) {
        size_t max = main_stack_max();
        if (max > MARCH_STACK_MAX)
            p->stack_base = stack_alloc_sized(max, &p->stack_alloc, &p->stack_mmap_base);
    }
#ifndef MARCH_ASAN_BUILD
    if (!p->stack_base && host && host->ncache > 0) {
        host->ncache--;
        p->stack_mmap_base = host->cache[host->ncache].mmap_base;
        p->stack_base      = host->cache[host->ncache].stack_base;
        p->stack_alloc     = MARCH_STACK_MAX + sched_page_size();
        cached_ctx         = host->cache[host->ncache].ctx;
    }
    if (!p->stack_base) {
        char *warm_base = NULL;
        if (stack_warm_take(&p->stack_mmap_base, &warm_base, &cached_ctx)) {
            p->stack_base  = warm_base;
            p->stack_alloc = MARCH_STACK_MAX + sched_page_size();
        }
    }
    if (!p->stack_base)
        p->stack_base = stack_reuse(&p->stack_alloc, &p->stack_mmap_base);
#endif
    if (!p->stack_base)
        p->stack_base = stack_alloc_lazy(&p->stack_alloc, &p->stack_mmap_base);
    if (!p->stack_base) {
        fputs("march_sched: failed to allocate process stack\n", stderr);
        march_stat_bump(MARCH_STAT_STACK_FAIL);
        free(p);
        return NULL;
    }

    /* Build the execution context -- in its own allocation, freed at the
     * reap (see the ctx field comment in march_scheduler.h). */
#if MARCH_FAST_CTX
    {
        /* The stack's top is fixed; stack_base is its committed low end. */
        char *top = cached_ctx
            ? (char *)p->stack_mmap_base + MARCH_STACK_MAX + MARCH_STACK_INITIAL
            : (char *)p->stack_base + MARCH_STACK_INITIAL;
        p->ctx = cached_ctx ? cached_ctx : (march_ctx *)malloc(sizeof(march_ctx));
        if (!p->ctx) {
            fputs("march_sched: out of memory (context alloc)\n", stderr);
            march_stat_bump(MARCH_STAT_STACK_FAIL);
            munmap(p->stack_mmap_base, p->stack_alloc);
            free(p);
            return NULL;
        }
        march_ctx_make(p->ctx, top, proc_run, p);
    }
#else
    if (cached_ctx) {
        /* A context getcontext initialised for an earlier proc of this host
         * (see march_sched_host.cache): makecontext below rebuilds it, over
         * the whole stack as far as it had grown. */
        p->ctx = cached_ctx;
        char *top = (char *)p->stack_mmap_base + p->stack_alloc;
        p->ctx->uc_stack.ss_sp   = p->stack_base;
        p->ctx->uc_stack.ss_size = (size_t)(top - (char *)p->stack_base);
        p->ctx->uc_link          = NULL;
        if (atomic_load_explicit(&g_sched_sigmask_set, memory_order_acquire))
            p->ctx->uc_sigmask = g_sched_sigmask;
        sigdelset(&p->ctx->uc_sigmask, SIGSEGV);
        sigdelset(&p->ctx->uc_sigmask, SIGBUS);
        sigdelset(&p->ctx->uc_sigmask, SIGILL);
        sigdelset(&p->ctx->uc_sigmask, SIGFPE);
    } else {
        p->ctx = (ucontext_t *)calloc(1, sizeof(ucontext_t));
        if (!p->ctx || getcontext(p->ctx) != 0) {
            fputs(p->ctx ? "march_sched: getcontext failed\n"
                         : "march_sched: out of memory (context alloc)\n", stderr);
            march_stat_bump(MARCH_STAT_STACK_FAIL);
            free(p->ctx);
            munmap(p->stack_mmap_base, p->stack_alloc);
            free(p);
            return NULL;
        }
        /* The whole committed window, up to the reservation's end: the
         * commit is page-granular, so MARCH_STACK_INITIAL (4 KiB) is a whole
         * page, and on 16 KiB-page systems (Apple silicon) a 4 KiB context
         * would start the stack 12 KiB below the top of its page -- 12 KiB
         * resident and never used, and a growth fault after 4 KiB. */
        p->ctx->uc_stack.ss_sp   = p->stack_base;
        p->ctx->uc_stack.ss_size = (size_t)((char *)p->stack_mmap_base + p->stack_alloc
                                            - (char *)p->stack_base);
        p->ctx->uc_link          = NULL; /* Trampoline manages the return explicitly. */
        /* Spawned from a thread that is not a scheduler: run under the
         * schedulers' mask, not the caller's (see g_sched_sigmask).  Whatever
         * happens to the mask record, the synchronous fault signals the
         * stack-growth handler depends on are never blocked in a green thread. */
        if (!tl_sched) {
            if (atomic_load_explicit(&g_sched_sigmask_set, memory_order_acquire))
                p->ctx->uc_sigmask = g_sched_sigmask;
            sigdelset(&p->ctx->uc_sigmask, SIGSEGV);
            sigdelset(&p->ctx->uc_sigmask, SIGBUS);
            sigdelset(&p->ctx->uc_sigmask, SIGILL);
            sigdelset(&p->ctx->uc_sigmask, SIGFPE);
        }
    }

    /* Pass the proc pointer as two 32-bit ints (makecontext portability). */
    uintptr_t addr  = (uintptr_t)(void *)p;
    int       arg_hi = (int)(uint32_t)(addr >> 32);
    int       arg_lo = (int)(uint32_t)(addr & 0xFFFFFFFFu);
    makecontext(p->ctx, (void (*)(void))proc_trampoline, 2, arg_hi, arg_lo);
#endif

    /* After every failure return above: the pin is dropped only at the reap. */
    /* follow_current: 1 = unpinned maintenance, 2 = the current epoch (a
     * supervisor restart), 3 = baseline main, 0 = inherit (everything else). */
    uint32_t entry_epoch;
    if (follow_current == 3) {
        entry_epoch = 1; /* compiled main belongs to the baseline image */
        if (march_epoch_pin(entry_epoch) != 0) {
            fputs("march: baseline entry epoch unavailable after replay\n", stderr);
            abort();
        }
    } else if (follow_current == 1) {
        entry_epoch = 0u;
    } else {
        /* A host spawns from its loop, outside any green thread, so its proc
         * has no parent epoch to inherit: it enters the current one. */
        entry_epoch = host ? host_pin_take(host) : 0u;
        if (!entry_epoch) entry_epoch = spawn_code_epoch(follow_current == 0);
    }
    atomic_init(&p->code_epoch, entry_epoch);
    /* ocap phase 4: the child starts under its spawner's authority (design
     * §7: a worker spawned under a limit is limited for life).  Its own
     * reference, released at the reap. */
    {
        void *auth = *march_sched_auth_slot();
        if (auth) {
            march_incrc(auth);
            p->auth.auth = auth;
        }
    }
    /* A spawn the spawner asked to start held (march_sched_hold_next_spawn):
     * the hold is on the child before it can run, so its spawn marker, if
     * any, is deferred like any other. */
    {
        march_proc *parent = tl_sched ? tl_sched->current : NULL;
        if (parent && atomic_exchange_explicit(&parent->hold_next_spawn, 0,
                                               memory_order_relaxed))
            atomic_store_explicit(&p->epoch_holds, 1, memory_order_relaxed);
    }

    registry_add(p, host ? &host->reg : NULL);
    march_stat_bump(MARCH_STAT_PROCS_SPAWNED);
    live_add(host, is_daemon);
    /* a scan already past p's slot would miss it */
    if (host) sched_note_hosted_spawn(); else sched_note_activity();

    /* Push to the local deque if called from a scheduler thread (owner push,
     * Chase-Lev-legal).  From non-scheduler threads (e.g. the main OS
     * thread), push to the global run queue instead — pushing to a Chase-Lev
     * deque from a thread that is not the deque's owner races with the
     * owner's pop.
     *
     * A pinned proc goes to the scheduler-0-only pin queue from either
     * caller: a worker's deque could be stolen from, and the global runq is
     * popped by every scheduler.
     *
     * A hosted proc is not queued at all: march_sched_host_spawn dispatches
     * it at once.  A proc spawned FROM a hosted one (tl_sched is the host's
     * scheduler struct, whose deque nobody pops) is an ordinary proc and
     * goes to the global run queue. */
    if (host) {
        /* dispatched by the caller */
    } else if (proc_is_pinned(p)) {
        pin_runq_push(p);
    } else if (tl_sched && !tl_sched->host) {
        /* march_deque_push returns -1 when the local deque is at
         * MARCH_DEQUE_CAPACITY (4096). Silently dropping the return value
         * here used to strand p: it's already RUNNABLE and counted in
         * g_live_procs, but never queued anywhere and therefore never
         * dispatched -- every scheduler thread eventually idle-parks with
         * live, runnable-but-unreachable procs forever (livelock, not a
         * crash). Fall back to the global run queue, which is unbounded and
         * always accepts. dbg_mark_enqueued is called by whichever push
         * path actually succeeds, since global_runq_push does its own
         * marking and a proc must be marked enqueued exactly once.
         */
        if (march_deque_push(&tl_sched->local_queue, p) == 0) {
            dbg_mark_enqueued(p, "spawn_local_push");
        } else {
            global_runq_push(p);
        }
    } else {
        global_runq_push(p);
    }

    return p;
}

march_proc *march_sched_spawn(void (*fn)(void *), void *arg) {
    return sched_spawn_common(fn, arg, 0, 0, 0, NULL);
}

march_proc *march_sched_spawn_pinned(void (*fn)(void *), void *arg) {
    return sched_spawn_common(fn, arg, 0, 1, 0, NULL);
}

march_proc *march_sched_spawn_daemon(void (*fn)(void *), void *arg) {
    return sched_spawn_common(fn, arg, 1, 0, 0, NULL);
}

march_proc *march_sched_spawn_main(void (*fn)(void *), void *arg,
                                   int sched_pinned) {
    march_proc *p = sched_spawn_common(fn, arg, 0, sched_pinned, 3, NULL);
    march_dispatch_release_main_reservation();
    return p;
}

march_proc *march_sched_spawn_current(void (*fn)(void *), void *arg) {
    return sched_spawn_common(fn, arg, 0, 0, 2, NULL);
}

march_proc *march_sched_spawn_daemon_unpinned(void (*fn)(void *), void *arg) {
    return sched_spawn_common(fn, arg, 1, 0, 1, NULL);
}

/* ── Per-thread scheduler loop with work-stealing ────────────────────── */

/* Wake every parked daemon proc that has an empty mailbox.  Called from the
 * idle branch of sched_loop once shutdown has been requested and no
 * non-daemon procs remain: the woken daemons' march_sched_recv returns
 * MARCH_RECV_NO_MSG, their loops (actor_green_thread) break, and they die —
 * letting g_live_procs drain to 0 so the scheduler can exit.  Daemons with
 * pending messages are left alone; the normal send/wake path handles them
 * and a later idle iteration picks them up once drained.
 * Returns the number of procs woken. */
static int wake_idle_daemons(void) {
    int woken = 0;
    march_reclaim_enter();
    pthread_mutex_lock(&g_registry_mu);
    march_registry *r = atomic_load_explicit(&g_registry, memory_order_relaxed);
    for (int64_t i = 0; r && i < r->nchunks * MARCH_REG_CHUNK; i++) {
        march_reg_chunk *c = registry_chunk(r, i, memory_order_relaxed);
        if (!c) { i |= MARCH_REG_MASK; continue; }   /* skip the whole chunk */
        march_proc *q = atomic_load_explicit(&c->slots[i & MARCH_REG_MASK],
                                             memory_order_relaxed);
        if (!q || !q->is_daemon) continue;
        if (atomic_load_explicit(&q->status, memory_order_acquire) == PROC_WAITING
                && !mbox_waiting_has_deliverable(q)) {
            march_sched_request_stop(q);
            woken++;
        }
    }
    pthread_mutex_unlock(&g_registry_mu);
    march_reclaim_exit();
    return woken;
}

/* Deferred Signal.watch drain.  The REAL implementation lives in
 * march_runtime.c (it runs pending March signal handlers) and is a STRONG
 * symbol, so it overrides this WEAK no-op whenever the full runtime is linked.
 * The weak fallback exists so the standalone scheduler unit tests
 * (test/test_scheduler{,_mt}.c, which link ONLY march_scheduler.c, not the rest
 * of the runtime) resolve the symbol instead of failing at link time — the same
 * weak-symbol discipline as g_http_shutdown in march_runtime.c.  Called from the
 * scheduler loop body — a normal C stack, never signal context. */
__attribute__((weak)) void march_signal_drain(void) { }

/* march_incrc lives in march_runtime.c (STRONG); this WEAK no-op is the same
 * standalone-unit-test fallback as march_signal_drain above, so march_self
 * can take the reference it hands out without the scheduler harnesses
 * failing to link. */
__attribute__((weak)) void march_incrc(void *p) { (void)p; }

/* march_decrc lives in march_runtime.c (STRONG); the same standalone-unit-test
 * fallback, for march_cancel_token_unref. */
void march_decrc(void *p);
__attribute__((weak)) void march_decrc(void *p) { (void)p; }

/* Releases one reference to an authority slot value (march_runtime.c,
 * STRONG); the same standalone-unit-test fallback as above. */
__attribute__((weak)) void march_cap_release(void *layers) { (void)layers; }

/* Releases a dead proc's Diagnostics crash context (march_runtime.c, STRONG);
 * the same standalone-unit-test fallback as above. */
__attribute__((weak)) void march_diag_proc_exit(void *ctx) { (void)ctx; }

/* march_reclaim's free function for a reaped proc: runs once no thread can
 * still hold a pointer it resolved before the reap (see the retire call in
 * sched_loop's PROC_DEAD branch).  Its context and stack were released at
 * the reap already. */
static void proc_free(void *v) {
    march_proc *p = (march_proc *)v;
#ifdef MARCH_TSAN_BUILD
    if (p->tsan_fiber) __tsan_destroy_fiber(p->tsan_fiber);
#endif
    free(p->drop_q);
    free(p);
    march_stat_bump(MARCH_STAT_PROCS_FREED);
}

/* Dispatch-time check of the context about to be resumed.
 *
 * Resuming a corrupt or freed ucontext is the one way this runtime dies of
 * SIGSEGV WITHOUT a "march: fatal" line: setcontext/swapcontext restores the
 * saved uc_sigmask before jumping to the saved pc, so a garbage context
 * typically blocks SIGSEGV and then faults, and the kernel kills the process
 * with the default action ("Segmentation fault (core dumped)", nothing else).
 * That is exactly what native_run_until_idle_ping_pong printed once on the
 * Linux amd64 CI leg (specs/todos/2026-10-04-run-until-idle-ping-pong-
 * segfault-14-scheds.md).  A legitimately saved green-thread context never
 * blocks the synchronous fault signals (sched_spawn_common strips them, and
 * no green thread switches out with them blocked) and its stack pointer is
 * inside its own reservation, so either violation means the proc's context
 * is not one it saved: report it here, at the dispatch, with the pid and
 * the bad words, and abort, instead of letting the switch die silently.
 *
 * Cost: two bit tests and, on Linux, two compares, next to a swapcontext
 * that itself makes a sigprocmask syscall. */
#if MARCH_FAST_CTX
/* The fast context saves no signal mask: green threads run under their
 * thread's, which sched_unblock_fault_signals keeps clear of SIGSEGV/SIGBUS.
 * The stack-pointer check is the whole check, on every platform. */
static void dispatch_check_ctx(const march_scheduler *sched, const march_proc *p) {
    uint64_t sp = (uint64_t)(uintptr_t)p->ctx->sp;
    uint64_t lo = (uint64_t)(uintptr_t)p->stack_mmap_base;
    uint64_t hi = lo + (uint64_t)p->stack_alloc;
    if (__builtin_expect(lo == 0 || (sp >= lo && sp <= hi), 1)) return;
    fprintf(stderr,
            "march_sched[BUG]: dispatch of pid %lld on scheduler %d with a "
            "context it did not save (stack pointer outside its stack): "
            "saved sp=0x%llx, stack [0x%llx, 0x%llx], status=%d\n",
            (long long)p->pid, sched->id, (unsigned long long)sp,
            (unsigned long long)lo, (unsigned long long)hi,
            (int)atomic_load_explicit(&p->status, memory_order_acquire));
    march_abort(__func__);
}
#else
static uint64_t ctx_saved_sp(const ucontext_t *uc) {
#if defined(__linux__) && defined(__x86_64__)
    return (uint64_t)uc->uc_mcontext.gregs[REG_RSP];
#elif defined(__linux__) && defined(__aarch64__)
    return (uint64_t)uc->uc_mcontext.sp;
#else
    (void)uc;   /* macOS: uc_mcontext is a pointer; not dereferenced here */
    return 0;
#endif
}

static void dispatch_check_ctx(const march_scheduler *sched, const march_proc *p) {
    const ucontext_t *uc = p->ctx;
    int mask_bad = sigismember(&uc->uc_sigmask, SIGSEGV) == 1
                   || sigismember(&uc->uc_sigmask, SIGBUS) == 1;
    uint64_t sp = ctx_saved_sp(uc);
    uint64_t lo = (uint64_t)(uintptr_t)p->stack_mmap_base;
    uint64_t hi = lo + (uint64_t)p->stack_alloc;
    int sp_bad = sp != 0 && lo != 0 && (sp < lo || sp > hi);
    if (__builtin_expect(!mask_bad && !sp_bad, 1)) return;
    fprintf(stderr,
            "march_sched[BUG]: dispatch of pid %lld on scheduler %d with a "
            "context it did not save (%s%s%s): saved sp=0x%llx, stack "
            "[0x%llx, 0x%llx], status=%d\n",
            (long long)p->pid, sched->id,
            mask_bad ? "signal mask blocks SIGSEGV/SIGBUS" : "",
            mask_bad && sp_bad ? ", " : "",
            sp_bad ? "stack pointer outside its stack" : "",
            (unsigned long long)sp, (unsigned long long)lo,
            (unsigned long long)hi,
            (int)atomic_load_explicit(&p->status, memory_order_acquire));
    march_abort(__func__);
}
#endif /* MARCH_FAST_CTX */

#ifndef MARCH_ASAN_BUILD
/* Keep dead hosted proc [p]'s stack and context for its host's next spawn.
 * 0 (the caller retires them as usual) when the cache is full or the stack
 * grew past HOST_CACHE_COMMIT_MAX, so a cached stack never pins more than
 * that much resident memory. */
static int host_cache_put(march_proc *p) {
    march_sched_host *h = p->host;
    if (h->ncache >= HOST_CACHE_MAX) return 0;
    char *top = (char *)p->stack_mmap_base + p->stack_alloc;
    if (top - (char *)p->stack_base > HOST_CACHE_COMMIT_MAX) return 0;
    h->cache[h->ncache].mmap_base  = p->stack_mmap_base;
    h->cache[h->ncache].stack_base = (char *)p->stack_base;
    h->cache[h->ncache].ctx        = p->ctx;
    h->ncache++;
    return 1;
}
#endif

/* Tear down a proc that just switched back to its scheduler DEAD: the
 * registry, its epoch pin and authority, parked senders, its mailbox, its
 * stack and context, and finally the struct (through march_reclaim).  Run by
 * the scheduler (or loop host) that dispatched it, on that thread's native
 * stack, right after the switch.  `p` is not touched after it returns. */
static void sched_reap_dead(march_proc *p) {
    atomic_store_explicit(&p->hold_next_spawn, 0, memory_order_relaxed);
    /* The open-call table (march_runtime.c, "Open calls"): fail every call
     * this proc held, so its callers get Err("actor died") now, and drop
     * the calls it was waiting on.  BEFORE registry_remove, which frees the
     * pid for reuse, and before the mailbox drain below, so a call queued
     * here reports the death rather than a dropped message. */
    march_open_calls_actor_died(p->pid);
    registry_remove(p);
    march_frame_clear(&p->code_frames);
    /* ocap phase 4: the proc's reference to its authority. */
    if (p->auth.auth) {
        void *auth = p->auth.auth;
        p->auth.auth = NULL;
        march_cap_release(auth);
    }
    /* What frames this thread never left had saved (it died inside
     * them: a crash, a stop, a kill). */
    if (p->auth.saved) {
        void **saved = p->auth.saved;
        uint32_t n = p->auth.len;
        p->auth.saved = NULL;
        p->auth.len = p->auth.cap = 0;
        for (uint32_t i = 0; i < n; i++) march_cap_release(saved[i]);
        free(saved);
    }
    /* Handle uses it never left (killed while parked in a recv or
     * an accept, or dead of a panic inside one): leave them, or a
     * close of the box would wait for ever for this thread.  Weak:
     * a test link may leave march_handle.c out. */
    if (p->auth.entered) {
        void **entered = p->auth.entered;
        uint32_t n = p->auth.elen;
        p->auth.entered = NULL;
        p->auth.elen = p->auth.ecap = 0;
        while (n > 0) march_handle_leave_abandoned(entered[--n]);
        free(entered);
    }
    /* The epoch pin taken at spawn (or moved there by an advance):
     * dropped exactly once, here.  The PROC_DEAD release store
     * orders the proc's last code_epoch write before this read. */
    {
        uint32_t ce = atomic_load_explicit(&p->code_epoch,
                                           memory_order_relaxed);
        if (ce && !(p->host && host_pin_put(p->host, ce))) march_epoch_unpin(ce);
    }
    march_hcr_prune_migration_pins();
    live_sub(p->host, p->is_daemon);
    /* Task 8: wake any senders parked under MARCH_MBOX_BLOCK
     * waiting for THIS proc's mailbox to drain below low-water --
     * it never will now, since p just died. Unconditional (not
     * gated on the low-water check mbox_wake_send_waiters_if_low
     * uses for the ordinary drain path -- every waiter needs
     * waking here, not just enough to cross a threshold), but the
     * SAME "walk and wake entirely under p's own mbox_lock"
     * discipline -- see mbox_wake_send_waiters_if_low's comment
     * for why waking after releasing the lock is a real,
     * deterministic-once-triggered race, not just a style choice.
     * This is also the release half of the dead-during-registration
     * race closed by the recheck in mbox_block_register_and_park --
     * see its comment for the full happens-before argument (this
     * release pairs with that acquire). */
    mbox_lock_acquire(p);
    march_proc *dead_w = p->mbox_send_waiters;
    p->mbox_send_waiters = NULL;
    while (dead_w) {
        march_proc *dead_next = dead_w->send_wait_next;
        dead_w->send_wait_next = NULL;
        /* After the last touch of the link, and before `p` can be
         * retired below: a parked sender that reads 0 here knows it
         * need not (and must not) dereference `p` again. */
        atomic_store_explicit(&dead_w->send_wait_linked, 0,
                              memory_order_release);
        march_sched_wake(dead_w);
        dead_w = dead_next;
    }
    mbox_lock_release(p);
    /* Task 14: dispose every message still queued in this proc's
     * mailbox -- it will never be received now that p is DEAD, and
     * without this the queue leaks (mailbox nodes are already freed
     * by mbox_pop; only the payloads leak) for the lifetime of the
     * program.
     *
     * Collect-then-dispose, NOT dispose-under-lock: march_mbox_dispose
     * can re-enter this module (see the re-entrancy contract on
     * march_sched_set_msg_dtor) -- the registered runtime dtor is
     * march_decrc, whose free path can run an arbitrary
     * FFI-registered C dtor (march_run_resource_dtor), and a dtor
     * that sends on cleanup would spin forever on p->mbox_lock if we
     * were still holding it. So: pop every message under the lock
     * into a local list (mbox_pop already fully unlinks each node,
     * so holding the msg outside the lock is safe), release the
     * lock, THEN dispose each one.
     *
     * This drain happens BEFORE the stack retire below to keep proc
     * teardown logically grouped (wake senders -> drain queue ->
     * retire stack); mailbox nodes are heap allocations independent
     * of the proc's stack mapping, so the two have no ordering
     * dependency on each other. */
    {
        /* Raw node pops (markers included): an epoch marker is
         * disposed through the marker dtor, which gives back the
         * epoch pin it holds; everything else through the message
         * dtor. */
        march_mbox_node *drained = NULL;
        mbox_lock_acquire(p);
        while (p->control_mailbox || p->mailbox) {
            int ctl = p->control_mailbox != NULL;
            march_mbox_node *dn = ctl
                ? mbox_unlink(p, &p->control_mailbox,
                              &p->control_mbox_tail, NULL,
                              p->control_mailbox, 1)
                : mbox_unlink(p, &p->mailbox, &p->mbox_tail, NULL,
                              p->mailbox, 0);
            dn->next = drained;
            drained = dn;
        }
        mbox_lock_release(p);
        while (drained) {
            march_mbox_node *next = drained->next;
            if (drained->marker) march_marker_dispose(drained->msg,
                                                      drained->epoch);
            else march_mbox_dispose(drained->msg);
            free(drained);
            drained = next;
        }
    }
    /* Recycle the STACK reservation (Task 12) and free the execution
     * context (below) — the rest of the proc STRUCT, 256 bytes on
     * macOS/arm64, still leaks; see the "Deliberately NOT munmap ...
     * / free(p)" comment immediately below for why that part is
     * unchanged (Task 2's timers and cross-thread actor-meta
     * readers depend on `p` staying valid forever). The stack
     * mapping has no such reader: see the safety argument on the
     * stack free-list definitions above (stack_reuse/stack_retire)
     * for the full case that nothing can touch a dead proc's stack
     * after this point. Not under MARCH_ASAN_BUILD — see the
     * comment at the stack_reuse call site in sched_spawn_common.
     *
     * After this point p->stack_mmap_base is NULL (so the
     * MARCH_DEBUG fatal walker, which reads it with no lock, skips
     * this proc) and p's ucontext/stack_base are stale/garbage;
     * both are fine because a DEAD proc is never dispatched or
     * grown again. */
#ifndef MARCH_ASAN_BUILD
    /* A stack of another size than the uniform one (main's) is not recycled:
     * every list below assumes the uniform size. */
    if (p->stack_mmap_base && !stack_is_uniform(p->stack_alloc)) {
        munmap(p->stack_mmap_base, p->stack_alloc);
        p->stack_mmap_base = NULL;
        p->stack_base      = NULL;
    }
    /* A hosted proc's stack and context go back to its host, for the next
     * one (march_sched_host.cache); this runs on the host's thread. */
    if (p->host && p->stack_mmap_base && p->ctx && host_cache_put(p)) {
        p->stack_mmap_base = NULL;
        p->stack_base      = NULL;
        p->ctx             = NULL;
        march_stat_bump(MARCH_STAT_STACKS_RECYCLED);
        march_stat_bump(MARCH_STAT_CTX_RELEASED);
    }
    /* Any other proc's (one released by its host, or never hosted) goes on
     * the warm list when it fits there, as it is. */
    if (p->stack_mmap_base && p->ctx
        && stack_warm_put(p->stack_mmap_base, (char *)p->stack_base,
                          p->stack_alloc, p->ctx)) {
        p->stack_mmap_base = NULL;
        p->stack_base      = NULL;
        p->ctx             = NULL;
        march_stat_bump(MARCH_STAT_STACKS_RECYCLED);
        march_stat_bump(MARCH_STAT_CTX_RELEASED);
    }
    if (p->stack_mmap_base) {
        stack_retire(p->stack_mmap_base);
        p->stack_mmap_base = NULL;
        p->stack_base      = NULL;
        march_stat_bump(MARCH_STAT_STACKS_RECYCLED);
    }
#endif
    /* The execution context goes with the stack, by the same
     * argument (the stack free-list comment above): this proc never
     * runs again, and nothing else ever reads its context -- the
     * stale cross-thread readers the comment below is about touch
     * status, pid and mailbox fields only.  Its final swapcontext
     * saved into it BEFORE control reached this thread, so nothing
     * is writing it either.  Freed in EVERY build, unlike the stack:
     * under ASAN a stale reader of a dead proc's context is then a
     * reported use-after-free rather than a silent read.  This is
     * 880 of the struct's 1136 bytes on macOS/arm64
     * (specs/progress/2026-09-17-proc-ctx-released-at-death.md). */
    /* The Diagnostics crash context this proc still held (a context
     * left set by a path that skipped with_context's cleanup, such
     * as a task cancellation).  Dropped outside every lock, like the
     * mailbox payloads above. */
    if (p->diag_ctx) {
        void *dctx = p->diag_ctx;
        p->diag_ctx = NULL;
        march_diag_proc_exit(dctx);
    }
    if (p->ctx) {
        free(p->ctx);
        p->ctx = NULL;
        march_stat_bump(MARCH_STAT_CTX_RELEASED);
    }
    /* Retire the struct itself.  It is unreachable to NEW readers:
     * registry_remove ran above, the actor's own thread unpublished
     * its meta's green_thread (MARCH_GT_EXITED) before its fn
     * returned, and every holder
     * that can outlive a proc (Task word 2, reply-ref field 0, timer
     * entries) stores a pid and resolves it through the registry.
     * A reader that resolved it earlier is inside a critical section,
     * and march_reclaim frees `p` only after every such section has
     * ended.  `p` is not touched below this line.
     *
     * The history the comment below records is why this cannot be a
     * plain free(p): it was one, and a stale cross-thread reader
     * corrupted the heap. */
    march_stat_bump(MARCH_STAT_PROCS_RETIRED);
    march_reclaim_retire(p, proc_free);
    /* Why not free(p) here (historical, 2026-08; what march_reclaim
     * replaced):
     *
     * march_actor_meta.green_thread (march_runtime.c) holds a
     * march_proc* that is read from OTHER OS threads (do_actor_death,
     * march_actor_broadcast_migrate, march_actor_call/reply) with NO
     * synchronization against this thread's registry_remove/free —
     * only the SEPARATE g_registry array (walked by
     * march_sched_wait_idle / wake_idle_daemons, under g_registry_mu)
     * had that protection. A reader on another thread can therefore
     * still be mid-dereference of `p` (or about to dereference it)
     * at the exact moment this branch would have freed it and a
     * later spawn's calloc reused the same address for an unrelated
     * proc — confirmed via ThreadSanitizer as a genuine, not
     * benign, data race causing heap corruption (intermittent
     * SIGSEGV/SIGBUS/hangs) under supervision's kill-then-
     * immediately-respawn pattern, and reproducible with plain
     * kill()+spawn() with no supervision involved at all.
     *
     * Leaving `p` (and its stack mmap) allocated forever makes every
     * stale reader safe: p->status still correctly reads PROC_DEAD
     * (already-dead handling is required everywhere regardless, so
     * this adds no new cases to handle), and the memory is never
     * repurposed out from under a reader that hasn't yet noticed
     * the process died. This trades an unreclaimed-memory leak
     * (bounded by total actors ever spawned+killed over a program's
     * lifetime) for eliminating the crash; proper reclamation
     * (e.g. reference counting or an epoch/hazard-pointer scheme)
     * was the separate, larger undertaking that is now
     * march_reclaim (specs/progress/2026-09-23-proc-struct-
     * reclamation-metas.md). */
}

static void sched_loop(march_scheduler *sched) {
    /* Set up the per-thread alternate signal stack before running any green
     * threads.  The SIGSEGV handler for lazy stack growth requires SA_ONSTACK
     * so it can run even when the green thread's stack is exhausted. */
    setup_alt_stack();
    sched_unblock_fault_signals();
    /* One writer: the first scheduler to claim it (they all start at once,
     * and two plain writes of the mask would race). */
    int unclaimed = 0;
    if (atomic_compare_exchange_strong_explicit(&g_sched_sigmask_claim,
            &unclaimed, 1, memory_order_relaxed, memory_order_relaxed)) {
        sigset_t m;
        if (pthread_sigmask(SIG_SETMASK, NULL, &m) == 0) {
            g_sched_sigmask = m;
            atomic_store_explicit(&g_sched_sigmask_set, 1, memory_order_release);
        }
    }

#ifdef MARCH_TSAN_BUILD
    /* Capture this OS thread's own native execution as a TSan fiber, once,
     * so every swapcontext() that resumes it can name it explicitly. */
    sched->tsan_fiber = __tsan_get_current_fiber();
#endif

    /* Touch march_tls_reductions BEFORE publishing sched->running (which
     * makes the preemption daemon start signalling this thread).  On Darwin,
     * _Thread_local storage is materialized lazily on first access via
     * tlv_get_addr -> tlv_allocate_and_initialize -> MALLOC.  The SIGUSR1
     * preemption handler writes this TLS variable; if its first-ever access
     * on this thread happens INSIDE the signal handler, the handler calls
     * malloc mid-signal — async-signal-unsafe — and corrupts the allocator
     * state of whatever this thread was interrupted in (calloc'd proc
     * structs, mailbox nodes, March heap objects), which surfaced as wild
     * garbage ucontexts and heap-metadata crashes under actor churn. */
    march_tls_reductions = MARCH_REDUCTION_BUDGET;
    /* From here until the end of this function the handler may write TLS.
     * Same thread as the handler, so program order is the ordering that
     * matters; release/acquire documents it. */
    atomic_store_explicit(&sched->tls_live, 1, memory_order_release);

    tl_sched = sched;
    /* This thread is now a quiescent-state reader for march_reclaim: online,
     * with a quiescent state announced at the top of every iteration below. */
    march_reclaim_sched_attach();
    __atomic_store_n(&sched->entered, 1, __ATOMIC_RELAXED);
    atomic_store_explicit(&sched->started_ns, march_mono_ns(), memory_order_relaxed);
    atomic_store_explicit(&sched->running, 1, memory_order_release);
    unsigned int steal_seed = (unsigned int)sched->id;
    /* When the previous task cooperatively yielded (PROC_RUNNABLE after running),
     * try to steal work from another scheduler before re-running the yielded
     * task.  Without this, all workers can deadlock in a LIFO spin where each
     * pops its own yielded spin-waiter instead of running the leaf tasks that
     * would unblock them. */
    int last_yielded = 0;

    while (!atomic_load_explicit(&g_all_done, memory_order_acquire)) {
        /* Quiescent state: no green thread is running on this thread, so no
         * pointer anything resolved in the previous slice can still be live
         * (a resolved pointer never survives a context switch -- the
         * suspending swapcontexts check it).  One release store when the
         * epoch has moved, nothing otherwise; this is the whole per-dispatch
         * cost of reclamation on a scheduler thread. */
        march_reclaim_quiescent();

        /* Run any pending Signal.watch handlers on this normal stack before
         * dispatching green threads.  Cheap when idle (five atomic loads). */
        march_signal_drain();

        /* Check the global run queue FIRST, every iteration.  It is the only
         * path cross-thread enqueues (wakes, external spawns) arrive on, and
         * a scheduler whose local deque never drains — e.g. a wait_idle/
         * task_await spinner that yields and is re-pushed locally every
         * turn — would otherwise never look at it.  At MARCH_NUM_SCHEDULERS=1
         * that is a guaranteed livelock: main spins in its own deque forever
         * while the actor it woke starves in the global queue.  The check is
         * one lock-free acquire load when the queue is empty (the common
         * case); FIFO pop order doubles as wake fairness. */
        /* The run-next slot first (see runnext_put), unless this scheduler
         * has taken it RUNNEXT_STREAK_MAX times in a row: then the global
         * queue gets its turn. */
        march_proc *p = NULL;
        if (sched->runnext_streak < RUNNEXT_STREAK_MAX) {
            p = sched_take_runnext(sched);
            if (p) sched->runnext_streak++;
        }
        if (!p) {
            sched->runnext_streak = 0;
            p = global_runq_pop();
        }
        /* Set for procs dequeued from a queue whose pop already did its own
         * dbg_mark_dequeued (run-next slot, global runq, pin queue). */
        int from_global = (p != NULL);

        /* Single-scheduler: use steal (FIFO) for fairness and compatibility.
         * Multi-scheduler: use pop (LIFO) for cache locality; steal from others.
         * Exception: if the previous task yielded, try to steal first to avoid
         * the LIFO livelock described above.
         *
         * Scheduler 0 additionally serves the pin queue (procs that may only
         * run on this thread; see pin_runq_push).  It sits right after the
         * global runq, ahead of the local deque, because like the global runq
         * it is where cross-thread wakes of a pinned proc land and nobody
         * else can drain it.  In the yielded case it comes AFTER the
         * steal-from-others attempt, mirroring what a yielded unpinned proc
         * gets: the yielder (which may be the pinned one) is re-run only if no
         * other scheduler's work could be stolen first, so a pinned spinner
         * cannot starve leaf tasks any more than an unpinned one could. */
        if (p) {
            /* run the globally-queued proc */
        } else if (g_num_scheds <= 1) {
            p = (march_proc *)march_deque_steal(&sched->local_queue);
        } else if (last_yielded) {
            /* Yielded task goes back; steal from others to make progress. */
            p = NULL;
            for (int attempts = 0; attempts < g_num_scheds - 1; attempts++) {
                steal_seed = steal_seed * 1103515245 + 12345;
                int victim = (int)((steal_seed >> 16) % g_num_scheds);
                if (victim == sched->id) victim = (victim + 1) % g_num_scheds;
                p = (march_proc *)march_deque_steal(&g_scheds[victim].local_queue);
                if (p) break;
            }
            if (!p && sched->id == 0) {
                p = pin_runq_pop();
                from_global = (p != NULL);
            }
            if (!p) p = (march_proc *)march_deque_pop(&sched->local_queue);
        } else {
            if (sched->id == 0) {
                p = pin_runq_pop();
                from_global = (p != NULL);
            }
            if (!p) p = (march_proc *)march_deque_pop(&sched->local_queue);
        }
        last_yielded = 0;

        /* Try to steal from another scheduler if local deque is empty. */
        if (!p && g_num_scheds > 1) {
            for (int attempts = 0; attempts < g_num_scheds - 1; attempts++) {
                steal_seed = steal_seed * 1103515245 + 12345;
                int victim = (int)((steal_seed >> 16) % g_num_scheds);
                if (victim == sched->id) victim = (victim + 1) % g_num_scheds;
                p = (march_proc *)march_deque_steal(&g_scheds[victim].local_queue);
                if (p) break;
            }
        }

        /* Nothing queued anywhere we looked: this scheduler's own run-next
         * slot (skipped above on a long streak), then every other one's --
         * a waker that keeps running has not let its target run yet. */
        if (!p) {
            p = sched_take_runnext(sched);
            for (int i = 0; !p && i < g_num_scheds; i++)
                if (i != sched->id) p = sched_take_runnext(&g_scheds[i]);
            if (p) from_global = 1;
        }

        if (p && !from_global) dbg_mark_dequeued(p, "local_pop_or_steal");
        if (p && sched_polls_io()) sched_io_poll_busy();
        if (p) tl_idle_streak = 0;

        if (!p) {
            if (atomic_load_explicit(&g_live_procs, memory_order_acquire) <= 0
                    && atomic_load_explicit(&g_sched_shutdown, memory_order_acquire)) {
                atomic_store_explicit(&g_all_done, 1, memory_order_seq_cst);
                idle_wake(1);   /* the others may be dozing: let them exit too */
                break;
            }
            /* Shutdown endgame: only daemon procs (actor recv loops) remain
             * and nothing is runnable here.  Wake idle daemons so their
             * loops exit; without this, any program that ends main() while
             * an actor is still alive would hang forever right here. */
            if (atomic_load_explicit(&g_sched_shutdown, memory_order_acquire)
                    && atomic_load_explicit(&g_live_nondaemon, memory_order_acquire) <= 0
                    && wake_idle_daemons() > 0)
                continue;  /* woken procs are in the global runq — next
                            * iteration's global_runq_pop picks them up */
            MARCH_SCHED_STAT_BUMP(sched->stat_idle_polls);
            /* No runnable process: wait up to 1ms to avoid burning CPU at
             * idle (sched_yield() alone causes ~99% CPU on a waiting server),
             * or until another thread pushes work onto a shared run queue
             * (idle_wait).  After SCHED_DOZE_AFTER empty waits in a row with
             * no scheduler running anything, the wait may doze (see "Dozing"). */
            /* Offline while asleep, so an idle scheduler never holds back a
             * grace period; online (store + fence) before touching anything. */
            uint64_t idle_t0 = march_mono_ns();
            sched_idle_begin(sched, idle_t0);
            march_reclaim_offline();
            if (any_sched_busy()) tl_idle_streak = 0;
            else if (tl_idle_streak < SCHED_DOZE_AFTER) tl_idle_streak++;
            idle_wait(sched->id, tl_idle_streak >= SCHED_DOZE_AFTER);
            march_reclaim_online();
            sched_io_poll_dispatch();
            uint64_t idle_t1 = march_mono_ns();
            sched_idle_end(sched, idle_t0, idle_t1);
            sched->now_ms = (int64_t)(idle_t1 / 1000000);   /* = march_now_ms() */
            continue;
        }

        /* Claim the proc with a CAS RUNNABLE→RUNNING before executing it.
         * Because enqueue is single-winner (every transition INTO RUNNABLE
         * is one atomic CAS/uncontended store whose winner alone enqueues,
         * and cross-thread pushes are gone), a dequeued proc is referenced
         * by this thread only — so this CAS should never lose.  It is a
         * backstop: if it ever fails with an unexpected state, the single-
         * membership invariant was violated and (in MARCH_DEBUG builds) we
         * abort at the moment it happens instead of corrupting a stack.
         *
         * One legitimate failure exists: march_task_cancel_by_id stores
         * PROC_DEAD cross-thread into a proc that may be sitting in a run
         * queue.  Pre-CAS dispatch ran such a proc anyway (the store was
         * blindly overwritten with RUNNING and the thunk completed,
         * setting the task's done flag); preserve exactly that behavior by
         * claiming DEAD→RUNNING and running it.  Dropping it instead would
         * strand g_live_procs above zero (shutdown hang) and leave
         * task_await spinning on a done flag that never gets set. */
        march_proc_status claim = PROC_RUNNABLE;
        if (!atomic_compare_exchange_strong_explicit(
                &p->status, &claim, PROC_RUNNING,
                memory_order_acq_rel, memory_order_acquire)) {
            if (claim == PROC_DEAD) {
                if (!atomic_compare_exchange_strong_explicit(
                        &p->status, &claim, PROC_RUNNING,
                        memory_order_acq_rel, memory_order_acquire)) {
                    /* DEAD moved under us — nothing else may own a dequeued
                     * proc; drop defensively (debug builds scream). */
#ifdef MARCH_DEBUG
                    fprintf(stderr,
                            "march_sched[BUG]: claim of dequeued pid %lld "
                            "failed twice (status=%d)\n",
                            (long long)p->pid, (int)claim);
                    march_abort(__func__);
#endif
                    continue;
                }
            } else {
#ifdef MARCH_DEBUG
                fprintf(stderr,
                        "march_sched[BUG]: dequeued pid %lld not RUNNABLE "
                        "at claim (status=%d, running_on=%d) — "
                        "single-membership violated\n",
                        (long long)p->pid, (int)claim,
                        atomic_load_explicit(&p->dbg_running_on,
                                             memory_order_acquire));
                march_abort(__func__);
#endif
                continue;   /* stale/duplicate reference: drop, never run */
            }
        }
        p->reductions   = MARCH_REDUCTION_BUDGET;
        /* Atomic store: read by the observe walk (march_obs_actors). */
        __atomic_store_n(&p->owner_sched, sched, __ATOMIC_RELAXED);
        sched->current  = p;
        MARCH_SCHED_STAT_BUMP(sched->stat_dispatches);
        /* Observe counters (march_proc): this scheduler owns p now. */
        int64_t run_ms = atomic_load_explicit(&g_coarse_ms, memory_order_relaxed);
        if (run_ms == 0) {   /* no preemption daemon: the scheduler's own clock */
            if ((sched->stat_dispatches & 1023) == 1) sched->now_ms = march_now_ms();
            run_ms = sched->now_ms;
        }
        march_proc_bump(p->slices);
        atomic_store_explicit(&p->last_run_ms, run_ms, memory_order_relaxed);

        dbg_mark_dispatched(p, sched->id);
        /* A dispatched proc must have a context: NULL means it was reaped,
         * and resuming it would jump into freed memory.  Crash here, at the
         * cause, rather than in a corrupt context switch. */
        if (!p->ctx) {
            fprintf(stderr, "march_sched[BUG]: dispatch of reaped pid %lld (no context)\n",
                    (long long)p->pid);
            march_abort(__func__);
        }
        dispatch_check_ctx(sched, p);
        MARCH_ASAN_SWITCH_TO_PROC(sched, p);
        MARCH_TSAN_SWITCH_TO_PROC(p);
        /* seq_cst: pairs with the dozers' register-then-recheck (see
         * "Dozing" and preempt_daemon's doze). */
        atomic_store_explicit(&sched->busy, 1, memory_order_seq_cst);
        sched_kick_dozers();
        pd_kick_if_dozing();
        march_ctx_swap(&sched->sched_ctx, p->ctx);
        atomic_store_explicit(&sched->busy, 0, memory_order_relaxed);
        MARCH_ASAN_SWITCH_DONE(sched);
        /* march_sched_run_on_sched_stack: p asked for fn to run on this
         * native stack.  Before the status handling below, so p is not
         * re-queued (and cannot be resumed anywhere) until fn has returned. */
        if (__builtin_expect(sched->after_switch_fn != NULL, 0)) {
            void (*fn)(void *) = sched->after_switch_fn;
            sched->after_switch_fn = NULL;
            fn(sched->after_switch_arg);
        }
        dbg_mark_undispatched(p);

        sched->current = NULL;

        march_proc_status st = atomic_load_explicit(&p->status, memory_order_acquire);
        if (st == PROC_RUNNABLE) {
            /* Same overflow hazard as spawn_local_push above: a scheduler
             * thread that yields more than MARCH_DEQUE_CAPACITY procs back
             * to itself in a burst must not silently drop the excess --
             * that strands a RUNNABLE proc forever (livelock). Overflow to
             * the global run queue; mark enqueued via whichever path
             * actually succeeds so exactly one dbg_mark_enqueued fires.
             * A pinned proc never touches the deque (stealable) or the
             * global runq (popped by any scheduler): pin queue only. */
            if (proc_is_pinned(p)) {
                pin_runq_push(p);
            } else if (march_deque_push(&sched->local_queue, p) == 0) {
                dbg_mark_enqueued(p, "yield_repush");
            } else {
                global_runq_push(p);
            }
            last_yielded = 1;
        } else if (st == PROC_PARKED) {
            /* The process called march_sched_recv's slow path: it stored
             * PROC_PARKED then immediately called swapcontext.  Now that
             * swapcontext has returned here, the process's ucontext is fully
             * saved in p->ctx.  Transition to PROC_WAITING so that a waker
             * can now safely CAS WAITING→RUNNABLE and enqueue p without risk
             * of another thread resuming a process whose context isn't saved
             * yet.
             *
             * The PARKED window's wake handoff.  A waker that finds p still
             * PROC_PARKED does not wait for this store any more: it leaves
             * its wake_pending permit and returns (see march_sched_wake).
             * The permit is picked up HERE, after the WAITING store: seq_cst
             * on both sides makes this a Dekker pair with the waker's permit
             * store and status load, so either the waker reads WAITING and
             * enqueues p itself, or this load sees its permit.  Both may
             * happen; the WAITING→RUNNABLE CAS lets exactly one enqueue.
             *
             * The permit is only CLEARED by the CAS winner, never consumed
             * before the CAS: by the time this load runs another waker may
             * already have woken p, p may be running elsewhere, and a
             * permit set now belongs to p's NEXT park -- swallowing it would
             * lose that wake.  p itself is still safe to read: a reap goes
             * through march_reclaim, which cannot free p before this
             * scheduler's next quiescent point.
             *
             * Waiting in the waker instead cost a 1 ms nanosleep whenever
             * this thread was slow to reach the store (after
             * 4096 spins): ~1000 sleeps per 1,000,000
             * messages in bench/actor_ping.march with 14 schedulers, half
             * of its wall time
             * (specs/progress/2026-09-28-plain-actor-ping-slower-than-hot-reload.md).
             * The enqueue goes to the global run queue, as every wake does
             * (see march_sched_wake); pushing to this scheduler's own deque
             * measured the same. */
            atomic_store_explicit(&p->status, PROC_WAITING, memory_order_seq_cst);
            if (atomic_load_explicit(&p->wake_pending, memory_order_seq_cst)) {
                march_proc_status waiting = PROC_WAITING;
                if (atomic_compare_exchange_strong_explicit(
                        &p->status, &waiting, PROC_RUNNABLE,
                        memory_order_acq_rel, memory_order_acquire)) {
                    atomic_store_explicit(&p->wake_pending, 0,
                                          memory_order_relaxed);
                    proc_enqueue_woken(p);
                }
            }
        } else if (st == PROC_DEAD) {
            sched_reap_dead(p);
        }
        /* PROC_WAITING: process parked itself; a wakeup call re-enqueues it. */
    }

    atomic_store_explicit(&sched->running, 0, memory_order_release);
    march_reclaim_sched_detach();
    tl_sched = NULL;
    /* Past this point the handler must not touch TLS: a tick the daemon sent
     * just before it saw running == 0 can still be delivered, and on a
     * worker thread that delivery can land inside pthread_exit's TSD cleanup,
     * where dyld has torn the TLV block down and a TLS access mallocs --
     * inside whatever malloc the interrupted cleanup was in, which traps
     * (specs/progress/2026-09-25-preempt-tick-at-thread-exit-sigtrap.md). */
    atomic_store_explicit(&sched->tls_live, 0, memory_order_release);
}

/* Set up the allocator's per-thread state for the calling OS thread
 * (march_runtime.c, STRONG; this WEAK no-op is the standalone-unit-test
 * fallback, like march_signal_drain below). */
__attribute__((weak)) void march_alloc_thread_warm(void) { }

/* Held by the preemption daemon from its look at a scheduler's [running] to
 * the pthread_kill that follows, and taken once by a worker after its loop has
 * cleared [running].  So a worker cannot exit between the two: march_sched_run
 * joins the workers before it stops the daemon, and pthread_kill on a joined
 * thread reads a freed descriptor (SIGSEGV at exit, on glibc once the thread's
 * stack is unmapped).  Never taken by a signal handler. */
static pthread_mutex_t g_preempt_kill_mu = PTHREAD_MUTEX_INITIALIZER;

static void *sched_thread_entry(void *arg) {
    march_scheduler *sched = (march_scheduler *)arg;
    /* On this thread's own (native, full-size) stack, before any green
     * thread runs here.  Otherwise the thread's first allocation is made by
     * whichever green thread runs first, and mimalloc's lazy per-thread heap
     * setup -- which seeds its random state through the OS CSPRNG
     * (CCRandomGenerateBytes on macOS, several KB of stack) -- runs on that
     * green thread's small, lazily grown stack and faults past its end
     * ("fatal SIGBUS ... fault outside its stack").  A worker that sat idle
     * until an HTTP handler or a task landed on it hit this. */
    march_alloc_thread_warm();
    sched_loop(sched);
    /* A worker thread is about to exit: block the preemption signal so no
     * tick is delivered to it at all during pthread_exit (a pending one is
     * discarded with the thread).  tls_live already makes a delivery here
     * harmless; this closes the window outright, including for a host
     * handler we would chain to.  Worker threads only -- scheduler 0 is the
     * caller's thread, whose mask must survive march_sched_run.  The
     * handler's installation is untouched. */
    sigset_t block;
    sigemptyset(&block);
    sigaddset(&block, march_preempt_signal());
    pthread_sigmask(SIG_BLOCK, &block, NULL);
    /* sched_loop cleared [running], so the daemon starts no new kill on this
     * thread; wait out one it has already decided on. */
    pthread_mutex_lock(&g_preempt_kill_mu);
    pthread_mutex_unlock(&g_preempt_kill_mu);
    return NULL;
}

/* ── Loop hosts: implementation (contract in march_scheduler.h) ──────── */

static _Atomic int g_next_host_id = 0;

march_sched_host *march_sched_host_new(void (*notify)(void *), void *notify_arg) {
    void *mem = NULL;
    if (posix_memalign(&mem, 64, sizeof(march_sched_host)) != 0 || !mem)
        return NULL;
    march_sched_host *h = (march_sched_host *)mem;
    memset(h, 0, sizeof *h);
    pthread_mutex_init(&h->mu, NULL);
    h->notify     = notify;
    h->notify_arg = notify_arg;
    h->sched.host = h;
    /* Above every real scheduler index, so a fatal report or the observe
     * walk (owner_sched->id) tells a loop host from a scheduler. */
    h->sched.id = MARCH_MAX_SCHEDULERS + 1
                + atomic_fetch_add_explicit(&g_next_host_id, 1, memory_order_relaxed);
    h->next_host = atomic_load_explicit(&g_hosts, memory_order_relaxed);
    while (!atomic_compare_exchange_weak_explicit(&g_hosts, &h->next_host, h,
               memory_order_release, memory_order_relaxed)) {}
    return h;
}

/* What sched_loop does for its thread before the first dispatch, minus what
 * only a real scheduler needs (the preempt tick's tls_live/running flags --
 * the preemption daemon never signals a host thread; compiled code still
 * polls the global march_preempt_request and yields through the host). */
static void host_prepare_thread(march_sched_host *h) {
    if (h->prepared) return;
    h->prepared = 1;
    setup_alt_stack();           /* green-stack growth faults land here */
    sched_unblock_fault_signals();
    march_alloc_thread_warm();   /* allocator TLS on the native stack */
    march_tls_reductions = MARCH_REDUCTION_BUDGET;
#ifdef MARCH_TSAN_BUILD
    h->sched.tsan_fiber = __tsan_get_current_fiber();
#endif
}

/* Run one RUNNABLE proc of [h] until it switches back, then settle it: the
 * same claim, switch and post-switch handling as sched_loop's dispatch, with
 * the host's queue standing in for every run queue.  tl_sched is the host's
 * scheduler struct only for the duration, so the loop's own code (outside
 * any green thread) still runs as a foreign thread, as it always has. */
static void host_dispatch(march_sched_host *h, march_proc *p) {
    march_scheduler *sched = &h->sched;
    march_proc_status claim = PROC_RUNNABLE;
    if (!atomic_compare_exchange_strong_explicit(
            &p->status, &claim, PROC_RUNNING,
            memory_order_acq_rel, memory_order_acquire)) {
        /* Nothing else enqueues or cancels a hosted proc (it is never a
         * Task), so this would be a single-membership violation. */
        fprintf(stderr, "march_sched[BUG]: hosted pid %lld not RUNNABLE at "
                "dispatch (status=%d)\n", (long long)p->pid, (int)claim);
        march_abort(__func__);
    }
    p->reductions = MARCH_REDUCTION_BUDGET;
    __atomic_store_n(&p->owner_sched, sched, __ATOMIC_RELAXED);
    MARCH_SCHED_STAT_BUMP(sched->stat_dispatches);
    int64_t run_ms = atomic_load_explicit(&g_coarse_ms, memory_order_relaxed);
    if (run_ms == 0) {
        if ((sched->stat_dispatches & 1023) == 1) sched->now_ms = march_now_ms();
        run_ms = sched->now_ms;
    }
    march_proc_bump(p->slices);
    atomic_store_explicit(&p->last_run_ms, run_ms, memory_order_relaxed);
    dbg_mark_dispatched(p, sched->id);
    if (!p->ctx) {
        fprintf(stderr, "march_sched[BUG]: dispatch of reaped hosted pid %lld\n",
                (long long)p->pid);
        march_abort(__func__);
    }
    dispatch_check_ctx(sched, p);

    march_scheduler *saved = tl_sched;
    tl_sched = sched;
    sched->current = p;
    MARCH_ASAN_SWITCH_TO_PROC(sched, p);
    MARCH_TSAN_SWITCH_TO_PROC(p);
    march_ctx_swap(&sched->sched_ctx, p->ctx);
    MARCH_ASAN_SWITCH_DONE(sched);
    if (__builtin_expect(sched->after_switch_fn != NULL, 0)) {
        void (*fn)(void *) = sched->after_switch_fn;
        sched->after_switch_fn = NULL;
        fn(sched->after_switch_arg);
    }
    dbg_mark_undispatched(p);
    sched->current = NULL;

    march_proc_status st = atomic_load_explicit(&p->status, memory_order_acquire);
    if (h->release && (st == PROC_RUNNABLE || st == PROC_PARKED)) {
        /* Release mode: the proc stops being hosted the first time it
         * switches out and finishes as an ordinary proc on the schedulers.
         * Cleared before the WAITING store below, which publishes the proc
         * to wakers: a waker's WAITING->RUNNABLE CAS (acquire) then reads
         * host == NULL and sends it to the global run queue. */
        p->host = NULL;
        h->live--;
    }
    if (st == PROC_RUNNABLE) {
        proc_enqueue_woken(p);           /* yielded: back of the line */
    } else if (st == PROC_PARKED) {
        /* sched_loop's PARKED handoff, verbatim: the context is saved now;
         * publish WAITING, then redeem a permit a waker left meanwhile. */
        atomic_store_explicit(&p->status, PROC_WAITING, memory_order_seq_cst);
        if (atomic_load_explicit(&p->wake_pending, memory_order_seq_cst)) {
            march_proc_status waiting = PROC_WAITING;
            if (atomic_compare_exchange_strong_explicit(
                    &p->status, &waiting, PROC_RUNNABLE,
                    memory_order_acq_rel, memory_order_acquire)) {
                atomic_store_explicit(&p->wake_pending, 0, memory_order_relaxed);
                proc_enqueue_woken(p);
            }
        }
    } else if (st == PROC_DEAD) {
        h->live--;
        sched_reap_dead(p);
    }
    /* PROC_WAITING: parked; a waker puts it back on the host's queue. */
    /* Only now: the settling above runs as sched_loop's does, on a scheduler
     * thread outside any green thread (host_push sees its own host and skips
     * notify; a reap's disposers see the scheduler control plane). */
    tl_sched = saved;
}

int march_sched_host_spawn(march_sched_host *h, void (*fn)(void *), void *arg) {
    host_prepare_thread(h);
    march_proc *p = sched_spawn_common(fn, arg, 0, 0, 0, h);
    if (!p) return -1;
    h->live++;
    host_dispatch(h, p);
    return 0;
}

int march_sched_host_run(march_sched_host *h) {
    pthread_mutex_lock(&h->mu);
    march_proc *list = h->head;
    h->head = h->tail = NULL;
    h->signalled = 0;
    pthread_mutex_unlock(&h->mu);
    if (list) host_prepare_thread(h);
    /* Exactly the procs that were queued at the take: one that yields or is
     * woken again meanwhile goes back on the queue for the next turn, so a
     * busy proc cannot keep the loop from its sockets. */
    while (list) {
        march_proc *p = list;
        list = p->next;
        p->next = NULL;
        dbg_mark_dequeued(p, "host_run");
        host_dispatch(h, p);
    }
    pthread_mutex_lock(&h->mu);
    int more = h->head != NULL;
    pthread_mutex_unlock(&h->mu);
    return more;
}

void march_sched_host_set_release(march_sched_host *h, int on) {
    h->release = on ? 1 : 0;
}

int64_t march_sched_host_live(const march_sched_host *h) {
    return h->live;
}

void march_sched_host_close(march_sched_host *h) {
    pthread_mutex_lock(&h->mu);
    h->closed = 1;
    pthread_mutex_unlock(&h->mu);
    host_pins_drop(h);
    if (h->reg.chunk) {
        march_reg_chunk *c = h->reg.chunk;
        h->reg.chunk = NULL;
        reg_chunk_put(c);
    }
    /* Last: a shutdown may be waiting for these to reach zero. */
    int64_t k = atomic_exchange_explicit(&h->live_credit, 0, memory_order_relaxed);
    if (k > 0) {
        atomic_fetch_sub_explicit(&g_live_procs, k, memory_order_release);
        atomic_fetch_sub_explicit(&g_live_nondaemon, k, memory_order_release);
    }
}

void march_sched_request_shutdown(void) {
    atomic_store_explicit(&g_sched_shutdown, 1, memory_order_seq_cst);
    idle_wake(1);   /* a dozing scheduler must see it now, not in 250 ms */
}

/* See the header for the contract. The release store pairs with the acquire
 * load in march_sched_recv_mode's loop, which re-reads this on every wake;
 * the wake that follows is what gets a currently-parked p to look. */
void march_sched_request_stop(march_proc *p) {
    if (!p) return;
    atomic_store_explicit(&p->stop_requested, 1, memory_order_release);
    march_sched_wake(p);
}

void march_sched_run(void) {
    atomic_store_explicit(&g_all_done, 0, memory_order_relaxed);

    /* Resolve the preemption signal (a getenv) NOW, while this is the only
     * thread that can run March code.  march_sched_preempt_start used to be
     * the first to ask, and it runs AFTER the workers below are created: a
     * worker can steal `main` and run it while this thread is still in
     * preempt_start, and `main`'s Process.set_env (setenv, which reallocs
     * and frees environ) racing that getenv crashed it on a freed environ
     * entry -- "fatal SIGSEGV ... addr=0x4.. sched=-1", pc in getenv, in the
     * two-node cert_* scenarios whose nodes set their env at the top of
     * main.  Cached after the first call, so every later caller (daemon,
     * workers, stop) reads an atomic, never the environment. */
    (void)march_preempt_signal();

    /* Single-scheduler fast path: no worker threads needed.
     *
     * The preemption daemon IS still needed.  This path used to return without
     * ever calling march_sched_preempt_start(), so MARCH_NUM_SCHEDULERS=1 had
     * no timer preemption at all: the only thing that ever preempted a
     * CPU-bound green thread was compiled code's per-call reduction counter
     * hitting zero.  That made single-scheduler mode — the configuration used
     * to get deterministic, race-free runs — the one place where a green
     * thread could monopolise the scheduler if the counter were ever removed.
     * Caught by the starvation test: a CPU-bound TCO loop starved a sibling
     * green thread here while behaving correctly on >= 2 schedulers, where the
     * sibling merely ran on another OS thread (parallelism, not preemption). */
    if (g_num_scheds <= 1) {
        g_scheds[0].thread = pthread_self();
        __atomic_store_n(&g_scheds[0].started, 1, __ATOMIC_RELAXED);
        march_sched_preempt_start();
        sched_loop(&g_scheds[0]);
        /* Final drain: a Signal.watch delivery that landed just before shutdown
         * (e.g. a synchronous self-raise right before main returns) may have set
         * its pending flag after the loop's last top-of-iteration drain but
         * before g_all_done was observed.  Run it now, on this normal stack. */
        march_signal_drain();
        march_sched_preempt_stop();
        return;
    }

    /* Scheduler 0 runs on the calling thread — record its pthread_t so the
     * preemption daemon can send SIGUSR1 to it like any other worker. */
    g_scheds[0].thread = pthread_self();
    __atomic_store_n(&g_scheds[0].started, 1, __ATOMIC_RELAXED);

    /* Spawn N-1 worker threads; scheduler 0 runs on the calling thread.
     *
     * A create can fail (EAGAIN under a pids cgroup limit or RLIMIT_NPROC),
     * and its result used to be dropped.  glibc stores the new handle BEFORE
     * it clones and frees the thread's stack when the clone fails, so the
     * pthread_join below then read a dangling descriptor: SIGSEGV at exit,
     * after a run that was otherwise correct (reproduced with
     * `docker run --pids-limit 6`).  A scheduler that did not start is left
     * out of the join and of the preemption daemon's signalling -- its deque
     * is initialised and stays empty, so the others' steal attempts on it
     * just miss -- and the shortfall is reported rather than hidden. */
    int n_started = 1;
    for (int i = 1; i < g_num_scheds; i++) {
        int rc = pthread_create(&g_scheds[i].thread, NULL, sched_thread_entry, &g_scheds[i]);
        if (rc != 0) {
            memset(&g_scheds[i].thread, 0, sizeof g_scheds[i].thread);
            fprintf(stderr, "march: could not start scheduler thread %d of %d "
                            "(pthread_create: %s)\n",
                    i + 1, g_num_scheds, strerror(rc));
            continue;
        }
        __atomic_store_n(&g_scheds[i].started, 1, __ATOMIC_RELAXED);
        n_started++;
    }
    if (n_started < g_num_scheds)
        fprintf(stderr, "march: running on %d scheduler threads, not the %d "
                        "requested\n", n_started, g_num_scheds);

    /* Start the preemption daemon now that all pthread_t handles are stored. */
    march_sched_preempt_start();

    sched_loop(&g_scheds[0]);

    for (int i = 1; i < g_num_scheds; i++) {
        if (g_scheds[i].started) pthread_join(g_scheds[i].thread, NULL);
    }

    /* Final drain (see the single-scheduler path above): catch any Signal.watch
     * delivery that raced shutdown, now that all worker threads have joined and
     * this is the only thread running. */
    march_signal_drain();

    march_sched_preempt_stop();
    /* Every scheduler thread is offline now; free what the daemon's last
     * tick left behind (any thread still inside a critical section holds
     * its own share back). */
    march_reclaim_poll();
}

/* NOINLINE — this is a green-thread MIGRATION BARRIER, and that attribute is
 * load-bearing, not a style choice.
 *
 * A green thread that yields here can be re-dispatched on a DIFFERENT OS
 * thread (work stealing / global-runq drain).  `tl_sched` is _Thread_local:
 * the C compiler assumes a function body executes on ONE thread and freely
 * caches the TLS slot address in a callee-saved register.  When this function
 * was inlinable, clang -O2 inlined it into march_sched_wait_idle's loop and
 * HOISTED the tlv_get_addr(tl_sched) out of the loop — so after the first
 * yield migrated the green thread to another OS thread, every subsequent
 * iteration read the ORIGINAL thread's tl_sched, grabbed the WRONG
 * scheduler's ->current (a different, possibly running proc), forced its
 * status to RUNNABLE mid-run, saved over its live ucontext, and resumed the
 * wrong scheduler's sched_ctx on this thread — putting two OS threads inside
 * one sched_loop frame.  Observed as intermittent SIGSEGV/SIGBUS with
 * sched_loop's `sched` register reading back NULL and pc landing inside
 * g_scheds under kill+respawn churn at MARCH_NUM_SCHEDULERS > 1 (verified by
 * disassembly of the miscompiled wait_idle loop, and by the crash vanishing
 * once yield calls re-derive TLS per call).
 *
 * noinline forces every caller through a fresh function entry, whose
 * tlv_get_addr executes on the CURRENT OS thread.  Inside this body there is
 * no TLS access after the swapcontext, so the body itself is
 * migration-safe.  Rule for all future scheduler code: never touch a
 * _Thread_local after a swapcontext that can migrate the green thread, and
 * never let a switch-crossing function be inlined into a loop that reads
 * thread-locals. */
__attribute__((noinline))
void march_sched_yield(void) {
    if (!tl_sched || !tl_sched->current) return;
    march_proc *p = tl_sched->current;
    /* Authorized RUNNING→RUNNABLE transition (single-winner enqueue rule):
     * only the running proc itself performs it, on its own scheduler
     * thread, and the matching enqueue is done exactly once by the owner
     * scheduler after swapcontext returns (post-swap RUNNABLE branch).
     * The only possible contender is march_task_cancel_by_id's cross-
     * thread DEAD store; if it raced us, deliberately overwrite it —
     * pre-CAS dispatch always did — so the cancelled thunk still runs to
     * completion and sets its task's done flag (dropping it here would
     * hang task_await and strand g_live_procs above zero). */
    march_proc_status expect = PROC_RUNNING;
    if (!atomic_compare_exchange_strong_explicit(
            &p->status, &expect, PROC_RUNNABLE,
            memory_order_acq_rel, memory_order_acquire)) {
        atomic_store_explicit(&p->status, PROC_RUNNABLE, memory_order_release);
    }
    march_reclaim_check_switch("march_sched_yield");
    MARCH_ASAN_SWITCH_TO_SCHED(p);
    MARCH_TSAN_SWITCH_TO_SCHED(tl_sched);
    march_ctx_swap(p->ctx, &tl_sched->sched_ctx);
    MARCH_ASAN_SWITCH_DONE(p);
    /* Execution resumes here after the scheduler re-schedules us — possibly
     * on a different OS thread than the one that called this function. */
}

/* march_sched_yield, with fn(arg) handed to the scheduler to run on its own
 * stack after the switch (sched_loop's after_switch_fn).  The proc is still
 * RUNNABLE-but-unqueued while it runs, so nothing can resume the caller
 * before fn returns.  Same TLS discipline as march_sched_yield: tl_sched is
 * read only before the switch. */
__attribute__((noinline))
void march_sched_run_on_sched_stack(void (*fn)(void *), void *arg) {
    if (!tl_sched || !tl_sched->current) { fn(arg); return; }
    tl_sched->after_switch_fn  = fn;
    tl_sched->after_switch_arg = arg;
    march_sched_yield();
}

/* Grace iterations before march_sched_wait_idle backs off to a 1ms poll, so a
 * genuinely-idle wait stops pegging a core. */
#define WAIT_IDLE_SPIN_GRACE 4096

void march_sched_wait_idle(void) {
    if (!tl_sched || !tl_sched->current) return;
    /* `self` is a proc pointer (stable across migrations); it is captured
     * BEFORE the first yield, on the correct thread.  Do NOT read tl_sched
     * anywhere in the loop below: after each march_sched_yield this green
     * thread may be running on a different OS thread, and a cached TLS
     * address would alias the original thread's slot (see the migration-
     * barrier comment on march_sched_yield — this loop is exactly where
     * that miscompilation caused the multi-scheduler stack corruption). */
    march_proc *self = tl_sched->current;
    int64_t spins = 0;   /* a local (stack, not TLS) — migration-safe */
    /* See sched_note_hosted_spawn.  A cancel that unwinds out of the yield
     * below leaves it counted: hosted spawns then bump the activity counter
     * for good, which is correct, only slower. */
    atomic_fetch_add_explicit(&g_idle_scanners, 1, memory_order_seq_cst);
    atomic_thread_fence(memory_order_seq_cst);
    for (;;) {
        /* Give every other runnable proc a turn before checking. */
        march_sched_yield();
        uint64_t activity0 =
            atomic_load_explicit(&g_sched_activity, memory_order_seq_cst);
        int busy = 0;
        march_reclaim_enter();
        pthread_mutex_lock(&g_registry_mu);
        march_registry *r = atomic_load_explicit(&g_registry, memory_order_relaxed);
        for (int64_t i = 0; r && i < r->nchunks * MARCH_REG_CHUNK && !busy; i++) {
            march_reg_chunk *c = registry_chunk(r, i, memory_order_relaxed);
            if (!c) { i |= MARCH_REG_MASK; continue; }   /* skip the whole chunk */
            march_proc *q = atomic_load_explicit(&c->slots[i & MARCH_REG_MASK],
                                                 memory_order_relaxed);
            if (!q || q == self) continue;
            march_proc_status st =
                atomic_load_explicit(&q->status, memory_order_acquire);
            if (st == PROC_RUNNABLE || st == PROC_RUNNING || st == PROC_PARKED) {
                busy = 1;
            } else if (st == PROC_WAITING
                       && mbox_waiting_has_deliverable(q)) {
                /* Message enqueued but wake not yet delivered — transient. */
                busy = 1;
            }
        }
        pthread_mutex_unlock(&g_registry_mu);
        march_reclaim_exit();
        if (!busy) {
            /* Task 16: a proc parked on a real timer (march_sched_park_self_
             * until — e.g. the supervisor's delayed-restart green thread)
             * transitions PROC_PARKED -> PROC_WAITING the moment sched_loop's
             * dispatch loop observes it (see the post-swapcontext PROC_PARKED
             * branch above), with no pending mailbox message to trip the
             * `st == PROC_WAITING && mbox_count > 0` busy check above. Such a
             * proc is invisible to the registry scan even though it is
             * guaranteed to wake and do more work once its deadline passes —
             * so without this check, wait_idle would return "idle" while a
             * restart (or any future timer-based wait) is still pending,
             * breaking the "returns only once the system is quiescent"
             * contract documented below.
             *
             * Task 16 fix-up (Important 1): a bare g_timer_len > 0 check is
             * wrong — the timer heap has no cancellation by design (see its
             * comment), so a proc that already woke early (e.g. a timed
             * Actor.call answered in 1ms out of a 5000ms budget) still has
             * an entry sitting in the heap until its ORIGINAL deadline. That
             * ghost entry would make every run_until_idle() call block for
             * up to the full original timeout of any recently-satisfied
             * timed wait, anywhere in the process. Only count a timer entry
             * as busy if it is LIVE: its stamped `gen` still matches its
             * proc's current park_gen (i.e. that proc has not parked again
             * nor woken since this entry was pushed — see park_gen's field
             * comment in march_scheduler.h) AND that proc's status is still
             * WAITING or PARKED (belt-and-suspenders: a live-gen entry whose
             * proc has since died or gone runnable some other way shouldn't
             * count either). g_timer_heap is the definitive, always-global
             * (not per-scheduler-thread) record of every proc parked on a
             * deadline. Locked independently of g_registry_mu (never nested
             * with it elsewhere in this file), so there is no new
             * lock-ordering hazard.
             *
             * send_after/cancel_timer (specs/progress/2026-08-12-language-
             * level-timers.md) design decision: a MARCH_TIMER_SEND entry is
             * deliberately EXCLUDED from this count, unlike a MARCH_TIMER_
             * WAKE entry. A scheduled send targets some OTHER proc's
             * mailbox at a future deadline — it is not evidence that
             * anything is currently waiting on it the way a parked proc is
             * waiting on its own wake. Counting it as busy would make a
             * long-duration send_after (a periodic tick, a multi-second
             * retry backoff) keep every run_until_idle() call — the
             * test-harness idle-drain primitive — blocked for the FULL
             * remaining delay, which is surprising for a primitive whose
             * whole contract is "return once nothing is happening right
             * now". A real server does not rely on wait_idle to stay
             * alive — it drives march_sched_run() directly, or simply has
             * other non-daemon/actor-daemon procs keeping the process up —
             * and still gets its message delivered on schedule regardless
             * of what this function reports. */
            /* Entries name procs by pid (see march_timer_ent); resolve inside
             * a critical section.  A reaped proc resolves to NULL: not
             * waiting. */
            march_reclaim_enter();
            pthread_mutex_lock(&g_timer_mu);
            int timers_pending = g_timer_wakes_in_flight > 0;
            for (int ti = 0; ti < g_timer_len && !timers_pending; ti++) {
                if (g_timer_heap[ti].kind != MARCH_TIMER_WAKE) continue;
                march_proc *tp = march_sched_find(g_timer_heap[ti].pid);
                if (!tp) continue;
                if (atomic_load_explicit(&tp->park_gen, memory_order_relaxed)
                        != g_timer_heap[ti].gen)
                    continue;   /* ghost: this park call has already ended */
                march_proc_status tst =
                    atomic_load_explicit(&tp->status, memory_order_acquire);
                if (tst == PROC_WAITING || tst == PROC_PARKED) timers_pending = 1;
            }
            pthread_mutex_unlock(&g_timer_mu);
            march_reclaim_exit();
            /* Idle only if nothing created work while we scanned: see
             * g_sched_activity. */
            if (!timers_pending
                && atomic_load_explicit(&g_sched_activity, memory_order_seq_cst)
                   == activity0) {
                atomic_fetch_sub_explicit(&g_idle_scanners, 1, memory_order_relaxed);
                return;
            }
        }
        /* Still busy after yielding: the procs we wait on are runnable only on
         * other (possibly CPU-starved) scheduler threads, or are PARKED/WAITING
         * and not locally runnable — so march_sched_yield() returned with
         * nothing else to run here, and re-dispatched THIS proc immediately
         * (sched_loop's own idle-sleep never fires because we stay runnable).
         * That tight yield->scan loop pegs a core under oversubscription. After
         * a grace period, back off to a 1ms poll (the cadence sched_loop and
         * march_sched_wake already use). No timeout: this still returns only
         * once the system is quiescent, preserving wait-forever semantics. */
        if (spins < WAIT_IDLE_SPIN_GRACE) {
            spins++;
        } else {
            struct timespec ts = { 0, 1000000 }; /* 1ms */
            nanosleep(&ts, NULL);
        }
    }
}

void march_sched_tick(void) {
    if (!tl_sched || !tl_sched->current) return;
    march_proc *p = tl_sched->current;
    p->reductions--;
    if (p->reductions <= 0) {
        march_sched_yield(); /* Budget exhausted — cooperative preemption. */
    }
}

void march_sched_exit(void) {
    if (!tl_sched || !tl_sched->current) return;
    march_proc *p = tl_sched->current;
    /* Release abandoned frames on the proc, where destructor callbacks see
     * its routing context and may safely yield. The proc pointer survives
     * migration; owner_sched below is read after cleanup. */
    march_frame_clear(&p->code_frames);
    march_reclaim_check_switch("march_sched_exit");
    atomic_store_explicit(&p->status, PROC_DEAD, memory_order_release);
    /* This proc never resumes after this switch, so there is no matching
     * MARCH_ASAN_SWITCH_DONE call. */
    MARCH_ASAN_SWITCH_TO_SCHED(p);
    MARCH_TSAN_SWITCH_TO_SCHED(p->owner_sched);
    march_ctx_swap(p->ctx, &p->owner_sched->sched_ctx);
    march_abort(__func__); /* Should never be reached. */
}

march_proc *march_sched_current(void) {
    return tl_sched ? tl_sched->current : NULL;
}


/* observe_count_send (stdlib-only): a remote send (Node.send) leaves the
 * process, so march_sched_send never sees it; the stdlib counts it here on
 * the sending proc.  noinline for the same TLS reason as below. */
__attribute__((noinline))
void march_observe_count_send(void) {
    march_scheduler *s = tl_sched;
    march_proc *p = s ? s->current : NULL;
    if (p) march_proc_bump(p->msgs_out);
}

__attribute__((noinline))
void march_sched_set_held(int64_t n) {
    march_scheduler *s = tl_sched;
    march_proc *p = s ? s->current : NULL;
    if (p) atomic_store_explicit(&p->held, n, memory_order_relaxed);
}

/* Returns 1 if the calling OS thread is currently running inside the scheduler
 * loop (tl_sched is set), 0 otherwise.  Used by march_ensure_sched_started to
 * avoid launching a redundant background thread. */
int march_sched_in_scheduler(void) {
    return tl_sched != NULL;
}

/* self() builtin — the ACTOR whose handler is running.
 *
 * This used to return the proc pointer, on the theory that it was "the PID
 * value used as first arg to send".  It is not: a Pid at the ABI is the
 * ACTOR pointer (march_send takes one, march_spawn returns one,
 * march_pid_of_int hands back meta->actor).  The mistake was invisible
 * because nothing reached this function — `self` was missing from
 * llvm_builtins, so every compiled program naming it died in clang on an
 * undefined symbol instead, and no caller inside the runtime uses it.
 * Returns NULL outside an actor handler (compiled `main` is itself a green
 * thread, and its proc's actor field is NULL because procs are calloc'd).
 * See specs/todos/2026-09-11-self-in-an-actor-handler-does-not-compile.md. */
void *march_self(void) {
    march_proc *cur = march_sched_current();
    /* NULL outside an actor handler.  Not a panic: this file is linked on its
     * own by the C unit-test harnesses in test/dune, which have no
     * march_panic, and the out-of-handler case never reaches here anyway --
     * the typechecker binds the global `self` as Int, so a top-level use
     * lowers to the closure's address rather than a call.  Making THAT an
     * error is a typechecker change, filed with this item. */
    /* An OWNED reference, like pid_of_int and every value-producing builtin:
     * the program drops the pid `self` gave it at its last use (or hands it
     * to a borrowing builtin such as `send`, which then drops it), and a
     * reference it never took would come out of the running actor's own
     * (see march_spawn_common). Measured 2026-09-14 the day `send` became
     * borrowing: actor_send_to_self's count moved by -1 per send. */
    if (cur && cur->actor) march_incrc(cur->actor);
    return cur ? cur->actor : NULL;
}

int64_t march_sched_total_spawned(void) {
    return stat_sum(MARCH_STAT_PROCS_SPAWNED);
}

/* Bytes the pid registry holds now (directory + live chunks), for leak
 * tests: it must track the procs alive, not the procs ever spawned. */
int64_t march_sched_registry_bytes(void) {
    pthread_mutex_lock(&g_registry_mu);
    march_registry *r = atomic_load_explicit(&g_registry, memory_order_relaxed);
    int64_t n = 0;
    if (r) {
        n = (int64_t)(sizeof(march_registry) + (size_t)r->nchunks * sizeof(march_reg_chunk *));
        for (int64_t ci = 0; ci < r->nchunks; ci++)
            if (atomic_load_explicit(&r->chunks[ci], memory_order_relaxed))
                n += (int64_t)sizeof(march_reg_chunk);
    }
    pthread_mutex_unlock(&g_registry_mu);
    return n;
}

march_proc *march_sched_find(int64_t pid) {
    march_registry *r = atomic_load_explicit(&g_registry, memory_order_acquire);
    march_reg_chunk *c = registry_chunk(r, pid, memory_order_acquire);
    if (!c) return NULL;
    return atomic_load_explicit(&c->slots[pid & MARCH_REG_MASK], memory_order_acquire);
}

/* ── Phase 4: compiled-code reduction counting ────────────────────────── */

/* Thread-local reduction budget.  No longer on the compiled hot path (see
 * march_preempt_request below); retained because march_yield_from_compiled
 * refills it and the `task_reductions()` builtin reads it.
 * volatile: zeroed by the SIGUSR1 preemption handler (see Phase 5A). */
volatile _Thread_local int64_t march_tls_reductions = MARCH_REDUCTION_BUDGET;

/* Preemption request flag read by every compiled function on entry.  Plain
 * global on purpose — see the long rationale on the declaration in
 * march_scheduler.h (TLS access is an indirect call per entry on both
 * Darwin/arm64 and Linux/arm64-PIE; this cost 1.75x on bench/fib.march). */
volatile int64_t march_preempt_request = 0;

void march_yield_from_compiled(void) {
    march_sched_cancel_point();
    /* Clear the request FIRST.  If we cleared it after yielding, this thread
     * would re-enter compiled code, immediately observe the still-set flag,
     * and yield again in a tight loop until the daemon happened to clear it. */
    MARCH_PREEMPT_REQUEST_SET(0);
    /* Refill the budget before yielding so the process gets a fresh quantum
     * when it is rescheduled.  Do this unconditionally — if we are not inside
     * a scheduler context the yield below is a no-op, but the counter should
     * still be valid for future use (task_reductions() reads it). */
    march_tls_reductions = MARCH_REDUCTION_BUDGET;
    march_sched_yield();
    march_sched_cancel_point();
}

/* Message disposer for dropped mailbox messages. The runtime registers a
 * real dtor (march_decrc / migrate-free) in Task 14; standalone scheduler
 * builds (and the default, before any caller opts in) leak the payload by
 * design — every message the current test corpus drops is a tagged
 * immediate or a raw C struct owned outside March's RC, not a March heap
 * value. */
static void (*g_mbox_dispose)(void *) = NULL;
void march_sched_set_msg_dtor(void (*fn)(void *)) { g_mbox_dispose = fn; }
static void march_mbox_dispose(void *msg) { if (g_mbox_dispose) g_mbox_dispose(msg); }

void march_sched_set_mbox_limit(march_proc *p, int64_t limit,
                                march_mbox_policy policy) {
    if (!p) return;
    mbox_lock_acquire(p);
    /* Atomic stores: the observe walk reads both without mbox_lock. */
    __atomic_store_n(&p->mbox_limit, limit > 0 ? limit : 0, __ATOMIC_RELAXED);
    __atomic_store_n(&p->mbox_policy, (int32_t)policy, __ATOMIC_RELAXED);
    mbox_lock_release(p);
}

/* True when the caller runs on a scheduler's own OS-thread C stack but not
 * inside a dispatched green thread (march_sched_send's BLOCK self-deadlock
 * guard).  NOINLINE for the reason spelled out on
 * mbox_block_register_and_park below: march_sched_send's retry loop calls
 * this again after a BLOCK park, which can resume the sender on another OS
 * thread.  Written inline in the loop, clang hoisted the tl_sched read out of
 * it, and the post-migration iteration read the OLD scheduler's `current`
 * while that scheduler was dispatching (TSAN, proc_reclaim_kill_respawn at 2
 * and 14 schedulers: march_sched_send vs sched_loop's `current = p`/NULL).
 * An idle old scheduler then made a green-thread sender skip its BLOCK wait. */
__attribute__((noinline))
static int on_sched_control_plane(void) {
    march_scheduler *s = tl_sched;
    return s && !s->current;
}

/* Register the CURRENT green thread as a MARCH_MBOX_BLOCK sender-waiter on
 * `target` (already locked by the caller; this releases the lock) and park
 * until woken. Returns MARCH_SEND_OK if the caller should retry the send
 * (capacity may have opened up, or this was a spurious/permit wake -- the
 * caller's own retry loop re-checks), or MARCH_SEND_DEAD if target died
 * before or during registration.
 *
 * NOINLINE: migration barrier -- same class of hazard as march_sched_recv /
 * march_sched_recv_until, but the fix has to live HERE, not on
 * march_sched_park_self. Marking park_self itself noinline (an earlier,
 * INSUFFICIENT attempt at this fix, caught by the Task 8 stress loop) only
 * stops the compiler from merging its OWN internal tl_sched read into a
 * caller across inlining -- it does nothing about a read of tl_sched that
 * lives in the CALLER's own loop body, like `self = tl_sched->current`
 * used to, directly inside march_sched_send's retry loop. Nothing IN
 * march_sched_send (or in park_self, seen whole by the optimizer even
 * un-inlined) ever WRITES tl_sched -- that write happens only in
 * sched_loop, on a different OS thread, invisible to this translation
 * unit's dataflow for this function -- so clang -O2 is free to treat
 * tl_sched as loop-invariant for the ENTIRE march_sched_send activation
 * and hoist `self`'s read out of the `for (;;)` loop ENTIRELY, reusing the
 * PRE-migration thread's stale scheduler/proc pointer on every later
 * iteration. Confirmed by a minimal standalone ucontext+pthread reproducer
 * (a _Thread_local read stuck at its first-resolved value across repeated
 * cross-thread swapcontext resumes, while pthread_self() correctly tracked
 * the real thread) and by the Task 8 stress loop still deadlocking with
 * park_self alone marked noinline. The fix that actually works follows the
 * SAME discipline march_sched_recv/recv_until already use for their own
 * loops (march_sched_wait_idle calling march_sched_yield in a loop is the
 * original instance of this exact bug, see march_sched_yield's own
 * noinline comment): put the tl_sched READ inside a dedicated noinline
 * function that the loop calls FRESH every iteration, so every iteration
 * is a real, opaque call boundary the optimizer cannot hoist a TLS read
 * across. */
__attribute__((noinline))
static int mbox_block_register_and_park(march_proc *target) {
    march_proc *self = tl_sched ? tl_sched->current : NULL;
    if (!self) {
        /* Genuine foreign OS thread (evloop etc.) -- tl_sched itself is
         * NULL here, meaning this is not a scheduler thread at all. (The
         * OTHER `self == NULL` case, a scheduler thread with no current
         * green thread, is intercepted by the caller BEFORE it ever
         * calls this function -- see the `tl_sched && !tl_sched->current`
         * check in march_sched_send's MARCH_MBOX_BLOCK case for why that
         * one needs different handling: it cannot safely sleep-poll.)
         * Cannot park a green thread that doesn't exist. Sleep-poll at
         * the scheduler's own idle cadence; safe here because some
         * OTHER, independent OS thread (a real scheduler) can still run
         * sched_loop and drain the mailbox while this one naps. */
        mbox_lock_release(target);
        /* Not while holding the caller's critical section: a foreign thread
         * that stays online for the whole backpressure episode would hold
         * back every grace period.  The caller re-resolves `target` by pid
         * when we return (march_sched_send's BLOCK case). */
        int depth = march_reclaim_suspend();
        struct timespec ts = { 0, 1000000 }; /* 1ms */
        nanosleep(&ts, NULL);
        march_reclaim_resume(depth);
        return MARCH_SEND_OK;   /* caller retries unconditionally */
    }

    /* Dead-during-registration race (lost-wakeup audit): the PROC_DEAD reap
     * branch in sched_loop takes THIS SAME mbox_lock to drain and wake
     * target->mbox_send_waiters once, when target dies. Two cases:
     *
     *  (A) target dies AFTER we register below: reap acquires the lock
     *      after us, finds us already published in the waiter list
     *      (registration happened under the lock, same as mbox_pop's
     *      drain-side wake), and calls march_sched_wake(self) -- the
     *      wake_pending permit makes our imminent park return immediately.
     *      Ordinary case; no special handling needed.
     *
     *  (B) target died and was ALREADY reaped before we even reach this
     *      lock acquire: reap ran once, found an empty (or different)
     *      waiter list, and will never run again for this target
     *      (PROC_DEAD is terminal). If we blindly registered here, we'd
     *      park with no one left to ever wake us -- a genuine lost
     *      wakeup, NOT covered by the wake_pending permit (there is no
     *      wake left to arrive).
     *
     *  The recheck below closes (B): mbox_lock_acquire (by our caller)
     *  uses memory_order_acquire and the reap branch's mbox_lock_release
     *  uses memory_order_release, so if reap's critical section already
     *  ran and released the lock before we acquired it, this acquire
     *  synchronizes-with that release. Transitively, it also observes
     *  target's status=PROC_DEAD store, which happened in program order
     *  on target's own green thread (proc_trampoline) strictly BEFORE the
     *  swap back to the scheduler that triggers the reap -- so by the
     *  time we hold the lock, if reap already ran, we are guaranteed to
     *  see PROC_DEAD here rather than a stale "alive" read. We bail out
     *  instead of registering. */
    if (atomic_load_explicit(&target->status, memory_order_acquire) == PROC_DEAD) {
        mbox_lock_release(target);
        return MARCH_SEND_DEAD;
    }

    /* Register as waiter, release lock, park. */
    self->send_wait_next = target->mbox_send_waiters;
    target->mbox_send_waiters = self;
    atomic_store_explicit(&self->send_wait_linked, 1, memory_order_relaxed);
    mbox_lock_release(target);
    /* The park is a context switch: suspend the caller's critical section
     * around it (march_reclaim_check_switch in park_self would abort
     * otherwise).  While we are parked `target` may die, be reaped, and be
     * freed -- so after the park it is dereferenced only if we are still
     * linked in its waiter list, and the caller re-resolves it by pid before
     * retrying. */
    int depth = march_reclaim_suspend();
    march_sched_park_self();
    march_reclaim_resume(depth);

    /* UNCONDITIONALLY deregister self from target->mbox_send_waiters
     * before returning to the caller's retry, regardless of WHY
     * park_self returned. This is required, not optional cleanup: a
     * parked sender can be woken by a source that has nothing to do
     * with THIS target ever draining -- another sender targeting self
     * directly, a stale march_sched_recv_until timer entry firing late,
     * a supervised actor-death wake -- while self is still genuinely
     * linked in target->mbox_send_waiters (no drain has taken it yet).
     * If the caller's retry loop then re-checks capacity, finds it
     * still full, and calls back in here, this function would
     * re-register self ON TOP of its own still-present entry
     * (self->send_wait_next = target->mbox_send_waiters, which would
     * already equal self, or point through self) -- corrupting the
     * chain into a self-loop or an orphaned tail, deterministically, on
     * the very first spurious wake while still linked. No race is
     * needed to trigger this -- it is a straight-line logic bug in the
     * "just park and retry" shape without this step, caught by the
     * Task 8 code review before it ever needed a stress run to surface.
     *
     * In the common case (a normal drain-triggered wake, or the
     * PROC_DEAD reap branch) self is already gone from the list --
     * mbox_wake_send_waiters_if_low and the reap branch both fully
     * unlink (and NULL the link field of) every waiter they wake,
     * entirely under this same mbox_lock, before ever calling
     * march_sched_wake -- so this call finds nothing and is a no-op.
     * mbox_unlink_send_waiter's own comment has the full argument for
     * why "not found" is always safe to treat as "already handled". */
    /* Only if still linked, and that is also what makes `target` safe to
     * touch here: every unlinker clears send_wait_linked (release) BEFORE the
     * target can be retired (the reap's drain runs before its retire), so
     * reading 1 (acquire) inside a critical section means the target had not
     * been retired when that section began, and cannot be freed before it
     * ends.  Reading 0 means somebody already unlinked us and `target` must
     * not be dereferenced at all.
     *
     * The critical section here is the resumed caller's, and on a scheduler
     * thread it is the implicit one: this green thread was re-dispatched
     * after the park, so its thread announced a quiescent state before
     * resuming us and announces the next one only once we switch out
     * again. */
    if (atomic_load_explicit(&self->send_wait_linked, memory_order_acquire)) {
        mbox_lock_acquire(target);
        mbox_unlink_send_waiter(target, self);
        mbox_lock_release(target);
    }
    return MARCH_SEND_OK;   /* caller retries unconditionally */
}

/* Actor-event tracing (march_trace.h).  The armed word lives here so every
 * build that has a scheduler has it; the hooks are strong in march_trace.c and
 * these weak no-ops stand in where that file is not linked. */
march_armed_line g_introspect_armed_line __attribute__((aligned(128)));
__attribute__((weak)) void march_trace_ev_sent(march_proc *sender, march_proc *target, void *msg) {
    (void)sender; (void)target; (void)msg;
}
__attribute__((weak)) void march_trace_ev_received(march_proc *self, void *msg) {
    (void)self; (void)msg;
}
__attribute__((weak)) void march_trace_ev_dropped(march_proc *sender, march_proc *target,
                                                  int64_t target_pid, void *msg, int reason) {
    (void)sender; (void)target; (void)target_pid; (void)msg; (void)reason;
}
__attribute__((weak)) void march_trace_ev_spawned(march_proc *parent, int64_t parent_pid,
                                                  int64_t child_pid) {
    (void)parent; (void)parent_pid; (void)child_pid;
}
__attribute__((weak)) void march_trace_ev_exited(march_proc *gt, int64_t pid, int reason) {
    (void)gt; (void)pid; (void)reason;
}

int march_sched_send(march_proc *target, void *msg) {
    /* Allocate the mailbox node ONCE before the retry loop and lock
     * acquisition, off the spinlock hot path. The node is freed on every
     * path that does not enqueue it (top-of-function DEAD return, DROP_NEW,
     * and BLOCK's dead-during-registration recheck); reused on BLOCK's
     * park-retry loop. */
    march_mbox_node *node = mbox_node_new(msg);
    /* DROP_OLD's evicted message: unlinked under the lock (mbox_pop already
     * detaches its node), but disposed AFTER mbox_lock_release below -- see
     * the re-entrancy contract on march_sched_set_msg_dtor. Declared here,
     * outside the loop, because the evicting iteration falls through to the
     * shared push/release/wake epilogue rather than looping again. */
    void *evicted_old = NULL;

    /* Loop instead of the brief's literal `return march_sched_send(...)`
     * recursive retry: BLOCK's park/wake cycle can repeat an unbounded
     * number of times under sustained backpressure (or a spurious wake --
     * see the loop-tolerance note on the MARCH_MBOX_BLOCK case below), and
     * while every retry site here IS a tail call, C gives no TCO guarantee.
     * A green thread's initial stack is only MARCH_STACK_INITIAL (4 KiB);
     * an unbounded recursion depth on a pathological sender herd risks
     * exhausting it. `continue` re-enters this loop at the top instead,
     * for both the green-thread (parked) and foreign-thread (sleep-polled)
     * BLOCK paths. Deviation from the brief's literal snippet; behavior is
     * identical. */
    /* The identity a BLOCK wait re-resolves by: the wait suspends the
     * caller's critical section, so `target` may be freed across it. */
    const int64_t target_pid = target ? target->pid : -1;
    /* The sending proc, for its msgs_out counter: read ONCE, here, before any
     * BLOCK park.  The proc pointer stays valid across the park (it is the
     * caller's own); only tl_sched may change.  NULL off a green thread. */
    march_proc *const sender = tl_sched ? tl_sched->current : NULL;
    /* Actor-event tracing: the one cost of the feature on this path while no
     * session records actor events is this relaxed load and never-taken
     * branch.  Sent is recorded before the enqueue, while the message is
     * still this thread's alone (its tag is read here, never after the push:
     * the receiver may have consumed it by then); a refusal below follows as
     * a Dropped event. */
    if (__builtin_expect(atomic_load_explicit(&g_introspect_armed,
                                              memory_order_relaxed) != 0, 0))
        march_trace_ev_sent(sender, target, msg);
    for (;;) {
        if (!target || atomic_load_explicit(&target->status, memory_order_acquire) == PROC_DEAD) {
            free(node);
            return MARCH_SEND_DEAD;
        }
        mbox_lock_acquire(target);
        if (target->mbox_limit > 0
                && mbox_user_msgs(target) >= target->mbox_limit) {
            switch (target->mbox_policy) {
            case MARCH_MBOX_DROP_NEW:
                mbox_lock_release(target);
                if (__builtin_expect(atomic_load_explicit(&g_introspect_armed,
                                                          memory_order_relaxed) != 0, 0))
                    march_trace_ev_dropped(sender, target, -2, msg, 2 /* full */);
                march_stat_bump(MARCH_STAT_MSGS_DROPPED);
                march_mbox_dispose(msg);          /* disposed via the registered dtor (see march_sched_set_msg_dtor's contract) */
                free(node);
                return MARCH_SEND_DROPPED;
            case MARCH_MBOX_DROP_OLD: {
                evicted_old = mbox_pop_user(target); /* evict oldest user message */
                march_stat_bump(MARCH_STAT_MSGS_DROPPED);
                /* `old` is fully unlinked by mbox_pop, so holding it outside
                 * the lock is safe -- but it MUST be disposed outside the
                 * lock, not here: march_mbox_dispose can re-enter this
                 * module (see the re-entrancy contract on
                 * march_sched_set_msg_dtor). Dispose after
                 * mbox_lock_release below, once mbox_push_node/wake have
                 * run. */
                break;
            }
            case MARCH_MBOX_BLOCK: {
                /* Scheduler-thread self-deadlock guard: `tl_sched != NULL
                 * && tl_sched->current == NULL` means we are running ON a
                 * scheduler's own OS thread's C stack, but NOT inside any
                 * dispatched green thread -- e.g. march_signal_drain,
                 * called from sched_loop's own control-plane code between
                 * (or before) dispatching green threads, or any future
                 * code that calls march_sched_send directly from that
                 * context. This is a DIFFERENT case from a genuine
                 * foreign OS thread (evloop etc., where tl_sched itself
                 * is NULL) -- mbox_block_register_and_park's `!self`
                 * branch already handles that one correctly with a
                 * sleep-poll, because some OTHER, independent OS thread
                 * (a real scheduler) can still run sched_loop and drain
                 * the mailbox while a foreign thread naps.
                 *
                 * Here, THIS scheduler thread is the one that would need
                 * to run sched_loop's dispatch loop to ever schedule the
                 * receiver and drain this mailbox -- and it can't do that
                 * while parked in nanosleep (or, for a genuine green
                 * thread, in swapcontext) instead of returning to
                 * sched_loop. At MARCH_NUM_SCHEDULERS=1 there is no other
                 * thread at all: sleep-polling here is not a slow path,
                 * it is a PERMANENT, unrecoverable self-deadlock. Even at
                 * N>1 it wastes a whole scheduler thread indefinitely for
                 * no reason -- draining still requires the RECEIVER to be
                 * dispatched, which polling this thread doesn't help.
                 *
                 * Fix: bypass the capacity check entirely and fall
                 * through to the ordinary mbox_push below, exactly like
                 * MARCH_MBOX_DROP_OLD's `break` does after its eviction
                 * (mbox_lock is still held at this point; the shared
                 * epilogue pushes and releases it). This is a rare
                 * control-plane send (a signal-watcher closure delivering
                 * to a BLOCK-limited mailbox), so a bounded one-off
                 * overshoot past `limit` is an acceptable price for
                 * keeping BLOCK's actual promise: the sender can rely on
                 * delivery. Silently dropping instead (DROP_NEW's
                 * behavior) would violate that promise for a policy whose
                 * entire point is "never drop, only wait" -- worse than a
                 * depth spike this thread cannot cause again until it is
                 * next dispatched to run more control-plane code. */
                if (on_sched_control_plane()) {
                    break;
                }

                /* Registration, the dead-during-registration race, the
                 * park, and self-deregistration on return all live in a
                 * dedicated NOINLINE helper -- see
                 * mbox_block_register_and_park's own comment for why that
                 * split is load-bearing (not just style): the tl_sched
                 * read has to happen inside a function this loop calls
                 * fresh every iteration, or the optimizer can hoist it
                 * out of the loop entirely across the swapcontext
                 * migration. mbox_lock is ALWAYS released by the callee
                 * before it returns, on every path. */
                int r = mbox_block_register_and_park(target);
                if (r == MARCH_SEND_DEAD) {
                    free(node);
                    return MARCH_SEND_DEAD;
                }
                /* We waited outside any critical section: the old pointer is
                 * stale.  Back inside one now; a reaped target resolves to
                 * NULL and the top of the loop reports it DEAD. */
                target = march_sched_find(target_pid);
                continue;   /* retry from the top */
            }
            default: break;
            }
        }
        /* Reap-vs-push recheck, taken immediately before the push below,
         * under the SAME mbox_lock the PROC_DEAD reap branch holds for its
         * entire drain: the top-of-loop DEAD check above only rules out a
         * target that was ALREADY dead when this iteration started -- a
         * concurrent reap can still transition target to PROC_DEAD and run
         * its one-time drain in the window between that check and this
         * lock acquire. The reap drains the mailbox exactly once; a push
         * that lands after that drain would never be popped and would leak
         * the payload forever. Because status=PROC_DEAD is a release store
         * made (by the same OS thread, in program order) before the reap's
         * drain critical section, and that critical section's unlock is a
         * release that synchronizes-with this acquire, any push that loses
         * the race to acquire this lock after the drain is guaranteed to
         * observe PROC_DEAD here -- so this recheck and the top-of-loop
         * check together cover every interleaving; there is no remaining
         * window. */
        if (atomic_load_explicit(&target->status, memory_order_acquire) == PROC_DEAD) {
            mbox_lock_release(target);
            free(node);
            /* DROP_OLD may have already evicted a message on THIS iteration
             * before we discovered target died -- that eviction is real and
             * unrelated to the recheck outcome, so it still must be
             * disposed (same "after unlock" rule as the ordinary success
             * path below). msg itself is NOT disposed here: MARCH_SEND_DEAD
             * means "did not enqueue", and per march_sched_send's contract
             * the caller disposes msg on that return, same as the
             * top-of-loop DEAD return above. */
            if (evicted_old) {
                if (__builtin_expect(atomic_load_explicit(&g_introspect_armed,
                                                          memory_order_relaxed) != 0, 0))
                    march_trace_ev_dropped(sender, target, -2, evicted_old, 3 /* evicted */);
                march_mbox_dispose(evicted_old);
            }
            return MARCH_SEND_DEAD;
        }
        mbox_push_node(target, node, 0);
        march_proc_status st = atomic_load_explicit(&target->status, memory_order_acquire);
        mbox_lock_release(target);
        if (st == PROC_WAITING || st == PROC_PARKED) {
            march_sched_wake(target);
        }
        /* DROP_OLD's evicted message (if any): disposed here, after the
         * lock is released and the wake has fired, per the re-entrancy
         * contract on march_sched_set_msg_dtor. */
        if (evicted_old) {
            if (__builtin_expect(atomic_load_explicit(&g_introspect_armed,
                                                      memory_order_relaxed) != 0, 0))
                march_trace_ev_dropped(sender, target, -2, evicted_old, 3 /* evicted */);
            march_mbox_dispose(evicted_old);
        }
        if (sender) march_proc_bump(sender->msgs_out);
        return MARCH_SEND_OK;
    }
}

/* Push [msg] onto [target]'s USER queue without consulting its mailbox
 * limit: the Actor.inspect_state request (observe plan R4).  FIFO with user
 * messages, so it is answered from a state no earlier than every message
 * sent before it; but a DROP_NEW mailbox must not drop it, and a BLOCK one
 * must not park the inspector.  (A later DROP_OLD send can still evict it,
 * like any queued message; the inspector then times out.)  Not counted in
 * the sender's msgs_out: it is not a message the program sent. */
int march_sched_send_unlimited(march_proc *target, void *msg) {
    march_mbox_node *node = mbox_node_new(msg);
    if (!target
            || atomic_load_explicit(&target->status,
                                    memory_order_acquire) == PROC_DEAD) {
        free(node);
        return MARCH_SEND_DEAD;
    }
    mbox_lock_acquire(target);
    if (atomic_load_explicit(&target->status,
                             memory_order_acquire) == PROC_DEAD) {
        mbox_lock_release(target);
        free(node);
        return MARCH_SEND_DEAD;
    }
    mbox_push_node(target, node, 0);
    march_proc_status st = atomic_load_explicit(&target->status,
                                                memory_order_acquire);
    mbox_lock_release(target);
    if (st == PROC_WAITING || st == PROC_PARKED) march_sched_wake(target);
    return MARCH_SEND_OK;
}

int march_sched_send_control(march_proc *target, void *msg) {
    march_mbox_node *node = mbox_node_new(msg);
    if (!target
            || atomic_load_explicit(&target->status,
                                    memory_order_acquire) == PROC_DEAD) {
        free(node);
        return MARCH_SEND_DEAD;
    }

    mbox_lock_acquire(target);
    if (atomic_load_explicit(&target->status,
                             memory_order_acquire) == PROC_DEAD) {
        mbox_lock_release(target);
        free(node);
        return MARCH_SEND_DEAD;
    }

    /* Separate FIFO: user DROP_NEW/DROP_OLD/BLOCK policy never sees this
     * node, and later DROP_OLD sends can evict only user-mailbox nodes. */
    mbox_push_node(target, node, 1);
    march_proc_status st = atomic_load_explicit(&target->status,
                                                memory_order_acquire);
    int wait_mode = atomic_load_explicit(&target->mbox_wait_mode,
                                         memory_order_relaxed);
    mbox_lock_release(target);

    /* An actor dispatch loop waits for USER traffic only. Leave it parked so
     * the control value remains queued for a future explicit receive(). Any
     * general receive (or non-mailbox park) must be woken immediately. */
    if ((st == PROC_WAITING || st == PROC_PARKED) && wait_mode != 2)
        march_sched_wake(target);
    return MARCH_SEND_OK;
}

static void mbox_recv_park_once(march_proc *p);   /* defined below */

int march_sched_send_marker(march_proc *target, void *msg, uint32_t epoch) {
    march_mbox_node *node = mbox_node_new(msg);
    node->epoch = epoch;
    node->marker = 1;
    if (!target
            || atomic_load_explicit(&target->status,
                                    memory_order_acquire) == PROC_DEAD) {
        free(node);
        return MARCH_SEND_DEAD;
    }
    mbox_lock_acquire(target);
    /* The reap-vs-push recheck, as in march_sched_send. */
    if (atomic_load_explicit(&target->status,
                             memory_order_acquire) == PROC_DEAD) {
        mbox_lock_release(target);
        free(node);
        return MARCH_SEND_DEAD;
    }
    /* No overflow policy: a marker is never dropped, evicted, or made to
     * wait (the activation that sends it must not block on a full
     * mailbox), and it does not count against mbox_limit. */
    mbox_push_node(target, node, 0);
    atomic_fetch_add_explicit(&target->mbox_markers, 1, memory_order_relaxed);
    march_proc_status st = atomic_load_explicit(&target->status,
                                                memory_order_acquire);
    int wait_mode = atomic_load_explicit(&target->mbox_wait_mode,
                                         memory_order_relaxed);
    mbox_lock_release(target);
    /* Only the actor loop (wait mode 2) consumes markers; a nested receive
     * would wake, see nothing it can take, and park again. */
    if ((st == PROC_WAITING || st == PROC_PARKED) && wait_mode == 2)
        march_sched_wake(target);
    return MARCH_SEND_OK;
}

/* The actor loop's receive: march_sched_recv_mode(user_only) semantics, but
 * the head node is taken even when it is a marker. */
__attribute__((noinline))
void *march_sched_recv_actor(uint32_t *epoch_out, int *marker_out) {
    return march_sched_recv_actor_ex(epoch_out, marker_out, NULL, NULL);
}

void *march_sched_recv_actor_ex(uint32_t *epoch_out, int *marker_out,
                                int64_t *conn_out, int64_t *seq_out) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p) return MARCH_RECV_NO_MSG;
    for (;;) {
        mbox_lock_acquire(p);
        if (p->mailbox != NULL) {
            march_mbox_node *node = mbox_unlink(p, &p->mailbox, &p->mbox_tail,
                                                NULL, p->mailbox, 0);
            if (!node->marker) march_proc_bump(p->msgs_in);
            mbox_wake_send_waiters_if_low(p);
            atomic_store_explicit(&p->mbox_wait_mode, 0, memory_order_relaxed);
            mbox_lock_release(p);
            if (epoch_out) *epoch_out = node->epoch;
            if (marker_out) *marker_out = node->marker;
            if (conn_out) *conn_out = node->origin_conn;
            if (seq_out) *seq_out = node->origin_seq;
            void *msg = node->msg;
            free(node);
            return msg;
        }
        if (atomic_load_explicit(&p->stop_requested, memory_order_acquire)
                || atomic_load_explicit(&p->status, memory_order_acquire) == PROC_DEAD) {
            atomic_store_explicit(&p->mbox_wait_mode, 0, memory_order_relaxed);
            mbox_lock_release(p);
            return MARCH_RECV_NO_MSG;
        }
        atomic_store_explicit(&p->mbox_wait_mode, 2, memory_order_relaxed);
        atomic_store_explicit(&p->status, PROC_PARKED, memory_order_release);
        mbox_lock_release(p);
        mbox_recv_park_once(p);
        atomic_store_explicit(&p->mbox_wait_mode, 0, memory_order_relaxed);
    }
}

int march_sched_take_markers(uint32_t upto, void **msgs, uint32_t *epochs,
                             int max) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p || max <= 0) return 0;
    int n = 0;
    mbox_lock_acquire(p);
    march_mbox_node *prev = NULL, *node = p->mailbox;
    while (node && atomic_load_explicit(&p->mbox_markers, memory_order_relaxed)
                && n < max) {
        march_mbox_node *next = node->next;
        if (node->marker && node->epoch <= upto) {
            mbox_unlink(p, &p->mailbox, &p->mbox_tail, prev, node, 0);
            msgs[n] = node->msg;
            epochs[n] = node->epoch;
            n++;
            free(node);
        } else {
            prev = node;
        }
        node = next;
    }
    mbox_lock_release(p);
    return n;
}

/* A task whose cancellation was requested (march_sched_stop_epoch) unwinds
 * here to its trampoline's landing (march_proc.task_jmp), which completes
 * its Task as cancelled.  Called only where no runtime state is held on the
 * task's behalf: a compiled yield point, a sleep, a stopped receive.  A
 * task parked in an fd wait, a task_await or an Actor.call is cancelled at
 * its first cancellation point after that wait ends.
 *
 * noinline: this reads tl_sched and is called on BOTH sides of a migrating
 * switch (march_yield_from_compiled, march_sleep_ms's loop).  Inlined, the
 * optimizer hoists the TLS read across the switch, so the post-switch call
 * sees the OLD OS thread's scheduler and longjmps into another proc's
 * trampoline frame (same bug and same signature as the march_sched_yield
 * note above: pc inside g_scheds, current == NULL on a proc stack; ~5-12%
 * of test_hard_deadline_cancels_tasks runs at 14 schedulers, 0 at one). */
__attribute__((noinline))
void march_sched_cancel_point(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (p && p->task_jmp
            && atomic_load_explicit(&p->cancel_requested, memory_order_acquire))
        _longjmp(*p->task_jmp, 1);
}

int64_t march_sched_stop_epoch(uint32_t upto) {
    int64_t n = 0;
    march_reclaim_enter();
    pthread_mutex_lock(&g_registry_mu);
    march_registry *r = atomic_load_explicit(&g_registry, memory_order_relaxed);
    for (int64_t i = 0; r && i < r->nchunks * MARCH_REG_CHUNK; i++) {
        march_reg_chunk *c = registry_chunk(r, i, memory_order_relaxed);
        if (!c) { i |= MARCH_REG_MASK; continue; }   /* skip the whole chunk */
        march_proc *p = atomic_load_explicit(&c->slots[i & MARCH_REG_MASK],
                                             memory_order_acquire);
        if (!p || p->actor) continue;
        uint32_t ce = atomic_load_explicit(&p->code_epoch, memory_order_relaxed);
        if (!ce || ce > upto) continue;
        if (atomic_load_explicit(&p->status, memory_order_acquire) == PROC_DEAD)
            continue;
        /* A real cancel (follow-up 4): the stop ends a blocking receive, and
         * cancel_requested unwinds a task at its next cancellation point. */
        atomic_store_explicit(&p->cancel_requested, 1, memory_order_release);
        march_sched_request_stop(p);
        n++;
    }
    pthread_mutex_unlock(&g_registry_mu);
    march_reclaim_exit();
    /* Make every running green thread reach a compiled yield point now, so a
     * task computing without yielding meets its cancellation promptly. */
    if (n > 0) MARCH_PREEMPT_REQUEST_SET(1);
    return n;
}

uint32_t march_sched_last_recv_epoch(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    return p ? p->last_recv_epoch : 0;
}

int64_t march_sched_mbox_count(march_proc *p) {
    if (!p) return 0;
    return atomic_load_explicit(&p->mbox_count, memory_order_relaxed);
}

int64_t march_sched_held_count(march_proc *p) {
    if (!p) return 0;
    return atomic_load_explicit(&p->held, memory_order_relaxed);
}

/* One park + resume for march_sched_recv_mode's loop, in its OWN NOINLINE
 * function so the `tl_sched` read happens FRESH on every iteration.
 *
 * This split is load-bearing, not style -- exactly the same hazard (and the
 * same remedy) as mbox_block_register_and_park, whose comment spells it out:
 * a proc that parks here is resumed by whichever scheduler wins the wake, so
 * it can come back on a DIFFERENT OS thread than the one it parked from.
 * `tl_sched` is _Thread_local. With the swapcontext written inline in the
 * caller's loop, the optimizer is free to load tl_sched once and reuse that
 * register on later iterations (noinline on the caller only stops ITS callers
 * from hoisting, not the caller's own loop-invariant code motion) -- so after
 * a migration, iteration 2 would swapcontext into a STALE scheduler's
 * sched_ctx. The real scheduler then never runs the PROC_PARKED -> PROC_WAITING
 * transition for this proc (nor the wake handoff that follows it), and the
 * program deadlocks with a message sitting undelivered in the mailbox.
 * (Observed exactly that way while fixing the spurious-death bug: sink stuck
 * at status=PROC_PARKED, mbox_count=1, all scheduler threads idle.)
 *
 * Caching `p` across iterations IS fine: the proc object is the same one
 * regardless of which OS thread resumes it. Only the per-thread scheduler
 * pointer must be re-read. */
__attribute__((noinline))
static void mbox_recv_park_once(march_proc *p) {
    march_scheduler *s = tl_sched;
    march_reclaim_check_switch("march_sched_recv");
    MARCH_ASAN_SWITCH_TO_SCHED(p);
    MARCH_TSAN_SWITCH_TO_SCHED(s);
    march_ctx_swap(p->ctx, &s->sched_ctx);
    MARCH_ASAN_SWITCH_DONE(p);
}

/* NOINLINE: migration barrier, same rationale as march_sched_yield — a proc
 * that parks here can be woken and re-dispatched on a different OS thread.
 * The body reads tl_sched only BEFORE the swapcontext (safe); noinline
 * guarantees no future same-TU caller can hoist those TLS reads across the
 * switch. */
__attribute__((noinline))
static void *march_sched_recv_mode(int user_only, uint64_t *seq_out) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p) return MARCH_RECV_NO_MSG;

    /* Check the mailbox under lock, then park if truly empty. There used to
     * be an unlocked "fast path" here (`if (p->mailbox) return mbox_pop(p);`)
     * that bypassed the mbox_lock spinlock entirely. mbox_push (called by
     * senders, under the lock) and mbox_pop both read AND WRITE the shared
     * mailbox/mbox_tail/mbox_count linked-list state — the unlocked fast
     * path let a sender's locked mbox_push race against this receiver's
     * unlocked mbox_pop, corrupting the list (confirmed via
     * ThreadSanitizer: this was a genuine data race, not a benign one — it
     * caused intermittent heap corruption and crashes at unrelated,
     * seemingly-random locations under load). The lock is cheap when
     * uncontended (the common case), so always taking it here is the
     * correct, minimal fix. */
    /* Park in a LOOP, re-checking the mailbox on every wake.
     *
     * A wake is NOT proof that a message is waiting for us. march_sched_send
     * pushes under mbox_lock, then wakes AFTER releasing it, so two senders
     * racing one receiver routinely produce two wakes for what the receiver
     * drains as a single batch: sender A's wake resumes us, we pop A's and
     * B's messages and run the handlers, we come back here and re-park —
     * and only THEN does sender B's already-issued wake land, resuming us
     * with a legitimately empty mailbox. Nothing is wrong; we simply have
     * nothing to do and must park again.
     *
     * This function used to return MARCH_RECV_NO_MSG for that case, which
     * actor_green_thread reads as "I was killed": it broke its dispatch loop
     * and called do_actor_death on an actor whose $alive word was still 1.
     * The visible symptom was a later Actor.call on that pid failing with
     * "actor not alive" (bench/actors/fanin_flood.march, ~4% of runs, only
     * with >1 scheduler thread and only under a bounded MARCH_MBOX_BLOCK
     * mailbox — the wake-all in mbox_wake_send_waiters_if_low releases a
     * herd of blocked senders at once, which is what makes the window
     * reachable so often). march_actor_call's TIMED path already looped for
     * exactly this reason ("Woken with an empty mailbox but time remains");
     * the untimed path is now consistent with it.
     *
     * MARCH_RECV_NO_MSG is therefore reserved for a real stop request —
     * see march_proc.stop_requested and march_sched_request_stop. Both
     * callers that must be able to end a blocking receive without a message
     * (the shutdown endgame in wake_idle_daemons, and actor death in
     * do_actor_death) go through that flag.
     *
     * No lost wakeup is introduced by looping: the emptiness check and the
     * PROC_PARKED store below both happen under mbox_lock, which senders
     * also hold across push-then-read-status, so the two critical sections
     * are serialized. Either the sender pushes first (we see a non-empty
     * mailbox and never park) or we publish PROC_PARKED first (the sender
     * reads it and wakes us). */
    for (;;) {
        mbox_lock_acquire(p);
        if (mbox_recv_ready(p, user_only)) {
            void *msg = mbox_pop_for_recv(p, user_only, seq_out);
            mbox_wake_send_waiters_if_low(p);
            atomic_store_explicit(&p->mbox_wait_mode, 0, memory_order_relaxed);
            mbox_lock_release(p);
            return msg;
        }
        /* Checked under the same lock as the emptiness test, and re-checked
         * on every iteration: a stop can be requested while we are parked. */
        if (atomic_load_explicit(&p->stop_requested, memory_order_acquire)
                || atomic_load_explicit(&p->status, memory_order_acquire) == PROC_DEAD) {
            atomic_store_explicit(&p->mbox_wait_mode, 0, memory_order_relaxed);
            mbox_lock_release(p);
            return MARCH_RECV_NO_MSG;
        }
        /* PROC_PARKED: we're about to call swapcontext but haven't yet saved our
         * context.  A waker that sees PROC_PARKED must not push us to a run
         * queue -- two schedulers would resume the same process at once.  It
         * leaves its wake permit instead, and our scheduler enqueues us after
         * its PARKED -> WAITING store (see sched_loop). */
        atomic_store_explicit(&p->mbox_wait_mode, user_only ? 2 : 1,
                              memory_order_relaxed);
        atomic_store_explicit(&p->status, PROC_PARKED, memory_order_release);
        mbox_lock_release(p);

        mbox_recv_park_once(p);
        /* Context is now saved.  The scheduler (sched_loop) transitions us from
         * PROC_PARKED to PROC_WAITING immediately after swapcontext returns on
         * its side, making it safe for a waker to push us to a deque. */
        atomic_store_explicit(&p->mbox_wait_mode, 0, memory_order_relaxed);
    }
}

__attribute__((noinline))
void *march_sched_recv(void) {
    return march_sched_recv_mode(0, NULL);
}

__attribute__((noinline))
void *march_sched_recv_user(void) {
    return march_sched_recv_mode(1, NULL);
}

void *march_sched_try_recv(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p) return NULL;
    mbox_lock_acquire(p);
    void *msg = NULL;
    if (mbox_recv_ready(p, 0)) {
        msg = mbox_pop_any(p);
        mbox_wake_send_waiters_if_low(p);
    }
    mbox_lock_release(p);
    return msg;
}

int march_sched_try_recv2(void **out) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p) return 0;
    mbox_lock_acquire(p);
    if (!mbox_recv_ready(p, 0)) { /* node existence, not msg value */
        mbox_lock_release(p);
        return 0;
    }
    *out = mbox_pop_any(p);
    mbox_wake_send_waiters_if_low(p);
    mbox_lock_release(p);
    return 1;
}

void march_sched_wake(march_proc *target) {
    if (!target) return;

    /* Deposit a wake permit BEFORE looking at `status`, so a target that is
     * still PROC_RUNNING (it has passed its own last condition-recheck but
     * has not reached its PROC_PARKED store yet) consumes the permit in
     * march_sched_park_self instead of parking.  seq_cst on this store and
     * the status load below, pairing with park_self's seq_cst exchange and
     * PROC_PARKED store: a Dekker-style store-then-load on two locations,
     * exactly like the task_wait_done pair — release/acquire is not enough
     * (see the store-buffering comment there). */
    atomic_store_explicit(&target->wake_pending, 1, memory_order_seq_cst);

    /* A PROC_PARKED process's context has not been saved by swapcontext
     * yet, so it must not be pushed to a run queue (two schedulers would
     * resume it at once).  Its own scheduler finishes the park and, seeing
     * the permit, enqueues it -- this waker does not wait for that. */
    march_proc_status cur =
        atomic_load_explicit(&target->status, memory_order_seq_cst);
    /* Not WAITING: nothing to enqueue.  The permit above covers RUNNING (the
     * target's park consumes it instead of parking) and PARKED (the
     * target's scheduler picks it up right after its PARKED -> WAITING store
     * in sched_loop and enqueues the target itself).  A waker used to spin
     * here until WAITING, falling back to 1 ms sleeps -- see sched_loop's
     * PROC_PARKED branch for why that was the dominant cost of a ping-pong
     * across schedulers. */
    if (cur != PROC_WAITING) return;

    /* Use CAS to atomically transition WAITING→RUNNABLE so that concurrent
     * senders cannot both succeed and enqueue the process twice.  Exactly one
     * waker wins; only the winner enqueues (single-membership invariant). */
    march_proc_status expected = PROC_WAITING;
    if (!atomic_compare_exchange_strong_explicit(
            &target->status, &expected, PROC_RUNNABLE,
            memory_order_acq_rel, memory_order_acquire))
        return; /* Not WAITING (already woken by another sender). */

    /* We won the race and are about to enqueue the target, so the permit
     * deposited above has been redeemed — clear it, otherwise it would linger
     * and spuriously cancel the target's NEXT park.  A permit deposited by
     * another waker between the CAS and this clear can be erased, but that
     * waker's own CAS necessarily failed (status is already RUNNABLE) and the
     * target is being enqueued regardless: it will run and re-evaluate its
     * wait condition, which is all that waker wanted.  Skipping a park is
     * always safe (every park site loops and rechecks); missing a wake is
     * not. */
    atomic_store_explicit(&target->wake_pending, 0, memory_order_relaxed);

    /* Enqueue to the GLOBAL run queue, never a deque.  Wake may execute on
     * any thread (another scheduler, or a non-scheduler thread such as a
     * network I/O thread); a Chase-Lev deque only tolerates push/pop from
     * its single owner thread.  The old `march_deque_push(&g_scheds[0]...)`
     * branch here was a cross-thread push that could corrupt scheduler 0's
     * `bottom` against its concurrent pop, handing the same proc to both a
     * pop and a steal — the confirmed double-dispatch stack corruption.
     * Even when the waker IS a scheduler thread we route through the global
     * runq ("wake always global"): it keeps the rule single-cased, and every
     * scheduler checks the global queue each dispatch iteration.
     *
     * The one exception is a pinned proc, which must not be picked up by a
     * worker: it goes to the scheduler-0-only pin queue, which scheduler 0
     * checks right after the global runq on every iteration.  A hosted proc
     * goes to its host's queue (proc_enqueue_woken).
     *
     * Except: a wake made by a green thread on a scheduler goes to that
     * scheduler's run-next slot, which only that thread writes (an atomic
     * exchange, not a deque push; see runnext_put). */
    if (runnext_put(target)) return;
    proc_enqueue_woken(target);
}

/* Park the calling green thread until woken.  See the header doc comment
 * for the contract; this mirrors march_sched_recv's park sequence (status
 * PARKED, swapcontext to the owning scheduler) minus the mailbox lock,
 * which recv needs and this generic version does not.
 *
 * NOINLINE, for consistency with every other swapcontext-capable primitive
 * in this file (march_sched_recv, march_sched_recv_until, march_yield) --
 * but note this alone is NOT what fixes Task 8's migration hazard.
 * march_sched_park_self's OWN body only reads tl_sched ONCE, before its
 * swapcontext call, exactly like its siblings; that read was never the
 * problem. The problem (see mbox_block_register_and_park's comment for the
 * full story, including how this was diagnosed) was a tl_sched read living
 * in a CALLER's own loop body, re-executed after calling this function --
 * marking THIS function noinline does nothing about that, since the read
 * that gets hoisted isn't inside here. This attribute is added because
 * march_sched_park_self was the one swapcontext-capable park primitive in
 * this file not already marked noinline (its only pre-Task-8 caller,
 * march_sched_park_self_until, never re-reads tl_sched after calling it,
 * so the gap was latent and harmless there), and there is no reason to
 * leave it as the odd one out now that a second caller exists. */
__attribute__((noinline))
void march_sched_park_self(void) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p) return; /* not running inside the scheduler: nothing to park */

    /* Consume a wake permit instead of parking, if one was deposited while
     * we were still RUNNING (see march_sched_wake and the wake_pending
     * comment in march_scheduler.h).  Returning here is a "spurious wake"
     * from the caller's point of view, which every park site tolerates by
     * looping and re-checking its condition.  This first check is an
     * optimization only; the one that closes the race is the second check
     * below, after the PROC_PARKED store. */
    if (atomic_exchange_explicit(&p->wake_pending, 0, memory_order_seq_cst))
        return;

    /* PROC_PARKED: about to swapcontext but haven't yet saved our context.
     * A waker that sees PROC_PARKED leaves its permit and returns; sched_loop
     * picks the permit up after its PARKED -> WAITING store (context saved)
     * and re-enqueues us then. */
    atomic_store_explicit(&p->status, PROC_PARKED, memory_order_seq_cst);

    /* Re-check the permit AFTER publishing PROC_PARKED — the half that makes
     * the handshake airtight.  A waker landing between the exchange above
     * and the PROC_PARKED store still reads `status` as PROC_RUNNING and
     * early-returns, but its permit deposit (seq_cst store before its
     * seq_cst status load) and our PROC_PARKED store (seq_cst before this
     * seq_cst exchange) interlock like any Dekker pair: either it sees our
     * PARKED store and leaves the permit for sched_loop, or we see its permit
     * here and un-park.  Un-parking means restoring PROC_RUNNING, which is
     * race-free: only sched_loop moves PARKED -> WAITING, and only after
     * swapcontext returns control to it, which has not happened; and since
     * the permit is consumed here, sched_loop's handoff (which only runs
     * after a real swap) has nothing to pick up. */
    if (atomic_exchange_explicit(&p->wake_pending, 0, memory_order_seq_cst)) {
        atomic_store_explicit(&p->status, PROC_RUNNING, memory_order_seq_cst);
        return;
    }

    march_reclaim_check_switch("march_sched_park_self");
    MARCH_ASAN_SWITCH_TO_SCHED(p);
    MARCH_TSAN_SWITCH_TO_SCHED(tl_sched);
    march_ctx_swap(p->ctx, &tl_sched->sched_ctx);
    MARCH_ASAN_SWITCH_DONE(p);
    /* Resumed: some waker called march_sched_wake(p), which CAS'd us
     * WAITING->RUNNABLE; sched_loop's dispatch CAS'd RUNNABLE->RUNNING
     * before swapping back into our context.  Status is now RUNNING. */
}

/* ── Timers: binary min-heap of (deadline, pid) ──────────────────────── */
/* No cancellation by design: a stale fire is a spurious wake, which every
 * park site already tolerates by looping.  Because an entry outlives its
 * proc, it names the proc by pid, resolved at use (see march_timer_ent).
 * State (g_timer_mu/g_timer_heap/g_timer_len/g_timer_cap) is forward-declared
 * near the other global state, above, so march_sched_init can reset it. */

int64_t march_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Shared push: grow-if-full + sift-up, on an already-constructed entry.
 * timer_heap_push (WAKE) and timer_heap_push_send (SEND) below are thin
 * wrappers that build the entry and call this. */
/* Restore the heap property over g_timer_heap[0..g_timer_len), bottom-up.
 * Caller holds g_timer_mu. */
static void timer_heap_rebuild(void) {
    for (int start = g_timer_len / 2 - 1; start >= 0; start--) {
        int i = start;
        for (;;) {
            int l = 2*i+1, r = 2*i+2, m = i;
            if (l < g_timer_len && g_timer_heap[l].deadline_ms < g_timer_heap[m].deadline_ms) m = l;
            if (r < g_timer_len && g_timer_heap[r].deadline_ms < g_timer_heap[m].deadline_ms) m = r;
            if (m == i) break;
            march_timer_ent t = g_timer_heap[m];
            g_timer_heap[m] = g_timer_heap[i];
            g_timer_heap[i] = t;
            i = m;
        }
    }
}

/* Drop the WAKE entries that can no longer wake anyone: their proc is gone
 * or has parked or woken since (park_gen moved on) -- the same test
 * timer_service applies when it pops one.  SEND entries are kept: each owns
 * a message that only timer_service may deliver or dispose of.
 *
 * The heap has no cancellation, so a timed park that wakes early leaves its
 * entry behind until the deadline.  Once every HTTP handler became a green
 * thread (2026-12), each request's timed waits (a pool checkout, a socket
 * read) left one: the heap held request rate x timeout entries -- 524,288
 * (24 MB) after 20 s of a 13k req/s DB route -- and every push and pop paid
 * O(log n) for them under this one mutex.  Sweeping when the heap is full,
 * instead of growing it, bounds it by the timed waits actually pending.
 * Caller holds g_timer_mu; resolving pids needs a reclaim critical section
 * (march_sched_find), the same nesting timer_service uses. */
static void timer_heap_sweep_stale(void) {
    int kept = 0;
    march_reclaim_enter();
    for (int i = 0; i < g_timer_len; i++) {
        march_timer_ent *e = &g_timer_heap[i];
        if (e->kind == MARCH_TIMER_WAKE) {
            march_proc *tp = march_sched_find(e->pid);
            if (!tp || atomic_load_explicit(&tp->park_gen, memory_order_relaxed) != e->gen)
                continue;
        }
        g_timer_heap[kept++] = *e;
    }
    march_reclaim_exit();
    if (kept != g_timer_len) {
        g_timer_len = kept;
        timer_heap_rebuild();
    }
}

/* Give memory back once the heap is mostly empty (after a burst of timed
 * waits has expired or been swept).  Caller holds g_timer_mu. */
static void timer_heap_maybe_shrink(void) {
    int cap = g_timer_cap;
    while (cap > 1024 && g_timer_len < cap / 8) cap /= 2;
    if (cap == g_timer_cap) return;
    march_timer_ent *h = realloc(g_timer_heap, (size_t)cap * sizeof(march_timer_ent));
    if (!h) return;                      /* keep the larger block */
    g_timer_heap = h;
    g_timer_cap  = cap;
}

/* ── Preemption-daemon doze ──────────────────────────────────────────
 * The daemon ticks every MARCH_QUANTUM_US while any scheduler runs a proc:
 * it ends quanta (preemption), services timers and fd waits, refreshes
 * g_coarse_ms and polls reclaim.  After PD_DOZE_AFTER_TICKS ticks in a row
 * with no scheduler running anything there is no quantum to end, so it
 * dozes until the earliest timer deadline (at most PD_DOZE_MAX_MS) instead
 * of waking ~1,000 times a second (see "Dozing").  It is kicked awake when
 *   - a scheduler starts running a proc (dispatch: busy=1 then
 *     pd_kick_if_dozing, against pd_doze's dozing=1 then any_sched_busy,
 *     both seq_cst, so one side sees the other);
 *   - a timer is pushed with a deadline before the daemon's wake time
 *     (both read and written under g_timer_mu);
 *   - the daemon is stopped.
 * While it dozes g_coarse_ms is 0, so dispatch reads its own clock.
 *
 * On macOS the doze waits on a kqueue timer marked NOTE_CRITICAL, not on
 * g_pd_cv.  The kernel coalesces an ordinary timed wait (a condition
 * variable's, a nanosleep's) by a slack that grows with the wait and with
 * how throttled the process is, up to 100 ms: a 1 ms tick barely felt it,
 * but a doze to a timer's deadline did, and every sleep_ms woke that much
 * late (CI, macos-26: a 20 ms park 104 ms late, a 1 s park 92 ms late, and a
 * hot-reload test's 20 ms feeder loop too slow to finish in its window).
 * A NOTE_CRITICAL timer is not coalesced.  A kick also triggers the
 * kqueue's EVFILT_USER event (sticky until read), so a kick between the
 * flag check and the wait still ends it. */
#define PD_DOZE_AFTER_TICKS 50
#define PD_DOZE_MAX_MS      250
static pthread_mutex_t g_pd_mu      = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_pd_cv;
static pthread_once_t  g_pd_cv_once = PTHREAD_ONCE_INIT;
static int             g_pd_cv_monotonic = 0;
static int             g_pd_kicked  = 0;           /* under g_pd_mu */
static _Atomic int     g_pd_dozing  = 0;
static _Atomic int64_t g_pd_wake_ms = 0;           /* written under g_timer_mu */

#if defined(__APPLE__)
#define PD_KICK_IDENT  0x4d504b49u   /* EVFILT_USER: a kick */
#define PD_TIMER_IDENT 0x4d505449u   /* EVFILT_TIMER: the doze's end */
static int g_pd_kq = -1;             /* -1: doze on g_pd_cv instead */
#endif

static void pd_cv_init(void) {
#if defined(__APPLE__)
    pthread_cond_init(&g_pd_cv, NULL);
    int kq = kqueue();
    if (kq >= 0) {
        struct kevent uev;
        EV_SET(&uev, PD_KICK_IDENT, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
        if (kevent(kq, &uev, 1, NULL, 0, NULL) == 0) g_pd_kq = kq;
        else close(kq);
    }
#else
    pthread_condattr_t attr;
    pthread_condattr_init(&attr);
    if (pthread_condattr_setclock(&attr, CLOCK_MONOTONIC) == 0)
        g_pd_cv_monotonic = 1;
    pthread_cond_init(&g_pd_cv, &attr);
    pthread_condattr_destroy(&attr);
#endif
}

static void pd_kick(void) {
    pthread_once(&g_pd_cv_once, pd_cv_init);
    pthread_mutex_lock(&g_pd_mu);
    g_pd_kicked = 1;
    pthread_cond_signal(&g_pd_cv);
    pthread_mutex_unlock(&g_pd_mu);
#if defined(__APPLE__)
    if (g_pd_kq >= 0) {
        struct kevent uev;
        EV_SET(&uev, PD_KICK_IDENT, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
        (void)kevent(g_pd_kq, &uev, 1, NULL, 0, NULL);
    }
#endif
}

static void pd_kick_if_dozing(void) {
    if (atomic_load_explicit(&g_pd_dozing, memory_order_seq_cst))
        pd_kick();
}

static void timer_heap_push_ent(march_timer_ent ent) {
    pthread_mutex_lock(&g_timer_mu);
    int grow = g_timer_len == g_timer_cap;
    /* Full: sweep the stale entries first, and grow only if that freed less
     * than a quarter of the heap.  Each sweep is O(n) but frees at least n/4
     * slots or doubles the heap, so pushes stay amortized O(log n). */
    if (grow && g_timer_cap >= 256) {
        timer_heap_sweep_stale();
        grow = g_timer_len > g_timer_cap - g_timer_cap / 4;
        if (!grow) timer_heap_maybe_shrink();
    }
    if (grow) {
        g_timer_cap = g_timer_cap ? g_timer_cap * 2 : 64;
        g_timer_heap = realloc(g_timer_heap,
                               (size_t)g_timer_cap * sizeof(march_timer_ent));
        if (!g_timer_heap) { fputs("march_sched: OOM (timer)\n", stderr); march_abort(__func__); }
    }
    int i = g_timer_len++;
    g_timer_heap[i] = ent;
    while (i > 0) {
        int par = (i - 1) / 2;
        if (g_timer_heap[par].deadline_ms <= g_timer_heap[i].deadline_ms) break;
        march_timer_ent t = g_timer_heap[par];
        g_timer_heap[par] = g_timer_heap[i];
        g_timer_heap[i] = t;
        i = par;
    }
    /* Read under g_timer_mu: the dozing daemon publishes its wake time in
     * the same critical section in which it read the heap (pd_doze). */
    int kick = atomic_load_explicit(&g_pd_dozing, memory_order_seq_cst)
            && ent.deadline_ms < atomic_load_explicit(&g_pd_wake_ms, memory_order_relaxed);
    pthread_mutex_unlock(&g_timer_mu);
    if (kick) pd_kick();
}

static void timer_heap_push(int64_t deadline_ms, march_proc *p, int64_t gen) {
    timer_heap_push_ent((march_timer_ent){
        .deadline_ms = deadline_ms, .pid = p->pid, .gen = gen,
        .kind = MARCH_TIMER_WAKE, .msg = NULL, .token = NULL });
}

static void timer_heap_push_send(int64_t deadline_ms, march_proc *target,
                                 void *msg, void *token) {
    timer_heap_push_ent((march_timer_ent){
        .deadline_ms = deadline_ms, .pid = target ? target->pid : -1, .gen = 0,
        .kind = MARCH_TIMER_SEND, .msg = msg, .token = token });
}

void march_sched_send_after(march_proc *target, void *msg, void *token,
                            int64_t deadline_ms) {
    timer_heap_push_send(deadline_ms, target, msg, token);
}

/* Pop every expired entry and act on it: wake its proc (WAKE) or deliver/
 * dispose its message (SEND). Called from preempt_daemon.
 *
 * Task 16 fix-up (Important 1, optional half): a WAKE entry whose `gen` no
 * longer matches its proc's current park_gen is a ghost — the proc already
 * woke for some other reason (message arrival, spurious wake, or it parked
 * again with a fresh entry) and this stale entry is just waiting to be
 * garbage-collected out of the no-cancellation heap. Waking it again is
 * harmless (every park site loops and re-checks its own condition) but
 * pointless, so skip the march_sched_wake call for it — the real fix for
 * "run_until_idle blocks on a proc that already woke" lives in
 * march_sched_wait_idle below, which checks the SAME gen match.
 *
 * A SEND entry has no such gen/staleness concept (its `proc` is a delivery
 * target, not a parked waiter) — it is instead skipped (message disposed,
 * not delivered) when the registered is_cancelled callback says so, or
 * when march_sched_send itself reports the target DEAD (never spawned, or
 * died before the deadline). Every SEND entry's message and token are
 * always disposed/released exactly once here, popped or not — see
 * march_sched_send_after's doc comment for the RC contract. */
static void timer_service(int64_t now_ms) {
    for (;;) {
        march_timer_ent ent;
        int have_ent = 0;
        int stale = 0;
        march_proc *tp = NULL;
        /* One critical section per entry: the resolve, the gen check and the
         * wake/send below all use `tp`, and nothing here parks (a SEND to a
         * full BLOCK mailbox sleep-polls, and march_sched_send suspends this
         * critical section around that itself). */
        march_reclaim_enter();
        pthread_mutex_lock(&g_timer_mu);
        if (g_timer_len > 0 && g_timer_heap[0].deadline_ms <= now_ms) {
            ent = g_timer_heap[0];
            have_ent = 1;
            g_timer_heap[0] = g_timer_heap[--g_timer_len];
            int i = 0;
            for (;;) {
                int l = 2*i+1, r = 2*i+2, m = i;
                if (l < g_timer_len && g_timer_heap[l].deadline_ms < g_timer_heap[m].deadline_ms) m = l;
                if (r < g_timer_len && g_timer_heap[r].deadline_ms < g_timer_heap[m].deadline_ms) m = r;
                if (m == i) break;
                march_timer_ent t = g_timer_heap[m];
                g_timer_heap[m] = g_timer_heap[i];
                g_timer_heap[i] = t;
                i = m;
            }
            timer_heap_maybe_shrink();
            tp = march_sched_find(ent.pid);
            /* A reaped proc (NULL) is the stalest entry there is. */
            if (ent.kind == MARCH_TIMER_WAKE) {
                stale = !tp || (atomic_load_explicit(&tp->park_gen, memory_order_relaxed) != ent.gen);
                if (!stale) g_timer_wakes_in_flight++;   /* see its comment */
            }
        }
        pthread_mutex_unlock(&g_timer_mu);
        if (!have_ent) { march_reclaim_exit(); return; }
        if (ent.kind == MARCH_TIMER_WAKE) {
            if (!stale) {
                march_sched_wake(tp);   /* outside the lock: wake can spin */
                /* The pop above left tp WAITING with no message and no heap
                 * entry until this wake.  g_timer_wakes_in_flight covers that
                 * window for march_sched_wait_idle; drop it only after the
                 * wake and the activity bump, so a wait_idle that reads it
                 * as 0 either sees tp runnable or sees the bump and retries.
                 * (A bump alone was not enough: a whole scan could fit
                 * between the pop and the wake.  A supervisor's delayed
                 * restart, parked here, was missed that way:
                 * cap_conformance *_actor_restricted_for_life read the old
                 * child after run_until_idle(), a few runs in 1000 under
                 * load.) */
                sched_note_activity();
                pthread_mutex_lock(&g_timer_mu);
                g_timer_wakes_in_flight--;
                pthread_mutex_unlock(&g_timer_mu);
            }
            march_reclaim_exit();
            continue;
        }
        /* MARCH_TIMER_SEND: deliver, or dispose msg if cancelled/dead. Both
         * march_sched_send and the dispose/release callbacks are safe to
         * call with no scheduler lock held (already released above) — see
         * march_sched_set_msg_dtor's re-entrancy contract, which
         * march_sched_set_timer_token_ops mirrors.
         *
         * KNOWN LIMITATION: if the target's mailbox is bounded under
         * MARCH_MBOX_BLOCK and currently full, march_sched_send blocks THIS
         * thread (the preempt daemon, a genuine foreign OS thread from the
         * scheduler's point of view — see mbox_block_register_and_park's
         * `!self` sleep-poll branch) until capacity frees. That stalls
         * SIGUSR1 delivery and every other pending timer for as long as the
         * mailbox stays full. Pre-existing hazard class (any foreign-thread
         * sender under BLOCK already sleep-polls the calling thread); not
         * addressed here — flagged in specs/progress/2026-08-12-language-
         * level-timers.md's implementation notes as a known trade-off
         * rather than fixed, since fixing it means a non-blocking send path
         * this codebase does not have yet. */
        /* ent.token may legitimately be NULL — march_sched_send_after's
         * contract documents it as "no cancellation support", and an entry
         * pushed that way is simply never cancelled. Guard the token as well
         * as the callback: the registered is_cancelled reads a field off the
         * token and would fault on NULL, whereas the release side happens to
         * tolerate it (march_decrc's IS_HEAP_PTR check), so the asymmetry is
         * easy to miss. */
        int cancelled = (ent.token && g_timer_token_is_cancelled)
            ? g_timer_token_is_cancelled(ent.token) : 0;
        if (cancelled) {
            march_reclaim_exit();
            march_mbox_dispose(ent.msg);
        } else {
            int rc = march_sched_send(tp, ent.msg);
            march_reclaim_exit();
            if (rc == MARCH_SEND_DEAD) march_mbox_dispose(ent.msg);
            /* MARCH_SEND_DROPPED: march_sched_send already disposed msg via
             * the DROP_NEW overflow policy. MARCH_SEND_OK: ownership
             * transferred to the target's mailbox. Neither needs anything
             * further here. */
        }
        if (ent.token && g_timer_token_release) g_timer_token_release(ent.token);
    }
}

/* Definition of march_sched_park_self_until is below, after g_preempt_active
 * is declared (Phase 5A) — the fallback path needs to read that flag. */

/* See the header.  park_self_until may return early (a stray wake, a
 * delivery to this proc), so loop on the clock. */
/* At least `ms` milliseconds, like POSIX sleep: march_now_ms truncates, so
 * a call made 0.9 ms into a millisecond would, with a deadline of now + ms,
 * wake after ms - 0.9.  One more tick on the deadline means the wait never
 * ends early (it can run up to 1 ms long instead).  HTTP Arena's `async`
 * check (GET /delay/MS answered no sooner than MS ms) caught it. */
void march_sleep_ms(int64_t ms) {
    int64_t until = march_now_ms() + (ms > 0 ? ms + 1 : 0);
    while (march_now_ms() < until) {
        march_sched_cancel_point();
        march_sched_park_self_until(until);
    }
    march_sched_cancel_point();
}

/* ── Phase 5A: signal-based preemption ───────────────────────────────── */

/*
 * Design
 * ──────
 * A single daemon pthread wakes every MARCH_QUANTUM_US microseconds and
 * sends SIGUSR1 to each active scheduler thread via pthread_kill().  SIGUSR1
 * is delivered to the target thread, so the handler runs in that thread's
 * context and can safely write to its own march_tls_reductions (_Thread_local).
 *
 * The handler zeroes march_tls_reductions.  The scheduler thread's next call
 * to march_sched_tick() (or march_yield_from_compiled()) sees the zero budget
 * and calls march_sched_yield(), giving the green-thread scheduler a chance to
 * run another process.
 *
 * Limitations / known EINTR exposure
 * ───────────────────────────────────
 * Delivering SIGUSR1 to a thread that is blocked in a slow syscall (read,
 * nanosleep, etc.) will interrupt it with EINTR.  Callers of blocking syscalls
 * inside green threads must handle EINTR (retry loop).  This is standard POSIX
 * practice and is documented as a known trade-off of signal-based preemption.
 *
 * We install SIGUSR1 with SA_RESTART where the kernel supports it; this
 * auto-restarts interruptible syscalls on Linux.  On macOS SA_RESTART does not
 * cover all syscalls, so green-thread code that calls blocking I/O must loop
 * on EINTR.
 */

static _Atomic int  g_preempt_active = 0;
static pthread_t    g_preempt_thread;

/* noinline: same migration-barrier rationale as march_sched_yield above —
 * this function contains a swapcontext-capable call (march_sched_park_self),
 * so any caller looping around it (e.g. march_actor_call's deadline loop)
 * must not have its TLS reads hoisted across the switch by the optimizer. */
__attribute__((noinline))
int march_sched_park_self_until(int64_t deadline_ms) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p) return MARCH_PARK_WOKEN;
    if (march_now_ms() >= deadline_ms) return MARCH_PARK_TIMEOUT;
    if (!atomic_load_explicit(&g_preempt_active, memory_order_acquire)) {
        /* No timer service running: degrade to plain yield so the caller's
         * condition/deadline loop still makes progress. */
        march_sched_yield();
        return MARCH_PARK_WOKEN;
    }
    /* Task 16 fix-up (Important 1): bump park_gen before registering the
     * timer entry, stamp the post-increment value into it, and bump again
     * after the park returns (for ANY reason — timeout or early wake) so
     * this entry (and any future ghost of it) is recognizably stale to
     * march_sched_wait_idle / timer_service the instant we're no longer
     * genuinely waiting on it. See park_gen's field comment in
     * march_scheduler.h. */
    int64_t my_gen = atomic_fetch_add_explicit(&p->park_gen, 1, memory_order_relaxed) + 1;
    timer_heap_push(deadline_ms, p, my_gen);
    march_sched_park_self();
    atomic_fetch_add_explicit(&p->park_gen, 1, memory_order_relaxed);
    return (march_now_ms() >= deadline_ms) ? MARCH_PARK_TIMEOUT
                                           : MARCH_PARK_WOKEN;
}

/* noinline: same migration-barrier rationale as march_sched_recv/
 * march_sched_park_self_until above — this function contains a
 * swapcontext-capable call, so no caller may have its TLS reads hoisted
 * across the switch. */
__attribute__((noinline))
static void *march_sched_recv_until_mode(int64_t deadline_ms, int user_only,
                                         uint64_t *seq_out) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p) return MARCH_RECV_NO_MSG;

    /* Hold mbox_lock across BOTH the emptiness check and the PROC_PARKED
     * store — exactly march_sched_recv's discipline, and the fix for the
     * bug this primitive replaces: pairing march_sched_try_recv2 (which
     * takes and releases mbox_lock on its own) with
     * march_sched_park_self_until (which stores PROC_PARKED with no lock
     * at all) left a window between the two calls where march_sched_send
     * could observe this process as PROC_RUNNING — its wake is gated
     * `if (st == PROC_WAITING || st == PROC_PARKED)` — and skip the wake
     * entirely, so a reply landing in that window was only ever picked up
     * when the deadline timer fired. Locking across both steps here closes
     * that window: march_sched_send cannot observe PROC_RUNNING while
     * mbox_push has already happened but our PROC_PARKED store has not. */
    mbox_lock_acquire(p);
    if (mbox_recv_ready(p, user_only)) {
        void *msg = mbox_pop_for_recv(p, user_only, seq_out);
        mbox_wake_send_waiters_if_low(p);
        mbox_lock_release(p);
        return msg;
    }
    if (march_now_ms() >= deadline_ms) {
        mbox_lock_release(p);
        return MARCH_RECV_NO_MSG;
    }
    if (!atomic_load_explicit(&g_preempt_active, memory_order_acquire)) {
        /* No timer service running: degrade to plain yield (mirrors
         * march_sched_park_self_until's fallback) so the caller's
         * deadline loop still makes progress instead of parking with no
         * one able to service the timer heap. */
        mbox_lock_release(p);
        march_sched_yield();
        return MARCH_RECV_NO_MSG;
    }

    /* Register the deadline BEFORE releasing mbox_lock/parking, still
     * under the lock.
     *
     * Lock order: this acquires g_timer_mu (inside timer_heap_push) while
     * holding mbox_lock — order mbox_lock -> g_timer_mu. The only other
     * g_timer_mu holder is timer_service (called from preempt_daemon),
     * which takes g_timer_mu, pops expired entries, UNLOCKS g_timer_mu,
     * and only then calls march_sched_wake(victim) — march_sched_wake
     * itself never touches mbox_lock (it only reads/writes target->status
     * and target->wake_pending and pushes to the global run queue). So no
     * path ever holds g_timer_mu while trying to acquire mbox_lock; the
     * reverse order (g_timer_mu -> mbox_lock) never occurs, so this cannot
     * deadlock against timer_service. */
    /* Task 16 fix-up (Important 1): same park_gen bump/stamp discipline as
     * march_sched_park_self_until above — see park_gen's field comment in
     * march_scheduler.h. The exit-side bump happens right after the
     * swapcontext returns, before we go on to actually drain the mailbox,
     * since by that point we are no longer "parked" for any observer's
     * purposes regardless of why we woke. */
    int64_t my_gen = atomic_fetch_add_explicit(&p->park_gen, 1, memory_order_relaxed) + 1;
    timer_heap_push(deadline_ms, p, my_gen);
    atomic_store_explicit(&p->mbox_wait_mode, user_only ? 2 : 1,
                          memory_order_relaxed);
    atomic_store_explicit(&p->status, PROC_PARKED, memory_order_release);
    mbox_lock_release(p);

    march_reclaim_check_switch("march_sched_recv_until");
    MARCH_ASAN_SWITCH_TO_SCHED(p);
    MARCH_TSAN_SWITCH_TO_SCHED(tl_sched);
    march_ctx_swap(p->ctx, &tl_sched->sched_ctx);
    MARCH_ASAN_SWITCH_DONE(p);
    atomic_fetch_add_explicit(&p->park_gen, 1, memory_order_relaxed);
    /* Context is now saved.  The scheduler (sched_loop) transitions us from
     * PROC_PARKED to PROC_WAITING immediately after swapcontext returns on
     * its side, making it safe for a waker to push us to a deque. */

    mbox_lock_acquire(p);
    atomic_store_explicit(&p->mbox_wait_mode, 0, memory_order_relaxed);
    void *msg;
    if (mbox_recv_ready(p, user_only)) {
        msg = mbox_pop_for_recv(p, user_only, seq_out);
        mbox_wake_send_waiters_if_low(p);
    } else {
        msg = MARCH_RECV_NO_MSG;
    }
    mbox_lock_release(p);
    return msg;
}

__attribute__((noinline))
void *march_sched_recv_until(int64_t deadline_ms) {
    return march_sched_recv_until_mode(deadline_ms, 0, NULL);
}

__attribute__((noinline))
void *march_sched_recv_user_until(int64_t deadline_ms) {
    return march_sched_recv_until_mode(deadline_ms, 1, NULL);
}

__attribute__((noinline))
void *march_sched_recv_user_seq(uint64_t *seq_out) {
    return march_sched_recv_mode(1, seq_out);
}

__attribute__((noinline))
void *march_sched_recv_user_until_seq(int64_t deadline_ms, uint64_t *seq_out) {
    return march_sched_recv_until_mode(deadline_ms, 1, seq_out);
}

/* Put n user messages, received by the CURRENT proc through the _seq receives
 * above, back at the front of its user mailbox: msgs[0] becomes the head, in
 * order, each with its original enqueue_seq so the user/control interleaving
 * that mbox_pop_any sees is also what it was.  This is the second half of a
 * selective receive (march_actor_call keeps the messages it is not waiting
 * for).  No wake: the owner is the caller, and it is running.  The mailbox
 * limit is not enforced: these messages were already admitted once. */
void march_sched_requeue_user_front(void *const *msgs, const uint64_t *seqs,
                                    int64_t n) {
    march_sched_requeue_user_front_epochs(msgs, seqs, NULL, n);
}

void march_sched_requeue_user_front_epochs(void *const *msgs,
                                           const uint64_t *seqs,
                                           const uint32_t *epochs,
                                           int64_t n) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p || n <= 0) return;
    march_mbox_node *first = NULL, *last = NULL;
    for (int64_t i = 0; i < n; i++) {
        march_mbox_node *node = mbox_node_new(msgs[i]);
        node->enqueue_seq = seqs[i];
        if (epochs) node->epoch = epochs[i];
        if (last) last->next = node; else first = node;
        last = node;
    }
    mbox_lock_acquire(p);
    last->next = p->mailbox;
    if (!p->mailbox) p->mbox_tail = last;
    p->mailbox = first;
    atomic_fetch_add_explicit(&p->mbox_count, n, memory_order_relaxed);
    atomic_fetch_add_explicit(&p->user_mbox_count, n, memory_order_relaxed);
    /* They were counted in msgs_in when the wait popped them; they will be
     * counted again when their handler receives them.  Count once. */
    atomic_store_explicit(&p->msgs_in,
        atomic_load_explicit(&p->msgs_in, memory_order_relaxed) - (uint64_t)n,
        memory_order_relaxed);
    mbox_lock_release(p);
    sched_note_activity();
}

/* ── Preemption signal selection and chaining ─────────────────────────
 * See march_scheduler.h.  g_preempt_signo is 0 until first resolved. */
static _Atomic int       g_preempt_signo = 0;
static struct sigaction  g_prev_preempt_sa;      /* host's disposition, saved at start */
static _Atomic int       g_prev_preempt_valid = 0; /* 1: g_prev_preempt_sa is a real handler to chain to */
static int               g_prev_preempt_saved = 0; /* 1: g_prev_preempt_sa holds a disposition to restore */
static _Atomic int       g_daemon_wake = 0;      /* preempt_stop's wake-the-daemon delivery */

static void march_preempt_signal_handler(int sig, siginfo_t *si, void *uctx);

static int preempt_signal_usable(int signo) {
    if (signo == SIGUSR1 || signo == SIGUSR2) return 1;
#ifdef SIGRTMIN
    if (signo >= SIGRTMIN && signo <= SIGRTMAX) return 1;
#endif
    return 0;
}

/* "USR1", "SIGUSR2", "RTMIN", "RTMIN+3", or a number.  0 = unparseable. */
static int parse_preempt_signal(const char *v) {
    if (!v || !*v) return 0;
    if (strncmp(v, "SIG", 3) == 0) v += 3;
    if (strcmp(v, "USR1") == 0) return SIGUSR1;
    if (strcmp(v, "USR2") == 0) return SIGUSR2;
#ifdef SIGRTMIN
    if (strncmp(v, "RTMIN", 5) == 0) {
        if (v[5] == '\0') return SIGRTMIN;
        if (v[5] == '+') {
            char *end = NULL;
            long k = strtol(v + 6, &end, 10);
            if (end && *end == '\0' && k >= 0 && k <= SIGRTMAX - SIGRTMIN)
                return SIGRTMIN + (int)k;
        }
        return 0;
    }
#endif
    char *end = NULL;
    long n = strtol(v, &end, 10);
    if (end && *end == '\0' && n > 0 && n < 256) return (int)n;
    return 0;
}

int march_preempt_signal(void) {
    int s = atomic_load_explicit(&g_preempt_signo, memory_order_acquire);
    if (s) return s;
    const char *env = getenv("MARCH_PREEMPT_SIGNAL");
    int want = SIGUSR1;
    if (env && *env) {
        int p = parse_preempt_signal(env);
        if (p && preempt_signal_usable(p)) want = p;
        else fprintf(stderr,
                     "march: MARCH_PREEMPT_SIGNAL=%s is not a usable preemption "
                     "signal (USR1, USR2, RTMIN[+n]); using SIGUSR1\n", env);
    }
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_preempt_signo, &expected, want,
            memory_order_acq_rel, memory_order_acquire))
        return expected;   /* lost the race: someone else resolved it */
    return want;
}

int march_sched_set_preempt_signal(int signo) {
    if (!preempt_signal_usable(signo)) return -1;
    if (atomic_load_explicit(&g_preempt_active, memory_order_acquire)) return -1;
    atomic_store_explicit(&g_preempt_signo, signo, memory_order_release);
    return 0;
}

/* Hand a delivery that is not ours to the disposition that was installed
 * before preemption started.  SIG_DFL/SIG_IGN were not saved as chainable
 * (SIG_DFL for SIGUSR1 terminates), so nothing runs for those. */
static void chain_prev_preempt_handler(int sig, siginfo_t *si, void *uctx) {
    if (!atomic_load_explicit(&g_prev_preempt_valid, memory_order_acquire)) return;
    if (g_prev_preempt_sa.sa_flags & SA_SIGINFO) {
        if (g_prev_preempt_sa.sa_sigaction) g_prev_preempt_sa.sa_sigaction(sig, si, uctx);
    } else if (g_prev_preempt_sa.sa_handler != SIG_DFL
               && g_prev_preempt_sa.sa_handler != SIG_IGN) {
        g_prev_preempt_sa.sa_handler(sig);
    }
}

/* Preemption handler: zero the local reduction counter, on a tick that is
 * ours; chain anything else to the host's handler.
 *
 * "Ours" is decided WITHOUT touching TLS first.  A host's process-directed
 * signal can land on any thread, including one March never initialised, and
 * on Darwin the first TLS access on a thread mallocs (see sched_loop) -- not
 * async-signal-safe.  So: find this thread in g_scheds by pthread_self(), and
 * consume that scheduler's preempt_tick flag, which the daemon sets just
 * before it signals.  Only a scheduler thread still inside sched_loop (its
 * tls_live set: TLS materialised, not yet torn down) with a pending tick
 * writes TLS.
 *
 * A delivery from another process (si_pid > 0 and != getpid()) is chained
 * without consulting the flag; that also covers a host signal that coalesced
 * with our tick into one delivery (at the cost of that one tick).  "> 0" matters: under this scheduler macOS delivers many
 * of our own pthread_kill ticks with si_pid == 0 (measured: ~250 of ~650 per
 * 400ms on two schedulers), and treating 0 as "another process" chained our
 * own ticks to the host.  A real sending process always has a nonzero pid.  A host's in-process use of the signal (its own pthread_kill)
 * carries our pid, but finds no pending tick, so it is chained too. */
static void preempt_signal_handler_body(int sig, siginfo_t *si, void *uctx) {
    /* From another process: the host's, full stop.  Decided BEFORE looking at
     * the tick flag, and without consuming it: a host signal landing on a
     * scheduler thread between the daemon setting that thread's flag and its
     * tick arriving would otherwise eat the flag, and the tick itself would
     * then be chained to the host (measured: 2 in 30 runs of the test). */
    if (si && si->si_pid > 0 && si->si_pid != getpid()) {
        chain_prev_preempt_handler(sig, si, uctx);
        return;
    }
    int ours = 0;
    pthread_t me = pthread_self();
    for (int i = 0; i < g_num_scheds; i++) {
        if (pthread_equal(g_scheds[i].thread, me)) {
            if (atomic_exchange_explicit(&g_scheds[i].preempt_tick, 0,
                                         memory_order_acquire)) {
                /* Our tick either way.  Only a thread still inside
                 * sched_loop gets the writes: past it (worker exit, or
                 * scheduler 0 after its loop) there is no quantum to end,
                 * and during pthread_exit a TLS access mallocs, inside the
                 * malloc the tick interrupted.  The skip path touches no
                 * TLS and calls nothing. */
                if (atomic_load_explicit(&g_scheds[i].tls_live,
                                         memory_order_acquire)
                    && atomic_load_explicit(&g_scheds[i].busy,
                                            memory_order_relaxed)) {
                    /* Both writes are async-signal-safe here (a relaxed
                     * atomic and a volatile scalar store, TLS already
                     * materialised).
                     * march_preempt_request is what compiled code actually
                     * polls; march_tls_reductions is kept in sync so
                     * task_reductions() and any interpreter-side budget
                     * logic see a spent quantum. */
                    MARCH_PREEMPT_REQUEST_SET(1);
                    march_tls_reductions  = 0;
                }
                ours = 1;
            }
            break;
        }
    }
    if (!ours && pthread_equal(g_preempt_thread, me)
        && atomic_exchange_explicit(&g_daemon_wake, 0, memory_order_relaxed))
        ours = 1;
    if (!ours)
        chain_prev_preempt_handler(sig, si, uctx);
}


/* The installed handler: the body above with errno saved and restored, as
 * every asynchronous handler must (the interrupted code may be between a
 * failing call and its errno read; a chained host handler may change it).
 * Under TSAN this is also what keeps the handler free of reports: TSAN
 * checks errno across an async handler ("signal handler spoils errno"), and
 * a report raised in this handler can deadlock TSAN outright when the tick
 * was deferred into a TSAN report already in progress on the same thread
 * (specs/progress/2026-10-11-macos-tsan-scheduler-wedge.md). */
static void march_preempt_signal_handler(int sig, siginfo_t *si, void *uctx) {
    int saved_errno = errno;
    preempt_signal_handler_body(sig, si, uctx);
    errno = saved_errno;
}

/* ── fd readiness: park a green thread on a socket ────────────────────────
 *
 * One kqueue/epoll fd for the process (g_fdwait_fd), armed ONE-SHOT per wait,
 * and the waiters on each fd (g_fdwait_tab, a list per fd, indexed by fd).
 * The preempt daemon drains the poller every quantum (fdwait_service) and wakes the waiters
 * whose fd fired; the waiter itself removes its entry when it returns, for
 * any reason.
 *
 * Two rules keep it correct, and both are about the list mutex:
 *
 *   1. The waiter's entry lives on ITS stack and is on the list only while the
 *      waiter is inside march_sched_wait_fd.  The daemon marks an entry done
 *      and calls march_sched_wake WITHOUT releasing g_fdwait_mu, so an entry
 *      (and the proc it names) can never be removed -- and the proc never
 *      freed -- between the lookup and the wake.  That is the use-after-free
 *      a late readiness event would otherwise cause once the waiter has
 *      timed out and gone; the timer heap solves the same problem with
 *      park_gen, here the lock is enough and simpler.  Holding the mutex
 *      across march_sched_wake cannot deadlock: the waiter never takes a
 *      scheduler lock while it holds g_fdwait_mu, and march_sched_wake never
 *      takes g_fdwait_mu.
 *
 *   2. Readiness may arrive BEFORE the waiter parks (the daemon runs on its
 *      own thread).  march_sched_wake then finds the proc still RUNNING and
 *      deposits a wake permit, and the waiter's park consumes it instead of
 *      parking -- the same permit that closes task_wait_done's window.  So
 *      register first, park second, and no lost wakeup is possible.
 *
 * One-shot arming means a registration that fires after the waiter left, or
 * an fd number reused by a new socket, produces at worst an event for an fd
 * with no entry, which fdwait_service ignores.  A wait with no deadline parks
 * in 60 s chunks rather than pushing a never-expiring timer entry: the heap
 * has no cancellation, and an INT64_MAX entry would leak per call. */

typedef struct fdwait_ent {
    int                 fd;
    int                 want_write;
    march_proc         *proc;
    int                 done;       /* set by fdwait_service under g_fdwait_mu */
    int                 cancelled;  /* set by march_sched_fdwait_cancel, ditto */
    struct fdwait_ent  *next;
} fdwait_ent;

static pthread_mutex_t  g_fdwait_mu   = PTHREAD_MUTEX_INITIALIZER;
static int              g_fdwait_fd   = -1;    /* kqueue()/epoll_create1(), lazily */
#if defined(MARCH_FDWAIT_EPOLL)
static int              g_fdwait_pokefd = -1;  /* eventfd in g_fdwait_fd: fdwait_poke */
#endif
/* kqueue's poke channel: an EVFILT_USER event in g_fdwait_fd. */
#define FDWAIT_POKE_IDENT 0x4d415243u

/* The waiters, under g_fdwait_mu: g_fdwait_tab[fd] lists the entries on fd
 * (usually one).  Indexed by fd, not one global list: with a parked green
 * thread per socket (a WebSocket server holds thousands) every event, every
 * registration and every removal walked the whole list, which made a burst
 * of N wake-ups cost O(N^2) under this one mutex -- 6000 WebSockets took
 * 19 s to echo one frame each, 12000 timed out.  Grown on demand, never
 * shrunk (one pointer per descriptor number ever waited on). */
static fdwait_ent     **g_fdwait_tab     = NULL;
static int              g_fdwait_tab_cap = 0;

/* Under g_fdwait_mu.  The list of waiters on [fd] (NULL when none). */
static inline fdwait_ent *fdwait_bucket(int fd) {
    return (fd >= 0 && fd < g_fdwait_tab_cap) ? g_fdwait_tab[fd] : NULL;
}

/* Under g_fdwait_mu.  Add [e] to its fd's list: 0, or -1 (errno set). */
static int fdwait_insert(fdwait_ent *e) {
    int fd = e->fd;
    if (fd < 0) { errno = EBADF; return -1; }
    if (fd >= g_fdwait_tab_cap) {
        int cap = g_fdwait_tab_cap ? g_fdwait_tab_cap : 1024;
        while (cap <= fd) cap *= 2;
        fdwait_ent **t = (fdwait_ent **)realloc(g_fdwait_tab, (size_t)cap * sizeof *t);
        if (!t) { errno = ENOMEM; return -1; }
        memset(t + g_fdwait_tab_cap, 0, (size_t)(cap - g_fdwait_tab_cap) * sizeof *t);
        g_fdwait_tab = t;
        g_fdwait_tab_cap = cap;
    }
    e->next = g_fdwait_tab[fd];
    g_fdwait_tab[fd] = e;
    return 0;
}

/* Descriptors whose waits are cancelled (march_sched_fdwait_cancel): one
 * byte per descriptor number, set and cleared under g_fdwait_mu, read
 * without it.  O(1) per set, test and forget -- not a list: abort evicting
 * 50k sockets in one broadcast cancels 50k fds, and a list made that n^2
 * compares under this one mutex while every healthy socket's park scanned
 * all of it.  Two levels so a sparse high fd costs one chunk, not a table
 * up to it: g_fdwait_cancel_chunk[fd >> 16] is NULL (nothing in that range
 * was ever cancelled) or 64 KiB of flags, allocated on first use and never
 * freed, so an unlocked reader never sees one go away.  g_fdwait_ncancelled
 * counts the set flags; it is the cheap "is anything cancelled at all" test
 * that keeps the common path off the table entirely. */
#define FDWAIT_CANCEL_CHUNK_BITS 16
#define FDWAIT_CANCEL_CHUNK      (1 << FDWAIT_CANCEL_CHUNK_BITS)
#define FDWAIT_CANCEL_NCHUNKS    ((int)(((unsigned)INT_MAX >> FDWAIT_CANCEL_CHUNK_BITS) + 1))
static _Atomic(_Atomic unsigned char *) g_fdwait_cancel_chunk[FDWAIT_CANCEL_NCHUNKS];
static _Atomic int      g_fdwait_ncancelled    = 0;

/* The flag for [fd] (fd >= 0), or NULL when its chunk does not exist. */
static inline _Atomic unsigned char *fdwait_cancel_slot(int fd) {
    _Atomic unsigned char *c = atomic_load_explicit(
        &g_fdwait_cancel_chunk[fd >> FDWAIT_CANCEL_CHUNK_BITS], memory_order_acquire);
    return c ? &c[fd & (FDWAIT_CANCEL_CHUNK - 1)] : NULL;
}

/* Safe with or without g_fdwait_mu.  Under it, the answer is stable against
 * a concurrent cancel (both run under the mutex), which is what the
 * register-then-park paths rely on. */
static int fdwait_is_cancelled(int fd) {
    if (fd < 0 || atomic_load_explicit(&g_fdwait_ncancelled, memory_order_acquire) == 0) return 0;
    _Atomic unsigned char *f = fdwait_cancel_slot(fd);
    return f && atomic_load_explicit(f, memory_order_acquire) != 0;
}

/* The unlocked test (the name predates the table, when it took the mutex). */
static int fdwait_is_cancelled_locked(int fd) {
    return fdwait_is_cancelled(fd);
}

int march_sched_fdwait_cancelled(int fd) {
    return fdwait_is_cancelled(fd);
}

void march_sched_fdwait_cancel(int fd) {
    if (fd < 0) return;
    pthread_mutex_lock(&g_fdwait_mu);
    _Atomic(_Atomic unsigned char *) *cp = &g_fdwait_cancel_chunk[fd >> FDWAIT_CANCEL_CHUNK_BITS];
    _Atomic unsigned char *c = atomic_load_explicit(cp, memory_order_relaxed);
    if (!c) {
        /* Out of memory: the flag is not recorded (as the list's failed
         * grow did); parked waiters below are still woken. */
        c = (_Atomic unsigned char *)calloc(FDWAIT_CANCEL_CHUNK, 1);
        if (c) atomic_store_explicit(cp, c, memory_order_release);
    }
    if (c) {
        _Atomic unsigned char *f = &c[fd & (FDWAIT_CANCEL_CHUNK - 1)];
        if (!atomic_load_explicit(f, memory_order_relaxed)) {
            atomic_store_explicit(f, 1, memory_order_release);
            atomic_fetch_add_explicit(&g_fdwait_ncancelled, 1, memory_order_release);
        }
    }
    /* Rule 1 above: wake under the mutex, so no entry can leave meanwhile. */
    for (fdwait_ent *e = fdwait_bucket(fd); e; e = e->next) {
        if (e->fd != fd || e->done) continue;
        e->done = 1;
        e->cancelled = 1;
        march_sched_wake(e->proc);
    }
    pthread_mutex_unlock(&g_fdwait_mu);
}

void march_sched_fdwait_forget(int fd) {
    if (!fdwait_is_cancelled(fd)) return;   /* the common case: no mutex */
    pthread_mutex_lock(&g_fdwait_mu);
    _Atomic unsigned char *f = fdwait_cancel_slot(fd);
    if (f && atomic_load_explicit(f, memory_order_relaxed)) {
        atomic_store_explicit(f, 0, memory_order_release);
        atomic_fetch_sub_explicit(&g_fdwait_ncancelled, 1, memory_order_release);
    }
    pthread_mutex_unlock(&g_fdwait_mu);
}

/* Under g_fdwait_mu.  The store is atomic because fdwait_service reads
 * g_fdwait_fd from the preempt daemon WITHOUT the mutex (a plain racy int,
 * reported by TSAN); every other access holds g_fdwait_mu. */
static int fdwait_open(void) {
    if (g_fdwait_fd >= 0) return 0;
    int fd;
#if defined(MARCH_FDWAIT_KQUEUE)
    fd = kqueue();
#elif defined(MARCH_FDWAIT_EPOLL)
    fd = epoll_create1(EPOLL_CLOEXEC);
#else
    errno = ENOSYS;
    return -1;
#endif
    if (fd < 0) return -1;
    /* The poke channel (fdwait_poke), registered before the fd is published:
     * idle_wake can only poke a scheduler that is already polling it. */
#if defined(MARCH_FDWAIT_KQUEUE)
    {
        struct kevent uev;
        EV_SET(&uev, FDWAIT_POKE_IDENT, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
        (void)kevent(fd, &uev, 1, NULL, 0, NULL);
    }
#elif defined(MARCH_FDWAIT_EPOLL)
    {
        int efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
        if (efd >= 0) {
            struct epoll_event ev;
            memset(&ev, 0, sizeof ev);
            ev.events  = EPOLLIN;      /* level: stays ready until drained */
            ev.data.fd = efd;
            if (epoll_ctl(fd, EPOLL_CTL_ADD, efd, &ev) == 0)
                g_fdwait_pokefd = efd;
            else
                close(efd);
        }
    }
#endif
    __atomic_store_n(&g_fdwait_fd, fd, __ATOMIC_RELEASE);
    return 0;
}

/* Under g_fdwait_mu.  Arm [fd] one-shot for every direction a waiter on it
 * that has not been woken yet wants -- the UNION, not only the newest
 * waiter's.  A reader and a writer can both be parked on one socket (a
 * WebSocket handler waiting for a frame while another green thread waits for
 * room to send), and epoll keeps ONE event set per fd: arming just the
 * newest direction (EPOLL_CTL_MOD replaces the set) dropped the other
 * waiter's interest, and it slept until something else happened on the
 * socket.  kqueue's read and write filters are separate, so re-adding both
 * there only re-enables what is already wanted.  Nothing wanted: 0. */
static int fdwait_arm_fd(int fd) {
    int want_r = 0, want_w = 0;
    for (fdwait_ent *e = fdwait_bucket(fd); e; e = e->next) {
        if (e->done) continue;
        if (e->want_write) want_w = 1; else want_r = 1;
    }
    if (!want_r && !want_w) return 0;
#if defined(MARCH_FDWAIT_KQUEUE)
    struct kevent ev[2];
    int k = 0;
    if (want_r) { EV_SET(&ev[k], (uintptr_t)fd, EVFILT_READ,  EV_ADD | EV_ONESHOT, 0, 0, NULL); k++; }
    if (want_w) { EV_SET(&ev[k], (uintptr_t)fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, NULL); k++; }
    return kevent(g_fdwait_fd, ev, k, NULL, 0, NULL) < 0 ? -1 : 0;
#elif defined(MARCH_FDWAIT_EPOLL)
    struct epoll_event ev;
    memset(&ev, 0, sizeof ev);
    ev.events  = (want_r ? EPOLLIN : 0) | (want_w ? EPOLLOUT : 0) | EPOLLONESHOT;
    ev.data.fd = fd;
    if (epoll_ctl(g_fdwait_fd, EPOLL_CTL_ADD, fd, &ev) == 0) return 0;
    if (errno != EEXIST) return -1;
    return epoll_ctl(g_fdwait_fd, EPOLL_CTL_MOD, fd, &ev) < 0 ? -1 : 0;
#else
    (void)fd;
    errno = ENOSYS;
    return -1;
#endif
}

/* Under g_fdwait_mu.  Remove [ent]; then either re-arm the fd for the
 * waiters still on it (fdwait_arm_fd: all their directions), or drop the fd from the poller entirely so a reused
 * number can never carry a stale registration. */
static void fdwait_remove(fdwait_ent *ent) {
    if (ent->fd < 0 || ent->fd >= g_fdwait_tab_cap) return;   /* never inserted */
    fdwait_ent **pp = &g_fdwait_tab[ent->fd];
    while (*pp && *pp != ent) pp = &(*pp)->next;
    if (*pp) *pp = ent->next;
    fdwait_ent *other = g_fdwait_tab[ent->fd];
    if (other) { (void)fdwait_arm_fd(ent->fd); return; }
#if defined(MARCH_FDWAIT_KQUEUE)
    struct kevent evs[2];
    EV_SET(&evs[0], (uintptr_t)ent->fd, EVFILT_READ,  EV_DELETE, 0, 0, NULL);
    EV_SET(&evs[1], (uintptr_t)ent->fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL);
    /* Each EV_DELETE fails independently (ENOENT for the filter never armed);
     * submit one at a time so the first failure does not mask the second. */
    (void)kevent(g_fdwait_fd, &evs[0], 1, NULL, 0, NULL);
    (void)kevent(g_fdwait_fd, &evs[1], 1, NULL, 0, NULL);
#elif defined(MARCH_FDWAIT_EPOLL)
    (void)epoll_ctl(g_fdwait_fd, EPOLL_CTL_DEL, ent->fd, NULL);
#endif
}

/* ── Collecting and delivering readiness ─────────────────────────────── */

#define FDWAIT_BATCH 64

/* One batch from the poll fd, waiting up to [timeout_ns] (-1: no limit, 0:
 * not at all).  Socket events go to fds/writes (writes: 0 = readers, 1 =
 * writers, -1 = everyone: an error or hangup is "ready" for anyone waiting on
 * the fd, the syscall reports it); *poked is set if the poke channel fired.
 * Returns the number of events read, poke included; 0 on a timeout or EINTR. */
static int fdwait_collect(int pfd, int64_t timeout_ns, int *fds, int *writes,
                          int *n_out, int *poked) {
    int n = 0;
    *poked = 0;
#if defined(MARCH_FDWAIT_KQUEUE)
    struct kevent evs[FDWAIT_BATCH];
    struct timespec ts, *tsp = NULL;
    if (timeout_ns >= 0) {
        ts.tv_sec  = (time_t)(timeout_ns / 1000000000LL);
        ts.tv_nsec = (long)(timeout_ns % 1000000000LL);
        tsp = &ts;
    }
    int got = kevent(pfd, NULL, 0, evs, FDWAIT_BATCH, tsp);
    if (got <= 0) { *n_out = 0; return 0; }
    for (int i = 0; i < got; i++) {
        if (evs[i].filter == EVFILT_USER) { *poked = 1; continue; }
        fds[n] = (int)evs[i].ident;
        writes[n] = evs[i].filter == EVFILT_WRITE;
        n++;
    }
#elif defined(MARCH_FDWAIT_EPOLL)
    struct epoll_event evs[FDWAIT_BATCH];
    int ms = timeout_ns < 0 ? -1 : (int)((timeout_ns + 999999) / 1000000);
    int got = epoll_wait(pfd, evs, FDWAIT_BATCH, ms);
    if (got <= 0) { *n_out = 0; return 0; }
    for (int i = 0; i < got; i++) {
        if (evs[i].data.fd == g_fdwait_pokefd) { *poked = 1; continue; }
        fds[n] = evs[i].data.fd;
        uint32_t evb = evs[i].events;
        int has_in = (evb & EPOLLIN) != 0, has_out = (evb & EPOLLOUT) != 0;
        int err = (evb & (EPOLLERR | EPOLLHUP)) != 0;
        writes[n] = (err || (has_in && has_out)) ? -1 : (has_out ? 1 : 0);
        n++;
    }
#else
    (void)pfd; (void)timeout_ns; (void)fds; (void)writes;
    int got = 0;
#endif
    *n_out = n;
    return got;
}

/* Wake the waiters of what fdwait_collect found (rule 1 above: the wake
 * happens under the mutex). */
static void fdwait_dispatch(const int *fds, const int *writes, int n) {
    if (n <= 0) return;
    pthread_mutex_lock(&g_fdwait_mu);
    for (int i = 0; i < n; i++) {
        for (fdwait_ent *e = fdwait_bucket(fds[i]); e; e = e->next) {
            if (e->fd != fds[i] || e->done) continue;
            if (writes[i] >= 0 && e->want_write != writes[i]) continue;
            e->done = 1;
            march_sched_wake(e->proc);
        }
#if defined(MARCH_FDWAIT_EPOLL)
        /* One-shot disarmed the fd's WHOLE event set, so a waiter in the
         * other direction that this event did not wake must be armed
         * again (kqueue disarmed only the filter that fired). */
        (void)fdwait_arm_fd(fds[i]);
#endif
    }
    pthread_mutex_unlock(&g_fdwait_mu);
}

/* Drain whatever fired and wake its waiters.  [block] = 0 never waits (the
 * preempt daemon, every quantum, as a backstop); [block] = 1 waits for the
 * first event without a timeout (the fdwait poller thread), then drains what
 * else is there. */
static void fdwait_service_ex(int block) {
    /* Unlocked read (see fdwait_open): -1 until the first wait_fd. */
    const int pfd = __atomic_load_n(&g_fdwait_fd, __ATOMIC_ACQUIRE);
    if (pfd < 0) return;
    for (;;) {
        int fds[FDWAIT_BATCH], writes[FDWAIT_BATCH], n = 0, poked = 0;
        int got;
        do {
            got = fdwait_collect(pfd, block ? -1 : 0, fds, writes, &n, &poked);
        } while (block && got == 0);
        block = 0;
#if defined(MARCH_FDWAIT_KQUEUE)
        /* A poke (EV_CLEAR) is consumed by whoever reads it.  It was meant
         * for the polling scheduler: hand it back if one is polling now. */
        if (poked && atomic_load_explicit(&g_io_poll_owner, memory_order_seq_cst))
            fdwait_poke();
#endif
        fdwait_dispatch(fds, writes, n);
        if (got < FDWAIT_BATCH) return;
    }
}

static void fdwait_service(void) { fdwait_service_ex(0); }

/* ── Schedulers poll for I/O ──────────────────────────────────────────
 * A scheduler with nothing to run waits on the fdwait poll fd itself
 * (sched_io_poll_idle) instead of on g_idle_cv, the way a BEAM scheduler
 * checks I/O: a socket that becomes ready wakes the thread that will run
 * its waiter.  With the separate poller thread (fdwait_poller_main), every
 * readiness was a kevent/epoll_wait on that thread, then a run-queue push
 * and a condition-variable wake of a scheduler -- two threads woken per
 * database reply.  Under a Bastion /db load on macOS that hop was ~8 us of
 * the ~95 us of CPU per request (the poller thread's own ~5 us, the rest in
 * the wakes).
 *
 *   - One poller at a time (g_io_poll_owner): the others wait on g_idle_cv
 *     as before, so one readiness never wakes every idle scheduler.
 *   - A push to a shared run queue while a scheduler polls pokes it out
 *     (idle_wake -> fdwait_poke: an EVFILT_USER trigger, or an eventfd
 *     write on Linux), as the condition variable did.  The owner flag and
 *     g_idle_waiters are set before the queues are re-checked, and the pusher
 *     reads them after its push (seq_cst), so a push is never missed.
 *   - A scheduler that is never idle still looks, without waiting, every
 *     FDWAIT_BUSY_POLL_NS of dispatching (sched_io_poll_busy), and the
 *     preempt daemon's zero-timeout drain stays as the backstop, once a
 *     quantum.
 *   - Events are collected while the scheduler is offline for reclamation
 *     and delivered (sched_io_poll_dispatch) once it is back online.
 *
 * MARCH_SCHED_POLLS_IO=0 restores the poller thread. */
#define FDWAIT_BUSY_POLL_NS 250000   /* 250 us */

static int sched_polls_io(void) {
    static _Atomic int cached = -1;
    int c = atomic_load_explicit(&cached, memory_order_relaxed);
    if (c >= 0) return c;
#if defined(MARCH_FDWAIT_KQUEUE) || defined(MARCH_FDWAIT_EPOLL)
    const char *v = getenv("MARCH_SCHED_POLLS_IO");
    c = !(v && strcmp(v, "0") == 0);
#else
    c = 0;
#endif
    atomic_store_explicit(&cached, c, memory_order_relaxed);
    return c;
}

/* Wake the scheduler asleep in sched_io_poll_idle. */
static void fdwait_poke(void) {
    const int pfd = __atomic_load_n(&g_fdwait_fd, __ATOMIC_ACQUIRE);
    if (pfd < 0) return;
#if defined(MARCH_FDWAIT_KQUEUE)
    struct kevent uev;
    EV_SET(&uev, FDWAIT_POKE_IDENT, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
    (void)kevent(pfd, &uev, 1, NULL, 0, NULL);
#elif defined(MARCH_FDWAIT_EPOLL)
    if (g_fdwait_pokefd >= 0) {
        uint64_t one = 1;
        ssize_t w = write(g_fdwait_pokefd, &one, sizeof one);
        (void)w;   /* EAGAIN: the counter is full, so it is ready anyway */
    }
#endif
}

/* What the last idle poll collected, for sched_io_poll_dispatch. */
static _Thread_local int tl_io_fds[FDWAIT_BATCH], tl_io_writes[FDWAIT_BATCH];
static _Thread_local int tl_io_n = 0;
static _Thread_local uint64_t tl_io_last_ns = 0;

/* Wait on the poll fd, as idle_wait waits on g_idle_cv: up to 1 ms, or up
 * to SCHED_DOZE_MAX_NS when dozing.  0 (the caller waits on g_idle_cv
 * instead) when there is no poll fd yet or another scheduler is polling.
 * A kick reaches this wait through fdwait_poke, which is sticky. */
static int sched_io_poll_idle(int sched_id, int want_doze) {
    const int pfd = __atomic_load_n(&g_fdwait_fd, __ATOMIC_ACQUIRE);
    if (pfd < 0) return 0;
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_io_poll_owner, &expected, 1,
                                                 memory_order_seq_cst,
                                                 memory_order_relaxed))
        return 0;
    atomic_fetch_add_explicit(&g_idle_waiters, 1, memory_order_seq_cst);
    if (want_doze) atomic_fetch_add_explicit(&g_sched_dozers, 1, memory_order_seq_cst);
    int pending = idle_wait_pending(sched_id);
    int n = 0, poked = 0;
    if (!pending) {
        long wait_ns = (want_doze && !any_sched_busy()) ? SCHED_DOZE_MAX_NS : 1000000L;
        (void)fdwait_collect(pfd, wait_ns, tl_io_fds, tl_io_writes, &n, &poked);
    }
    if (want_doze) atomic_fetch_sub_explicit(&g_sched_dozers, 1, memory_order_seq_cst);
    atomic_fetch_sub_explicit(&g_idle_waiters, 1, memory_order_seq_cst);
    atomic_store_explicit(&g_io_poll_owner, 0, memory_order_seq_cst);
#if defined(MARCH_FDWAIT_EPOLL)
    if (poked && g_fdwait_pokefd >= 0) {
        uint64_t v;
        ssize_t r = read(g_fdwait_pokefd, &v, sizeof v);   /* level: drain it */
        (void)r;
    }
#endif
    tl_io_n = n;
    return 1;
}

/* Deliver what sched_io_poll_idle collected; called back online. */
static void sched_io_poll_dispatch(void) {
    int n = tl_io_n;
    if (n <= 0) return;
    tl_io_n = 0;
    tl_idle_wake_keep = 1;   /* the first one we wake, we run */
    fdwait_dispatch(tl_io_fds, tl_io_writes, n);
    tl_idle_wake_keep = 0;
}

/* A busy scheduler's look at the poll fd, without waiting, at most every
 * FDWAIT_BUSY_POLL_NS: nobody else may be idle to poll. */
static void sched_io_poll_busy(void) {
    uint64_t now = march_mono_ns();
    if (now - tl_io_last_ns < FDWAIT_BUSY_POLL_NS) return;
    tl_io_last_ns = now;
    const int pfd = __atomic_load_n(&g_fdwait_fd, __ATOMIC_ACQUIRE);
    if (pfd < 0) return;
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_io_poll_owner, &expected, 1,
                                                 memory_order_seq_cst,
                                                 memory_order_relaxed))
        return;   /* someone is polling already */
    int fds[FDWAIT_BATCH], writes[FDWAIT_BATCH], n = 0, poked = 0;
    (void)fdwait_collect(pfd, 0, fds, writes, &n, &poked);
    atomic_store_explicit(&g_io_poll_owner, 0, memory_order_seq_cst);
#if defined(MARCH_FDWAIT_EPOLL)
    if (poked && g_fdwait_pokefd >= 0) {
        uint64_t v;
        ssize_t r = read(g_fdwait_pokefd, &v, sizeof v);
        (void)r;
    }
#endif
    fdwait_dispatch(fds, writes, n);
}

/* The fdwait poller: one detached thread, started with the poller fd, that
 * blocks on it and wakes a waiter the moment its fd fires.  Without it the
 * only drain is the preempt daemon's, once a quantum: every park on a socket
 * cost up to MARCH_QUANTUM_US (1 ms) of wake latency, which made a database
 * round trip of ~0.1 ms take ~1-2 ms per message received.  The daemon's
 * drain stays as a backstop (if this thread could not be started, or between
 * its wake-ups); both drain the same one-shot registrations under
 * g_fdwait_mu, so an event is delivered once whichever thread reads it. */
static void *fdwait_poller_main(void *arg) {
    (void)arg;
    /* No signal is meant for this thread (the preempt tick is pthread_kill'd
     * at scheduler threads); keep process-directed ones off it too. */
    sigset_t all;
    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    /* The poller fd may not exist yet: this thread is started just before
     * the first registration takes g_fdwait_mu (fdwait_poller_ensure). */
    pthread_mutex_lock(&g_fdwait_mu);
    int ok = fdwait_open() == 0;
    pthread_mutex_unlock(&g_fdwait_mu);
    if (!ok) return NULL;
    for (;;) fdwait_service_ex(1);
    return NULL;
}

/* Runs on a scheduler's NATIVE stack (march_sched_run_on_sched_stack), never
 * on a green thread's: under ASAN, pthread_create runs with every signal
 * blocked, so when glibc's allocate_stack touched a green-stack page that had
 * not been grown yet, the lazy-growth SIGSEGV could not be delivered and the
 * kernel killed the process with no report, exit 139.  Started from
 * march_sched_wait_fd's green thread (#1451) that took down two-node nodes
 * in the sanitize gate and test_scheduler_fdwait under -fsanitize=address
 * on Linux; resolve_spawn_thread below has the same constraint. */
static void fdwait_poller_spawn(void *arg) {
    (void)arg;
    pthread_attr_t attr;
    pthread_t th;
    if (pthread_attr_init(&attr) != 0) return;
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 64 * 1024);
    (void)pthread_create(&th, &attr, fdwait_poller_main, NULL);  /* best effort */
    pthread_attr_destroy(&attr);
}

/* Start the poller thread once per process, from the first green thread to
 * wait on an fd.  Called WITHOUT g_fdwait_mu: the spawn yields to the
 * scheduler, and this green thread may resume on another OS thread, which
 * must not then unlock a mutex taken on the first.  The caller has not
 * registered yet, so nothing can wake it during the yield; if the thread
 * cannot be started, the preempt daemon's drain still delivers every wake. */
static _Atomic int g_fdwait_poller_started = 0;
static void fdwait_poller_ensure(void) {
    if (atomic_load_explicit(&g_fdwait_poller_started, memory_order_acquire)) return;
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_fdwait_poller_started, &expected, 1)) return;
    if (sched_polls_io()) {
        /* No poller thread: the schedulers poll (see "Schedulers poll for
         * I/O").  The poll fd must exist before the first registration. */
        pthread_mutex_lock(&g_fdwait_mu);
        (void)fdwait_open();
        pthread_mutex_unlock(&g_fdwait_mu);
        return;
    }
    march_sched_run_on_sched_stack(fdwait_poller_spawn, NULL);
}

/* How often a blocking wait looks for a cancellation (march_sched_fdwait_cancel
 * has no green thread to wake there). */
#define FDWAIT_CANCEL_POLL_MS 100

/* Descriptors a handle box owns (march_sched_fdwait_own): the only ones a
 * cancellation can ever name.  A blocking wait polls in FDWAIT_CANCEL_POLL_MS
 * slices only for those; every other off-scheduler wait (the pooled HTTP
 * server's conn_wait, a blocking WebSocket read) keeps one poll for its whole
 * timeout, as before cancellation existed.  Indexed by fd, read without a
 * lock; a descriptor at or above the table size is treated as owned (sliced),
 * which is only slower, never wrong. */
#define FDWAIT_OWNED_MAX 65536
static _Atomic unsigned char g_fdwait_owned[FDWAIT_OWNED_MAX];

void march_sched_fdwait_own(int fd, int owned) {
    if (fd >= 0 && fd < FDWAIT_OWNED_MAX)
        atomic_store_explicit(&g_fdwait_owned[fd], owned ? 1 : 0, memory_order_release);
}

static int fdwait_sliced(int fd) {
    if (fd < 0) return 0;
    if (fd >= FDWAIT_OWNED_MAX) return 1;
    return atomic_load_explicit(&g_fdwait_owned[fd], memory_order_acquire) != 0;
}

static int fdwait_blocking(int fd, int want_write, int64_t deadline_ms) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = want_write ? POLLOUT : POLLIN;
    pfd.revents = 0;
    int rc;
    const int sliced = fdwait_sliced(fd);
    for (;;) {
        if (fdwait_is_cancelled_locked(fd)) { errno = ECANCELED; return MARCH_FDWAIT_ERROR; }
        int ms = sliced ? FDWAIT_CANCEL_POLL_MS : -1;
        int last = !sliced;
        if (deadline_ms > 0) {
            int64_t rem = deadline_ms - march_now_ms();
            if (rem <= 0) return MARCH_FDWAIT_TIMEOUT;
            if (!sliced) ms = rem > INT_MAX ? INT_MAX : (int)rem;
            else if (rem <= ms) { ms = (int)rem; last = 1; }
        }
        rc = poll(&pfd, 1, ms);
        if (rc < 0 && errno == EINTR) continue;
        if (rc == 0 && !last) continue;      /* a slice, not the deadline */
        break;
    }
    if (rc < 0) return MARCH_FDWAIT_ERROR;
    return rc == 0 ? MARCH_FDWAIT_TIMEOUT : MARCH_FDWAIT_READY;
}

/* noinline: contains a swapcontext-capable call (march_sched_park_self_until);
 * see march_sched_yield's migration-barrier rationale. */
static int sched_wait_fd(int fd, int want_write, int64_t deadline_ms, int probe);

__attribute__((noinline))
int march_sched_wait_fd(int fd, int want_write, int64_t deadline_ms) {
    return sched_wait_fd(fd, want_write, deadline_ms, 1);
}

__attribute__((noinline))
int march_sched_wait_fd_unready(int fd, int want_write, int64_t deadline_ms) {
    return sched_wait_fd(fd, want_write, deadline_ms, 0);
}

__attribute__((noinline))
static int sched_wait_fd(int fd, int want_write, int64_t deadline_ms, int probe) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p || !atomic_load_explicit(&g_preempt_active, memory_order_acquire))
        return fdwait_blocking(fd, want_write, deadline_ms);

    /* Ready already (the rest of a message the last recv() did not take, the
     * next message of a pipelined reply, room in the send buffer)?  Then one
     * zero-timeout poll() answers it, without registering and parking.  An
     * error or hangup counts as ready: the caller's syscall reports it.  A
     * cancelled fd still goes through the check below.  Skipped when the
     * caller has just seen the fd not ready (march_sched_wait_fd_unready). */
    if (probe && !fdwait_is_cancelled_locked(fd)) {
        struct pollfd q;
        q.fd = fd; q.events = want_write ? POLLOUT : POLLIN; q.revents = 0;
        if (poll(&q, 1, 0) > 0) return MARCH_FDWAIT_READY;
    }

    fdwait_poller_ensure();

    fdwait_ent ent;
    ent.fd = fd; ent.want_write = want_write; ent.proc = p; ent.done = 0; ent.cancelled = 0;

    pthread_mutex_lock(&g_fdwait_mu);
    if (fdwait_is_cancelled(fd)) {
        pthread_mutex_unlock(&g_fdwait_mu);
        march_errno_set(ECANCELED);
        return MARCH_FDWAIT_ERROR;
    }
    if (fdwait_open() < 0) {
        pthread_mutex_unlock(&g_fdwait_mu);
        return fdwait_blocking(fd, want_write, deadline_ms);
    }
    if (fdwait_insert(&ent) < 0) {
        int saved = errno;
        pthread_mutex_unlock(&g_fdwait_mu);
        errno = saved;
        return MARCH_FDWAIT_ERROR;
    }
    if (fdwait_arm_fd(fd) < 0) {
        int saved = errno;
        fdwait_remove(&ent);
        pthread_mutex_unlock(&g_fdwait_mu);
        errno = saved;
        return MARCH_FDWAIT_ERROR;
    }
    pthread_mutex_unlock(&g_fdwait_mu);

    /* About to park, maybe for hours (an idle WebSocket): give back the
     * stack pages below this frame (rate-limited; see stack_trim_idle). */
    stack_trim_idle(p, 0);

    int result;
    for (;;) {
        int64_t chunk = march_now_ms() + 60000;
        int64_t until = (deadline_ms > 0 && deadline_ms < chunk) ? deadline_ms : chunk;
        (void)march_sched_park_self_until(until);
        pthread_mutex_lock(&g_fdwait_mu);
        if (ent.done) { result = ent.cancelled ? MARCH_FDWAIT_ERROR : MARCH_FDWAIT_READY; break; }
        if (deadline_ms > 0 && march_now_ms() >= deadline_ms) { result = MARCH_FDWAIT_TIMEOUT; break; }
        pthread_mutex_unlock(&g_fdwait_mu);
        stack_trim_idle(p, 1);         /* a full chunk idle: trim regardless */
    }
    fdwait_remove(&ent);           /* still under g_fdwait_mu */
    pthread_mutex_unlock(&g_fdwait_mu);
    if (ent.cancelled) march_errno_set(ECANCELED);
    return result;
}

/* noinline is the point: see the declaration in march_scheduler.h. */
__attribute__((noinline))
int march_errno_now(void) {
    return errno;
}

/* noinline for the same reason as march_errno_now: the write must resolve the
 * errno address on the thread running now, not on the one that parked. */
__attribute__((noinline))
void march_errno_set(int e) {
    errno = e;
}

/* march_sched_wait_fd over up to four fds: one entry per fd, one park.
 * Returns index+1 of a ready fd, 0 on timeout, -1 on error. */
__attribute__((noinline))
static int sched_wait_fds(const int *fds, int n, int64_t deadline_ms, int stoppable) {
    if (n <= 0 || n > 4) { errno = EINVAL; return MARCH_FDWAIT_ERROR; }
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (!p || !atomic_load_explicit(&g_preempt_active, memory_order_acquire)) {
        struct pollfd pfds[4];
        for (int i = 0; i < n; i++) { pfds[i].fd = fds[i]; pfds[i].events = POLLIN; pfds[i].revents = 0; }
        int rc;
        int sliced = 0;
        for (int i = 0; i < n; i++) sliced |= fdwait_sliced(fds[i]);
        for (;;) {
            for (int i = 0; i < n; i++)
                if (fdwait_is_cancelled_locked(fds[i])) { errno = ECANCELED; return MARCH_FDWAIT_ERROR; }
            int ms = sliced ? FDWAIT_CANCEL_POLL_MS : -1;
            int last = !sliced;
            if (deadline_ms > 0) {
                int64_t rem = deadline_ms - march_now_ms();
                if (rem <= 0) return MARCH_FDWAIT_TIMEOUT;
                if (!sliced) ms = rem > INT_MAX ? INT_MAX : (int)rem;
                else if (rem <= ms) { ms = (int)rem; last = 1; }
            }
            rc = poll(pfds, (nfds_t)n, ms);
            if (rc < 0 && errno == EINTR) continue;
            if (rc == 0 && !last) continue;
            break;
        }
        if (rc < 0) return MARCH_FDWAIT_ERROR;
        if (rc == 0) return MARCH_FDWAIT_TIMEOUT;
        for (int i = 0; i < n; i++) if (pfds[i].revents) return i + 1;
        return MARCH_FDWAIT_TIMEOUT;
    }

    if (stoppable && atomic_load_explicit(&p->stop_requested, memory_order_acquire)) {
        march_errno_set(ECANCELED);
        return MARCH_FDWAIT_ERROR;
    }
    fdwait_poller_ensure();

    fdwait_ent ents[4];
    pthread_mutex_lock(&g_fdwait_mu);
    for (int i = 0; i < n; i++) {
        if (fdwait_is_cancelled(fds[i])) {
            pthread_mutex_unlock(&g_fdwait_mu);
            march_errno_set(ECANCELED);
            return MARCH_FDWAIT_ERROR;
        }
    }
    if (fdwait_open() < 0) {
        pthread_mutex_unlock(&g_fdwait_mu);
        errno = ENOSYS;
        return MARCH_FDWAIT_ERROR;
    }
    for (int i = 0; i < n; i++) {
        ents[i].fd = fds[i]; ents[i].want_write = 0; ents[i].proc = p; ents[i].done = 0;
        ents[i].cancelled = 0;
        int bad = fdwait_insert(&ents[i]) < 0;
        if (bad || fdwait_arm_fd(fds[i]) < 0) {
            int saved = errno;
            for (int j = 0; j < i + !bad; j++) fdwait_remove(&ents[j]);
            pthread_mutex_unlock(&g_fdwait_mu);
            errno = saved;
            return MARCH_FDWAIT_ERROR;
        }
    }
    pthread_mutex_unlock(&g_fdwait_mu);

    int result;
    for (;;) {
        int64_t chunk = march_now_ms() + 60000;
        int64_t until = (deadline_ms > 0 && deadline_ms < chunk) ? deadline_ms : chunk;
        (void)march_sched_park_self_until(until);
        pthread_mutex_lock(&g_fdwait_mu);
        result = MARCH_FDWAIT_TIMEOUT;
        for (int i = 0; i < n; i++) if (ents[i].done) { result = i + 1; break; }
        if (result > 0) break;
        if (stoppable && atomic_load_explicit(&p->stop_requested, memory_order_acquire)) {
            ents[0].cancelled = 1;
            break;
        }
        if (deadline_ms > 0 && march_now_ms() >= deadline_ms) break;
        pthread_mutex_unlock(&g_fdwait_mu);
    }
    int cancelled = 0;
    for (int i = 0; i < n; i++) cancelled |= ents[i].cancelled;
    for (int i = 0; i < n; i++) fdwait_remove(&ents[i]);   /* still under g_fdwait_mu */
    pthread_mutex_unlock(&g_fdwait_mu);
    if (cancelled) { march_errno_set(ECANCELED); return MARCH_FDWAIT_ERROR; }
    return result;
}

int march_sched_wait_fds(const int *fds, int n, int64_t deadline_ms) {
    return sched_wait_fds(fds, n, deadline_ms, 0);
}
int march_sched_wait_fds_or_stop(const int *fds, int n, int64_t deadline_ms) {
    return sched_wait_fds(fds, n, deadline_ms, 1);
}

/* ── getaddrinfo on a helper thread ─────────────────────────────────────── */

#include <netdb.h>

typedef struct {
    const char            *host, *port;
    const struct addrinfo *hints;
    struct addrinfo       *res;
    int                    rc;
    march_proc            *proc;
    _Atomic int            done;    /* result is in; the caller may read it */
    _Atomic int            woke;    /* the wake has been issued; the caller may leave */
} resolve_req;

static void *resolve_thread(void *arg) {
    resolve_req *q = (resolve_req *)arg;
    const char *delay = getenv("MARCH_TEST_RESOLVE_DELAY_MS");   /* test hook */
    if (delay && atoi(delay) > 0) {
        struct timespec ts = { atoi(delay) / 1000, (long)(atoi(delay) % 1000) * 1000000L };
        nanosleep(&ts, NULL);
    }
    q->rc = getaddrinfo(q->host, q->port, q->hints, &q->res);
    /* The request lives on the caller's green-thread stack.  After `done`
     * the caller may read the result, but it must not LEAVE (and let the
     * frame and, later, the proc go) until the wake has been issued: `proc`
     * is copied out first and `woke` is the caller's permission to go. */
    march_proc *p = q->proc;
    atomic_store_explicit(&q->done, 1, memory_order_release);
    march_sched_wake(p);
    atomic_store_explicit(&q->woke, 1, memory_order_release);
    return NULL;
}

typedef struct {
    resolve_req *q;
    int          created;
} resolve_spawn;

/* Start the detached resolve_thread for s->q; s->created = 1 on success.
 * Runs on the scheduler's NATIVE stack (march_sched_run_on_sched_stack),
 * never on the calling green thread's.  Under ASAN, pthread_create runs with
 * every signal blocked, so when glibc's allocate_stack (calloc in
 * allocate_dtv) touched a green-stack page that had not been grown yet, the
 * lazy-growth SIGSEGV could not be delivered and the kernel killed the
 * process -- no report, exit 139 (test/test_scheduler_fdwait.c's resolver
 * case under -fsanitize=address, Linux arm64; same failure as the blocking-FFI
 * pool, specs/progress/2026-10-12-asan-getaddrinfo-helper-thread-spawn.md). */
static void resolve_spawn_thread(void *arg) {
    resolve_spawn *s = (resolve_spawn *)arg;
    pthread_t t;
    pthread_attr_t attr;
    s->created = 0;
    if (pthread_attr_init(&attr) != 0) return;
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    s->created = pthread_create(&t, &attr, resolve_thread, s->q) == 0;
    pthread_attr_destroy(&attr);
}

int march_sched_getaddrinfo(const char *host, const char *port,
                            const struct addrinfo *hints, struct addrinfo **res) {
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (p && atomic_load_explicit(&g_preempt_active, memory_order_acquire)) {
        resolve_req q;
        q.host = host; q.port = port; q.hints = hints; q.res = NULL; q.rc = 0; q.proc = p;
        atomic_store(&q.done, 0); atomic_store(&q.woke, 0);
        /* Both live on this green thread's stack, which stays put (and this
         * proc unresumable) until the spawn has returned.  The helper may
         * finish first: its wake lands as a permit the park below consumes. */
        resolve_spawn s = { &q, 0 };
        march_sched_run_on_sched_stack(resolve_spawn_thread, &s);
        if (s.created) {
            /* Park until the result is in (the wake permit covers a wake that
             * lands before the park), then until the wake has been issued. */
            while (!atomic_load_explicit(&q.done, memory_order_acquire))
                (void)march_sched_park_self_until(march_now_ms() + 1000);
            while (!atomic_load_explicit(&q.woke, memory_order_acquire))
                march_sched_yield();
            *res = q.res;
            return q.rc;
        }
    }
    /* No scheduler (or no helper): the plain call, with the preemption
     * signal masked -- getaddrinfo is not async-signal-safe on macOS. */
    sigset_t block, saved;
    sigemptyset(&block);
    sigaddset(&block, march_preempt_signal());
    pthread_sigmask(SIG_BLOCK, &block, &saved);
    int rc = getaddrinfo(host, port, hints, res);
    pthread_sigmask(SIG_SETMASK, &saved, NULL);
    return rc;
}

/* ── pthread_join on a helper thread ─────────────────────────────────── */

typedef struct {
    pthread_t     *threads;
    int            n;
    march_proc    *proc;
    _Atomic int    done;    /* every thread has been joined */
    _Atomic int    woke;    /* the wake has been issued; the caller may leave */
} join_req;

static void *join_thread(void *arg) {
    join_req *q = (join_req *)arg;
    for (int i = 0; i < q->n; i++)
        pthread_join(q->threads[i], NULL);
    /* Same hand-off as resolve_thread: the request lives on the caller's
     * green-thread stack, which it must not leave before the wake. */
    march_proc *p = q->proc;
    atomic_store_explicit(&q->done, 1, memory_order_release);
    march_sched_wake(p);
    atomic_store_explicit(&q->woke, 1, memory_order_release);
    return NULL;
}

typedef struct {
    join_req *q;
    int       created;
} join_spawn;

/* Start the detached join_thread, on the scheduler's native stack for the
 * reason given at resolve_spawn_thread. */
static void join_spawn_thread(void *arg) {
    join_spawn *s = (join_spawn *)arg;
    pthread_t t;
    pthread_attr_t attr;
    s->created = 0;
    if (pthread_attr_init(&attr) != 0) return;
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    s->created = pthread_create(&t, &attr, join_thread, s->q) == 0;
    pthread_attr_destroy(&attr);
}

void march_sched_join_threads(pthread_t *threads, int n) {
    if (n <= 0) return;
    march_proc *p = tl_sched ? tl_sched->current : NULL;
    if (p && atomic_load_explicit(&g_preempt_active, memory_order_acquire)) {
        join_req q;
        q.threads = threads; q.n = n; q.proc = p;
        atomic_store(&q.done, 0); atomic_store(&q.woke, 0);
        join_spawn s = { &q, 0 };
        march_sched_run_on_sched_stack(join_spawn_thread, &s);
        if (s.created) {
            while (!atomic_load_explicit(&q.done, memory_order_acquire))
                (void)march_sched_park_self_until(march_now_ms() + 1000);
            while (!atomic_load_explicit(&q.woke, memory_order_acquire))
                march_sched_yield();
            return;
        }
    }
    /* No scheduler (or no helper): join here.  This holds the OS thread, so
     * leave QSBR mode for the wait, or a scheduler thread's last quiescent
     * announcement pins the reclaim epoch (see march_reclaim_block_begin). */
    int switched = march_reclaim_block_begin();
    for (int i = 0; i < n; i++)
        pthread_join(threads[i], NULL);
    march_reclaim_block_end(switched);
}

/* Doze until the earliest timer deadline (at most PD_DOZE_MAX_MS) or a kick;
 * see "Preemption-daemon doze". */
static void pd_doze(void) {
    pthread_once(&g_pd_cv_once, pd_cv_init);
    atomic_store_explicit(&g_coarse_ms, 0, memory_order_relaxed);
    atomic_store_explicit(&g_pd_dozing, 1, memory_order_seq_cst);
    int64_t now  = march_now_ms();
    int64_t wake = now + PD_DOZE_MAX_MS;
    pthread_mutex_lock(&g_timer_mu);
    if (g_timer_len > 0 && g_timer_heap[0].deadline_ms < wake)
        wake = g_timer_heap[0].deadline_ms;
    atomic_store_explicit(&g_pd_wake_ms, wake, memory_order_relaxed);
    pthread_mutex_unlock(&g_timer_mu);

    pthread_mutex_lock(&g_pd_mu);
    int may_wait = !g_pd_kicked && wake > now && !any_sched_busy()
            && atomic_load_explicit(&g_preempt_active, memory_order_acquire);
#if defined(__APPLE__)
    if (g_pd_kq >= 0) {
        /* Unlocked wait: a kick from here on is in the kqueue (see above). */
        g_pd_kicked = 0;
        pthread_mutex_unlock(&g_pd_mu);
        if (may_wait) {
            /* Milliseconds (the default unit), rounded up: [wake] is a
             * march_now_ms value, reached at wake * 1e6 ns. */
            int64_t ms = (wake * 1000000 - (int64_t)march_mono_ns() + 999999) / 1000000;
            if (ms < 1) ms = 1;
            struct kevent ch, evs[2];
            EV_SET(&ch, PD_TIMER_IDENT, EVFILT_TIMER, EV_ADD | EV_ONESHOT,
                   NOTE_CRITICAL, ms, NULL);
            int n = kevent(g_pd_kq, &ch, 1, evs, 2, NULL);
            int fired = 0;
            for (int i = 0; i < n; i++)
                if (evs[i].filter == EVFILT_TIMER) fired = 1;
            if (!fired) {   /* drop it, or it ends the next doze early */
                EV_SET(&ch, PD_TIMER_IDENT, EVFILT_TIMER, EV_DELETE, 0, 0, NULL);
                (void)kevent(g_pd_kq, &ch, 1, NULL, 0, NULL);
            }
            /* The kick that ended it, if one did, has been read. */
            pthread_mutex_lock(&g_pd_mu);
            g_pd_kicked = 0;
            pthread_mutex_unlock(&g_pd_mu);
        }
        atomic_store_explicit(&g_pd_dozing, 0, memory_order_seq_cst);
        return;
    }
#endif
    if (may_wait) {
        struct timespec deadline;
        clock_gettime(g_pd_cv_monotonic ? CLOCK_MONOTONIC : CLOCK_REALTIME, &deadline);
        int64_t ms = wake - now;
        deadline.tv_sec  += ms / 1000;
        deadline.tv_nsec += (long)(ms % 1000) * 1000000L;
        if (deadline.tv_nsec >= 1000000000L) {
            deadline.tv_sec  += 1;
            deadline.tv_nsec -= 1000000000L;
        }
        int rc = 0;
        while (!g_pd_kicked && rc != ETIMEDOUT)
            rc = pthread_cond_timedwait(&g_pd_cv, &g_pd_mu, &deadline);
    }
    g_pd_kicked = 0;
    pthread_mutex_unlock(&g_pd_mu);
    atomic_store_explicit(&g_pd_dozing, 0, memory_order_seq_cst);
}

static void *preempt_daemon(void *arg) {
    (void)arg;
    const int signo = march_preempt_signal();
    struct timespec ts;
    ts.tv_sec  = 0;
    ts.tv_nsec = (long)MARCH_QUANTUM_US * 1000L;   /* µs → ns */
    int idle_ticks = 0;   /* ticks in a row with no scheduler running a proc */

    while (atomic_load_explicit(&g_preempt_active, memory_order_acquire)) {
        if (idle_ticks >= PD_DOZE_AFTER_TICKS)
            pd_doze();
        else
            nanosleep(&ts, NULL);   /* sleeps until MARCH_QUANTUM_US has elapsed */
        atomic_store_explicit(&g_coarse_ms, march_now_ms(), memory_order_relaxed);

        if (!atomic_load_explicit(&g_preempt_active, memory_order_acquire))
            break;

        /* Signal every active scheduler thread that is running a green
         * thread.  An idle one has no quantum to end, and since
         * march_preempt_request is shared, its tick would preempt the busy
         * schedulers instead (see march_scheduler.busy).  Under the mutex, so
         * a worker seen running is still there for the kill. */
        pthread_mutex_lock(&g_preempt_kill_mu);
        for (int i = 0; i < g_num_scheds; i++) {
            if (atomic_load_explicit(&g_scheds[i].running, memory_order_acquire)
                    && atomic_load_explicit(&g_scheds[i].busy, memory_order_relaxed)
                    && g_scheds[i].thread) {
                /* Signal only on the 0 -> 1 transition.  Still 1 means the
                 * previous tick has not been handled yet, and a second kill
                 * would coalesce into it anyway.  This pairs every kill with
                 * exactly one flag consumption; the naive "store 1, kill"
                 * let a LATE handler for tick N consume tick N+1's flag
                 * (stored, not yet sent), so N+1's own delivery found no
                 * flag and was chained to the host (Linux, under full-suite
                 * load). */
                if (!atomic_exchange_explicit(&g_scheds[i].preempt_tick, 1,
                                              memory_order_acq_rel)) {
#ifdef MARCH_TEST_PREEMPT_KILL_DELAY_US
                    /* test_scheduler_exit_kill.c: room for the worker to exit. */
                    struct timespec gap = { 0, MARCH_TEST_PREEMPT_KILL_DELAY_US * 1000L };
                    nanosleep(&gap, NULL);
#endif
                    pthread_kill(g_scheds[i].thread, signo);
                }
            }
        }
        pthread_mutex_unlock(&g_preempt_kill_mu);

        timer_service(march_now_ms());
        fdwait_service();
        /* Free retired procs whose grace period has passed.  From here, not
         * only from the retire path, so a node that stops churning still
         * returns everything. */
        march_reclaim_poll();
        /* The same test pd_doze makes, so it never returns at once while
         * this counts the process as idle (which would spin). */
        idle_ticks = any_sched_busy() ? 0
                   : (idle_ticks < PD_DOZE_AFTER_TICKS ? idle_ticks + 1 : idle_ticks);
    }
    return NULL;
}

void march_sched_preempt_start(void) {
    /* Install the preemption handler process-wide, saving whatever was there
     * so a host's handler is chained to (see march_preempt_signal_handler)
     * and restored by march_sched_preempt_stop. */
    const int signo = march_preempt_signal();
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = march_preempt_signal_handler;
    sigemptyset(&sa.sa_mask);
    /* SA_ONSTACK: deliver on the per-thread alternate signal stack.  Scheduler
     * threads run green threads on lazily-grown, guard-page-protected stacks; a
     * green thread's SP can sit right above a PROT_NONE guard page.  Without
     * SA_ONSTACK the kernel pushes the (large, FP-bearing) signal frame onto
     * that green stack, faulting into the guard page during signal delivery —
     * an unrecoverable crash on glibc/Linux (macOS masks it by mapping the
     * frame differently).  Delivering on the alt stack (set up per thread in
     * sched_loop) keeps preemption off the green stack. */
    sa.sa_flags = SA_SIGINFO | SA_RESTART | SA_ONSTACK;
    struct sigaction prev;
    if (sigaction(signo, &sa, &prev) != 0) {
        perror("march_sched: sigaction(preemption signal)");
        return;   /* preemption unavailable but scheduler still works */
    }
    /* Chainable only if it is a real handler and not ours (a start without a
     * matching stop would otherwise chain to itself forever). */
    int chainable =
        (prev.sa_flags & SA_SIGINFO)
            ? (prev.sa_sigaction != NULL
               && prev.sa_sigaction != march_preempt_signal_handler)
            : (prev.sa_handler != SIG_DFL && prev.sa_handler != SIG_IGN);
    if (!((prev.sa_flags & SA_SIGINFO)
          && prev.sa_sigaction == march_preempt_signal_handler)) {
        g_prev_preempt_sa = prev;   /* keep the real previous one for restore */
        g_prev_preempt_saved = 1;
        atomic_store_explicit(&g_prev_preempt_valid, chainable, memory_order_release);
    }

    /* A flag left at 1 by a previous run (its delivery consumed by stop's
     * drain, or its thread gone) would make the daemon skip that scheduler
     * forever; start every scheduler at "nothing outstanding". */
    for (int i = 0; i < MARCH_MAX_SCHEDULERS + 1; i++)
        atomic_store_explicit(&g_scheds[i].preempt_tick, 0, memory_order_relaxed);
    atomic_store_explicit(&g_preempt_active, 1, memory_order_release);
    if (pthread_create(&g_preempt_thread, NULL, preempt_daemon, NULL) != 0) {
        perror("march_sched: pthread_create (preempt daemon)");
        atomic_store_explicit(&g_preempt_active, 0, memory_order_relaxed);
    }
}

void march_sched_preempt_stop(void) {
    if (!atomic_load_explicit(&g_preempt_active, memory_order_acquire))
        return;
    atomic_store_explicit(&g_preempt_active, 0, memory_order_release);
    /* Wake the daemon so it does not sleep through the entire remaining
     * quantum.  Flagged, so the handler does not mistake it for a host's. */
    atomic_store_explicit(&g_daemon_wake, 1, memory_order_relaxed);
    pthread_kill(g_preempt_thread, march_preempt_signal());
    pd_kick();   /* a dozing daemon waits on g_pd_cv, which no signal ends */
    pthread_join(g_preempt_thread, NULL);
    /* Give the signal back to whoever had it before preemption started.
     * The previous disposition is usually SIG_DFL, which for SIGUSR1
     * TERMINATES, so a tick still pending on this thread would kill the
     * process once delivered under it.  DEFENSIVE: no path we know of leaves
     * one pending -- swapcontext restores the scheduler context's unblocked
     * mask, and a tick sent before the daemon was joined is delivered on the
     * join's return -- and a test that masks the signal inside a green thread
     * cannot reach this (tried: removing the drain stayed green).  Kept as a
     * cheap guard: mask it, consume one pending delivery, restore, unmask.
     * (A host's process-directed signal pending at this exact instant would
     * be consumed too; the window is the few instructions below.) */
    if (g_prev_preempt_saved) {
        const int signo = march_preempt_signal();
        sigset_t blk, old, pend;
        sigemptyset(&blk);
        sigaddset(&blk, signo);
        pthread_sigmask(SIG_BLOCK, &blk, &old);
        if (sigpending(&pend) == 0 && sigismember(&pend, signo)) {
            int got;
            sigwait(&blk, &got);
        }
        atomic_store_explicit(&g_prev_preempt_valid, 0, memory_order_release);
        sigaction(signo, &g_prev_preempt_sa, NULL);
        g_prev_preempt_saved = 0;
        pthread_sigmask(SIG_SETMASK, &old, NULL);
    }
}

/* ── Phase 5B: cancellation tokens ──────────────────────────────────── */

/* march_cancel_token_new lives in march_runtime.c: the token is a
 * march_alloc'd cell (see the struct's comment in march_scheduler.h). */

void march_cancel_token_cancel(march_cancel_token *tok) {
    if (!tok) return;
    atomic_store_explicit(&tok->cancelled, 1, memory_order_release);
}

int64_t march_cancel_token_is_cancelled(march_cancel_token *tok) {
    if (!tok) return 0;
    return (int64_t)atomic_load_explicit(&tok->cancelled, memory_order_acquire);
}

void march_cancel_token_ref(march_cancel_token *tok) {
    if (!tok) return;
    march_incrc(tok);
}

void march_cancel_token_unref(march_cancel_token *tok) {
    if (!tok) return;
    march_decrc(tok);
}

/*
 * Cancel-aware process descriptor extension.
 *
 * We store the cancel token pointer in the proc's arg field is not possible
 * (arg is already used for the user function's argument).  Instead, we use a
 * thin wrapper: the real fn/arg are stored in a heap-allocated
 * march_cancel_wrap, which is passed as the arg to a trampoline.
 */
typedef struct {
    void               (*user_fn)(void *);
    void                *user_arg;
    march_cancel_token  *token;
} march_cancel_wrap;

static void cancel_trampoline(void *raw) {
    march_cancel_wrap *w = (march_cancel_wrap *)raw;
    void (*user_fn)(void *) = w->user_fn;
    void  *user_arg         = w->user_arg;
    march_cancel_token *tok = w->token;
    free(w);   /* wrapper no longer needed after we've unpacked it */

    /* Check immediately before starting — the scope may have already been
     * cancelled between spawn time and first execution.  This is the token's
     * only reader, so the wrap's reference is released right here: it used
     * to be released after user_fn returned, but the compiled user_fn
     * (march_thunk_trampoline) ends in march_sched_exit() and never returns,
     * so every task_spawn_with_cancel leaked one reference to its token. */
    int cancelled = tok && march_cancel_token_is_cancelled(tok);
    if (tok) march_cancel_token_unref(tok);
    if (cancelled) return;

    user_fn(user_arg);
}

march_proc *march_sched_spawn_with_cancel(void (*fn)(void *), void *arg,
                                          march_cancel_token *tok) {
    march_cancel_wrap *w = (march_cancel_wrap *)malloc(sizeof(march_cancel_wrap));
    if (!w) {
        fputs("march_sched_spawn_with_cancel: OOM\n", stderr);
        return NULL;
    }
    w->user_fn  = fn;
    w->user_arg = arg;
    w->token    = tok;
    if (tok) march_cancel_token_ref(tok);   /* wrap holds a reference */

    return march_sched_spawn(cancel_trampoline, w);
}

#include "march_runtime.h"
#include "march_scheduler.h"
#include "march_dispatch.h"
#include "march_monitor_registry.h"
#include "march_observe.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <inttypes.h>
#include <math.h>
#include <ctype.h>
#include <stdatomic.h>
#define MARCH_ALLOC_DEFINE_SHIMS   /* the one TU that defines march_free_any / march_realloc_any */
#include "march_alloc.h"   /* march_obj_malloc; free()/realloc() routing when mimalloc is on */

/* Defined next to march_actor_broadcast_migrate; used by the actor receive
 * loop and march_actor_msg_dispose, both of which precede it in this file. */
static void migrate_msg_free(void *mm);
#include <pthread.h>
#include <sys/stat.h>
#include <time.h>
#include <sys/time.h>
#include <sys/resource.h>
#include <errno.h>
#include <dirent.h>
#include <unistd.h>
#include <fcntl.h>
#include <setjmp.h>
#ifdef MARCH_UNWIND_PADS
#include <unwind.h>
#if defined(__SANITIZE_ADDRESS__)
#define MARCH_UNWIND_ASAN 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define MARCH_UNWIND_ASAN 1
#endif
#endif
#ifdef MARCH_UNWIND_ASAN
void __asan_handle_no_return(void);
#endif
#endif
#include <sys/uio.h>
#include <poll.h>
#include <sys/wait.h>
#include <signal.h>
#include <netdb.h>
#include <arpa/inet.h>
/* <execinfo.h> (backtrace/backtrace_symbols_fd) is a glibc/BSD/Darwin
 * extension, not POSIX; musl does not ship it, so an unconditional include
 * breaks `march --compile` of the bundled runtime on Alpine and every other
 * musl distro.  glibc defines __GLIBC__ via <features.h>, which the <stdio.h>
 * above has already pulled in, so this test is decided by the time we get
 * here.  On musl the only casualty is the symbolic C backtrace in the opt-in
 * MARCH_DEBUG_OOM forensics below; March's own call-stack backtrace
 * (failure_report) is built from the function table and is
 * unaffected. */
#if !defined(__linux__) || defined(__GLIBC__)
#define MARCH_HAVE_EXECINFO 1
#include <execinfo.h>
#include <dlfcn.h>   /* dladdr: Diagnostics backtrace frame names */
#if defined(__GLIBC__) && !defined(__USE_GNU)
/* glibc declares Dl_info and dladdr only under _GNU_SOURCE, which this
 * runtime does not define (see pipe2 below); the layout is the ABI's. */
typedef struct {
    const char *dli_fname;
    void       *dli_fbase;
    const char *dli_sname;
    void       *dli_saddr;
} Dl_info;
extern int dladdr(const void *addr, Dl_info *info);
#endif
#endif
#include <pthread.h>

/* Optional OOM forensics: set MARCH_DEBUG_OOM=1 to print the requested size
 * and a backtrace when march_alloc/march_string_alloc fail.  A failure with a
 * huge/bogus size is the signature of a corrupted heap value's length header
 * being read as pointer garbage rather than real memory pressure; the
 * backtrace pinpoints which allocation call site observed the corruption.
 * Off by default (no-op, no overhead) so this never affects production
 * behavior unless explicitly enabled for debugging. */
static int march_debug_oom_enabled(void) {
    static int v = -1;
    if (v == -1) {
        const char *e = getenv("MARCH_DEBUG_OOM");
        v = (e && *e && strcmp(e, "0") != 0) ? 1 : 0;
    }
    return v;
}
static void march_debug_report_oom(const char *where, int64_t requested) {
    if (!march_debug_oom_enabled()) return;
    fprintf(stderr, "\n=== march DEBUG OOM in %s ===\n", where);
    fprintf(stderr, "  requested size: %lld (0x%llx)\n",
            (long long)requested, (unsigned long long)requested);
    fprintf(stderr, "  pthread_self:   %p\n", (void *)pthread_self());
#ifdef MARCH_HAVE_EXECINFO
    void *bt[64];
    int n = backtrace(bt, 64);
    fprintf(stderr, "  backtrace (%d frames):\n", n);
    backtrace_symbols_fd(bt, n, 2 /* stderr */);
#else
    fprintf(stderr, "  backtrace:      unavailable (no <execinfo.h> on this libc)\n");
#endif
    fprintf(stderr, "=== end DEBUG OOM ===\n\n");
    fflush(stderr);
}

/* ── GC/RC Tracing (Phase 5) ─────────────────────────────────────────── */
/*
 * Enabled by setting MARCH_TRACE_GC=1 in the environment before running a
 * compiled March binary.  Events are written as newline-delimited JSON to
 * trace/gc/gc.jsonl in the current working directory.
 *
 * Event format:
 *   {"event":"alloc",   "addr":"0x…","size":N,"rc":1,"tag":0,"ts_ns":N}
 *   {"event":"free",    "addr":"0x…","size":0,"rc":0,"tag":N,"ts_ns":N}
 *   {"event":"inc_ref", "addr":"0x…","size":0,"rc":N,"tag":N,"ts_ns":N}
 *   {"event":"dec_ref", "addr":"0x…","size":0,"rc":N,"tag":N,"ts_ns":N}
 *
 * Every event also carries "site":N, the id of the compiled call site that
 * performed it (-1 when none: a release build, or an op the runtime itself
 * made), resolved through trace/gc/sites.json; see march_rc_site below and
 * scripts/gc-trace-report.py, which folds the file into per-object histories.
 * Sending the process SIGUSR2 (SIGUSR1 if preemption was moved onto SIGUSR2)
 * flushes the file so the report can run against a live process.
 */

static FILE            *gc_trace_file  = NULL;
static pthread_mutex_t  gc_trace_mutex = PTHREAD_MUTEX_INITIALIZER;
/* 0 = not yet checked, 1 = enabled, -1 = disabled */
/* Exported (not static) so the compiler's inline refcount fast path
 * (lib/tir/llvm_rc_inline.ml) can read it: 0 = not yet resolved, -1 = off,
 * 1 = on. The fast path only runs when it is -1; anything else takes the
 * out-of-line call, which resolves it and emits trace events. Resolved eagerly
 * in spawn_main_impl so the first refcount op of a program is not the one that
 * pays for it. */
int march_gc_trace_state = 0;
#define gc_trace_state march_gc_trace_state

static void gc_trace_write_sites(void);
static void gc_trace_init_locked(void) {
    if (getenv("MARCH_TRACE_GC") == NULL) { gc_trace_state = -1; return; }
    mkdir("trace",    0755);
    mkdir("trace/gc", 0755);
    gc_trace_file  = fopen("trace/gc/gc.jsonl", "w");
    gc_trace_state = (gc_trace_file != NULL) ? 1 : -1;
    if (gc_trace_state < 0)
        fputs("march: warning: MARCH_TRACE_GC=1 but could not open trace/gc/gc.jsonl\n",
              stderr);
    gc_trace_write_sites();
}

/* Lazy single-check: fast path avoids the mutex once state is known. */
static inline int gc_trace_on(void) {
    if (__builtin_expect(gc_trace_state != 0, 1)) return gc_trace_state > 0;
    pthread_mutex_lock(&gc_trace_mutex);
    if (gc_trace_state == 0) gc_trace_init_locked();
    pthread_mutex_unlock(&gc_trace_mutex);
    return gc_trace_state > 0;
}

/* ── RC trace site ids (--rc-trace) ─────────────────────────────────────
 * A program compiled with `march --rc-trace` brackets every call it makes
 * into the runtime (lib/tir/llvm_rc_trace.ml): it stores a dense site id
 * into march_rc_site (through march_rc_site_set) immediately before the
 * call and stores -1 immediately after it returns, and registers a table
 * naming each id "<fn symbol>#<ordinal>:<callee>" from a module constructor.
 * gc_emit copies the slot into the event's "site" field, so every event a
 * runtime call produces -- a refcount op, a builtin's own allocations, the
 * recursive drop of a freed cell's children -- names the compiled call site
 * that was active, and an event with no compiled call active on the thread
 * (a scheduler thread's housekeeping, exit-time frees) reads -1.  A release
 * build never calls the setter; the slot then stays -1 throughout.
 *
 * Known imprecision: a runtime call that parks its green thread (a blocking
 * receive) lets another task use the OS thread, and that task's bracketing
 * overwrites the slot, so events the parked call makes after it resumes can
 * carry a neighbouring task's site or -1.  Likewise a builtin that calls back
 * into compiled code (a closure) sees the slot cleared when the callback
 * returns.  Both only blur attribution; no event is lost.
 *
 * The slot is OS-thread-local, which is sound because a green thread cannot
 * migrate between the store and the call it precedes: preemption is
 * cooperative (march_tls_reductions is checked at compiled-function entry
 * and loop back-edges, never between two consecutive instructions), and the
 * scheduler only switches threads at those points.
 *
 * Out-of-band on purpose: the refcount entry points keep their C signatures
 * because the inline fast path (lib/tir/llvm_rc_inline.ml) rewrites calls to
 * them by text, and that rewrite must keep matching. */
_Thread_local int32_t march_rc_site = -1;
void march_rc_site_set(int32_t site) { march_rc_site = site; }

static const char **g_rc_sites = NULL;
static int          g_rc_sites_n = 0;

/* trace/gc/sites.json: the registered table as a JSON array, index = id.
 * Written whenever both halves are present: at trace init if a table was
 * registered first (the usual order, the module constructor runs before
 * main), or at registration if tracing was resolved first. */
static void gc_trace_write_sites(void) {
    if (!g_rc_sites || gc_trace_state <= 0) return;
    FILE *f = fopen("trace/gc/sites.json", "w");
    if (!f) return;
    fputc('[', f);
    for (int i = 0; i < g_rc_sites_n; i++) {
        if (i) fputc(',', f);
        fputc('"', f);
        for (const char *c = g_rc_sites[i]; *c; c++) {
            if (*c == '"' || *c == '\\') fputc('\\', f);
            if ((unsigned char)*c < 0x20) fprintf(f, "\\u%04x", (unsigned)(unsigned char)*c);
            else fputc(*c, f);
        }
        fputc('"', f);
    }
    fputs("]\n", f);
    fclose(f);
}

void march_rc_sites_register(const char **names, int32_t n) {
    g_rc_sites = names;
    g_rc_sites_n = n;
    pthread_mutex_lock(&gc_trace_mutex);
    gc_trace_write_sites();
    pthread_mutex_unlock(&gc_trace_mutex);
}

/* Flush-on-signal, so scripts/gc-trace-report.py can read a live process's
 * trace.  SIGUSR1 is the scheduler's preemption tick (march_preempt_signal),
 * so the flush signal is SIGUSR2, or SIGUSR1 when MARCH_PREEMPT_SIGNAL moved
 * preemption onto SIGUSR2.  Installed only when tracing is on; a program that
 * Signal.watch()es the same signal replaces the handler and loses the flush.
 *
 * The handler is async-signal-safe by construction: it flushes only if it can
 * take the trace mutex without blocking (the interrupted thread may hold it
 * mid-fprintf), and otherwise leaves a request that the next gc_emit honours.
 * trylock on an uncontended mutex is a single CAS on both libcs. */
static _Atomic int gc_trace_flush_requested = 0;
int march_preempt_signal(void);
void march_install_async_signal(int sig, void (*handler)(int));

static int gc_trace_flush_signal(void) {
    return march_preempt_signal() == SIGUSR2 ? SIGUSR1 : SIGUSR2;
}

static void gc_trace_flush_handler(int sig) {
    (void)sig;
    if (pthread_mutex_trylock(&gc_trace_mutex) == 0) {
        if (gc_trace_file) fflush(gc_trace_file);
        pthread_mutex_unlock(&gc_trace_mutex);
    } else {
        atomic_store_explicit(&gc_trace_flush_requested, 1, memory_order_relaxed);
    }
}

/* Called once from spawn_main_impl after the trace state is resolved. */
static void gc_trace_install_flush_signal(void) {
    if (gc_trace_state > 0)
        march_install_async_signal(gc_trace_flush_signal(), gc_trace_flush_handler);
}

/* ── String statistics (MARCH_STRING_STATS=1) ────────────────────────────
 * Opt-in profiling counters for the phase 1 string measurement — see
 * specs/2026-07-26-string-performance-design.md.  They exist to answer one
 * question with data instead of intuition: whether march_string's single
 * contiguous representation should grow a small-string optimisation, a
 * borrowed-view variant, or neither.
 *
 * OFF by default.  When off the cost is one predictable branch inside
 * functions that are already calling malloc or memcpy; `--verify-overhead`
 * in bench/run_string_bench.sh asserts that stays under 2%.
 *
 * Relaxed atomics throughout, mirroring march_live_alloc_count: these are a
 * profiling aid, not a synchronisation mechanism, and stronger ordering
 * would distort the very timings being measured. */
static pthread_mutex_t str_stats_mutex = PTHREAD_MUTEX_INITIALIZER;
static int str_stats_state = 0;  /* 0 = uninit, 1 = on, -1 = off */

#define MARCH_STR_NBUCKETS 7
static _Atomic int64_t str_alloc_count;
static _Atomic int64_t str_alloc_bytes;
static _Atomic int64_t str_free_count;
static _Atomic int64_t str_copy_bytes;
static _Atomic int64_t str_live_bytes;
static _Atomic int64_t str_peak_bytes;
static _Atomic int64_t str_hist[MARCH_STR_NBUCKETS];
/* Non-string heap objects (march_alloc): cons cells, tuples, ADT payloads.
 * Needed because the cost of a list-returning string operation lives almost
 * entirely here, NOT in the string counters — String.split allocates one
 * string AND one cons cell per field, but the cons cell goes through
 * march_alloc and is invisible to str_alloc_count.  Without this,
 * bench/string_split_large and bench/string_slice_walk report near-identical
 * `allocs` (measured: 9_000_126 vs 9_000_006) and the pair cannot attribute
 * cost to the list structure at all — which is the comparison they exist to
 * make. */
static _Atomic int64_t obj_alloc_count;
static _Atomic int64_t obj_alloc_bytes;

static const char *str_hist_names[MARCH_STR_NBUCKETS] = {
    "hist_le7", "hist_le15", "hist_le23", "hist_le31",
    "hist_le63", "hist_le255", "hist_gt255"
};

/* Bucket bounds chosen for the SSO decision: 23 bytes is what would fit
 * inline in the footprint the 24-byte march_string header already occupies,
 * so the <=23 buckets are exactly the strings an SSO could make free. */
static inline int str_bucket(int64_t len) {
    if (len <=   7) return 0;
    if (len <=  15) return 1;
    if (len <=  23) return 2;
    if (len <=  31) return 3;
    if (len <=  63) return 4;
    if (len <= 255) return 5;
    return 6;
}

static void str_stats_dump(void) {
    fprintf(stderr, "march_string_stats allocs %lld\n",
            (long long)atomic_load_explicit(&str_alloc_count, memory_order_relaxed));
    fprintf(stderr, "march_string_stats alloc_bytes %lld\n",
            (long long)atomic_load_explicit(&str_alloc_bytes, memory_order_relaxed));
    fprintf(stderr, "march_string_stats frees %lld\n",
            (long long)atomic_load_explicit(&str_free_count, memory_order_relaxed));
    fprintf(stderr, "march_string_stats copy_bytes %lld\n",
            (long long)atomic_load_explicit(&str_copy_bytes, memory_order_relaxed));
    fprintf(stderr, "march_string_stats peak_live_bytes %lld\n",
            (long long)atomic_load_explicit(&str_peak_bytes, memory_order_relaxed));
    fprintf(stderr, "march_string_stats obj_allocs %lld\n",
            (long long)atomic_load_explicit(&obj_alloc_count, memory_order_relaxed));
    fprintf(stderr, "march_string_stats obj_alloc_bytes %lld\n",
            (long long)atomic_load_explicit(&obj_alloc_bytes, memory_order_relaxed));
    /* Exact live-object gauge: MARCH_ALLOC_BUMP/MARCH_FREE_BUMP keep this in
     * step with every heap alloc and free, so it is a deterministic leak
     * signal -- unlike peak RSS, it does not move with machine load or
     * allocator behaviour.  A leak makes it scale with the program's iteration
     * count; nothing else does.  Used by the aggregate-RC leak fixtures, which
     * run the same program at two sizes and require this number to match. */
    fprintf(stderr, "march_string_stats live_objs %lld\n",
            (long long)march_live_allocs());
    for (int i = 0; i < MARCH_STR_NBUCKETS; i++)
        fprintf(stderr, "march_string_stats %s %lld\n", str_hist_names[i],
                (long long)atomic_load_explicit(&str_hist[i], memory_order_relaxed));
}

static void str_stats_init_locked(void) {
    const char *e = getenv("MARCH_STRING_STATS");
    if (e && *e && strcmp(e, "0") != 0) {
        str_stats_state = 1;
        atexit(str_stats_dump);
    } else {
        str_stats_state = -1;
    }
}

/* Lazy single-check, same shape as gc_trace_on. */
static inline int str_stats_on(void) {
    if (__builtin_expect(str_stats_state != 0, 1)) return str_stats_state > 0;
    pthread_mutex_lock(&str_stats_mutex);
    if (str_stats_state == 0) str_stats_init_locked();
    pthread_mutex_unlock(&str_stats_mutex);
    return str_stats_state > 0;
}

/* Tally one string allocation of [len] payload bytes, maintaining the running
 * peak of live string bytes with a CAS loop (relaxed: the peak is a report,
 * not a synchronisation point, so a racing under-observation is acceptable). */
static void str_stats_alloc(int64_t len) {
    atomic_fetch_add_explicit(&str_alloc_count, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&str_alloc_bytes, len, memory_order_relaxed);
    atomic_fetch_add_explicit(&str_hist[str_bucket(len)], 1, memory_order_relaxed);
    int64_t live = atomic_fetch_add_explicit(&str_live_bytes, len,
                                             memory_order_relaxed) + len;
    int64_t peak = atomic_load_explicit(&str_peak_bytes, memory_order_relaxed);
    while (live > peak &&
           !atomic_compare_exchange_weak_explicit(
               &str_peak_bytes, &peak, live,
               memory_order_relaxed, memory_order_relaxed)) { }
}

static void str_stats_free(int64_t len) {
    atomic_fetch_add_explicit(&str_free_count, 1, memory_order_relaxed);
    atomic_fetch_sub_explicit(&str_live_bytes, len, memory_order_relaxed);
}

/* memcpy with opt-in byte accounting.  Every string-BUILDING copy in this
 * file routes through here, so copy_bytes measures exactly the work a
 * borrowed-view representation could eliminate.  Copies outside the string
 * operations (scheduler, HTTP, actor mailboxes) deliberately keep plain
 * memcpy: counting them would make the number mean nothing.
 *
 * Called once per operation, never per byte — a per-byte call would put the
 * str_stats_on() branch inside the copy loop and break the <2% off-path
 * budget that bench/run_string_bench.sh --verify-overhead enforces. */
static inline void march_str_copy(void *dst, const void *src, size_t n) {
    memcpy(dst, src, n);
    if (str_stats_on())
        atomic_fetch_add_explicit(&str_copy_bytes, (int64_t)n,
                                  memory_order_relaxed);
}

/* Tally [n] bytes moved by a hand-written byte loop rather than a memcpy.
 * to_lowercase/to_uppercase/reverse transform while they copy, so they cannot
 * call march_str_copy — but they move exactly as many bytes, and a view
 * representation would not help them either way.  Leaving them out made
 * bench/string_case report ~1MB copied for 400MB of actual work, which would
 * have understated the copy total by two orders of magnitude in precisely the
 * benchmark built to measure transform cost. */
static inline void str_stats_copied(int64_t n) {
    if (str_stats_on())
        atomic_fetch_add_explicit(&str_copy_bytes, n, memory_order_relaxed);
}

static inline int64_t gc_ts_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000LL + (int64_t)ts.tv_nsec;
}

static void gc_emit(const char *ev, void *addr,
                    int64_t size, int64_t rc, int32_t tag) {
    int32_t site = march_rc_site;   /* this thread's own slot: no lock needed */
    pthread_mutex_lock(&gc_trace_mutex);
    fprintf(gc_trace_file,
            "{\"event\":\"%s\",\"addr\":\"%p\","
            "\"size\":%lld,\"rc\":%lld,\"tag\":%d,\"site\":%d,\"ts_ns\":%lld}\n",
            ev, addr,
            (long long)size, (long long)rc, (int)tag, (int)site,
            (long long)gc_ts_ns());
    if (atomic_exchange_explicit(&gc_trace_flush_requested, 0, memory_order_relaxed))
        fflush(gc_trace_file);
    pthread_mutex_unlock(&gc_trace_mutex);
}

/* Called automatically at program exit to flush and close the trace file. */
static void gc_trace_atexit(void) {
    if (gc_trace_file) { fflush(gc_trace_file); fclose(gc_trace_file); }
}

/* ── Allocation ──────────────────────────────────────────────────────── */

/* Net count of live march objects (alloc +, free-on-rc=0 -).  An FFI/test
 * leak gauge exposed via march_live_allocs(); see
 * specs/2026-06-19-c-ffi-abi-design.md §14.4.
 *
 * PER-THREAD slots, summed on read.  This gauge is always on -- not behind a
 * debug flag -- so it sits on the two hottest paths in the runtime
 * (march_alloc, and every RC free-on-zero branch).  A single process-wide
 * atomic made every scheduler thread read-modify-write ONE cache line there,
 * which is enough on its own to make allocation-heavy parallel code scale
 * negatively: on an M3 Max, a List.pmap_n over 64 cons-allocating tasks ran
 * ~3x SLOWER on 14 scheduler threads than on 1, where the same code without
 * the counter sped up ~3.4x.
 *
 * Each thread writes only its own slot, with a relaxed load/store pair rather
 * than an atomic RMW -- a plain ldr/str, no bus lock, no sharing.  The slot is
 * _Atomic solely so the reader's concurrent load is defined behaviour instead
 * of a data race.
 *
 * Allocation and freeing are NOT thread-affine: an object allocated on one
 * scheduler thread is routinely freed on another, so an individual slot can go
 * arbitrarily negative or positive and only the SUM is meaningful.  For the
 * sum to stay correct across thread lifetimes, an exiting thread folds its
 * residual into march_live_residual (via a pthread_key_t destructor) and
 * releases its slot for reuse; the reader walks the slot list and adds the
 * residual.  Slots are never freed, so the walk is lock-free.
 *
 * Exactness under concurrency is neither required nor previously provided --
 * the gauge is read between frames by FFI/leak tests, and memory_order_relaxed
 * already gave no ordering guarantee. */
typedef struct march_live_slot {
    _Atomic int64_t count;                   /* owner-written, anyone-read */
    _Atomic int in_use;                      /* 0 = free for a new thread   */
    struct march_live_slot *_Atomic next;
} march_live_slot;

static march_live_slot *_Atomic march_live_slot_head = NULL;
static _Atomic int64_t march_live_residual = 0;   /* folded from exited threads */
static pthread_key_t march_live_key;
static pthread_once_t march_live_once = PTHREAD_ONCE_INIT;

/* Where this thread's slot pointer lives.
 *
 * On Darwin a _Thread_local access is a call (_tlv_get_addr) every time, and
 * this gauge is touched on every allocation and every last-reference free:
 * the call was ~5% of bench/binary_trees.  The slot pointer is therefore kept
 * in the thread's pthread TSD array instead, under march_live_key, and read
 * straight from it: on Darwin pthread_getspecific(k) IS a load of tsd[k], the
 * array whose base the kernel keeps in TPIDRRO_EL0 (arm64; low 3 bits are the
 * CPU number) or GS (x86_64) -- the same base mimalloc reads its thread id
 * from.  march_live_key_init checks the direct read against
 * pthread_getspecific once, and any mismatch (a libpthread whose layout
 * differs) permanently selects the pthread_getspecific call instead.
 * Elsewhere (Linux: the runtime is linked into the executable, so TLS is a
 * thread-pointer-relative load already) the _Thread_local stays. */
#if defined(__APPLE__) && (defined(__aarch64__) || defined(__x86_64__))
#define MARCH_LIVE_TSD 1
static _Atomic int march_live_tsd_direct = 0;   /* 1 direct, -1 call; set once, under march_live_once */
static inline march_live_slot *march_live_tsd_read(void) {
#if defined(__aarch64__)
    uintptr_t base;
    /* volatile: never CSE'd or hoisted across a call, which could be a
     * green-thread switch onto another OS thread (see march_sched_cancel_point). */
    __asm__ volatile ("mrs %0, tpidrro_el0" : "=r" (base));
    return ((march_live_slot *const *)(base & ~(uintptr_t)7))[march_live_key];
#else
    march_live_slot *s;
    __asm__ volatile ("movq %%gs:0(,%1,8), %0" : "=r" (s) : "r" ((uintptr_t)march_live_key));
    return s;
#endif
}
static inline march_live_slot *march_live_self_get(void) {
    int mode = atomic_load_explicit(&march_live_tsd_direct, memory_order_relaxed);
    if (__builtin_expect(mode > 0, 1)) return march_live_tsd_read();
    /* Before the first acquire (key not created yet) or after a failed
     * self-check.  pthread_getspecific of a key not yet created would be
     * undefined, hence the once-flag. */
    return mode < 0
        ? (march_live_slot *)pthread_getspecific(march_live_key) : NULL;
}
static inline void march_live_self_set(march_live_slot *s) {
    pthread_setspecific(march_live_key, s);
}
/* The slot for a hot path that has an out-of-line fallback: NULL whenever the
 * direct read is not available, never a call. */
static inline march_live_slot *march_live_self_fast(void) {
    return atomic_load_explicit(&march_live_tsd_direct, memory_order_relaxed) > 0
        ? march_live_tsd_read() : NULL;
}
#else
static _Thread_local march_live_slot *march_live_self = NULL;
static inline march_live_slot *march_live_self_get(void) { return march_live_self; }
static inline march_live_slot *march_live_self_fast(void) { return march_live_self; }
static inline void march_live_self_set(march_live_slot *s) {
    march_live_self = s;
    pthread_setspecific(march_live_key, s);   /* registers the exit destructor */
}
#endif

/* Thread-exit: move this thread's net count into the process-wide residual and
 * hand the slot back.  The exchange makes the move atomic with respect to a
 * concurrent reader, so the count is never seen twice nor lost.  (libpthread
 * has already cleared this thread's TSD value before calling us, so a later
 * bump on the exiting thread acquires a fresh slot, as before.) */
static void march_live_slot_release(void *arg) {
    march_live_slot *s = (march_live_slot *)arg;
    int64_t n = atomic_exchange_explicit(&s->count, 0, memory_order_relaxed);
    if (n) atomic_fetch_add_explicit(&march_live_residual, n, memory_order_relaxed);
#ifndef MARCH_LIVE_TSD
    march_live_self = NULL;
#endif
    atomic_store_explicit(&s->in_use, 0, memory_order_release);
}

static void march_live_key_init(void) {
    pthread_key_create(&march_live_key, march_live_slot_release);
#ifdef MARCH_LIVE_TSD
    /* Self-check the direct read with a sentinel, then clear it. */
    static march_live_slot probe;
    int ok = 1;
    if (pthread_setspecific(march_live_key, &probe) != 0
            || march_live_tsd_read() != &probe)
        ok = 0;
    pthread_setspecific(march_live_key, NULL);
    if (ok && march_live_tsd_read() != NULL) ok = 0;
    atomic_store_explicit(&march_live_tsd_direct, ok ? 1 : -1, memory_order_relaxed);
#endif
}

/* Claim a free slot (a thread that has since exited), else push a new one. */
__attribute__((noinline, cold))
static march_live_slot *march_live_slot_acquire(void) {
    pthread_once(&march_live_once, march_live_key_init);
    for (march_live_slot *s = atomic_load_explicit(&march_live_slot_head, memory_order_acquire);
         s; s = atomic_load_explicit(&s->next, memory_order_acquire)) {
        int expected = 0;
        if (atomic_compare_exchange_strong_explicit(&s->in_use, &expected, 1,
                memory_order_acq_rel, memory_order_relaxed)) {
            march_live_self_set(s);
            return s;
        }
    }
    march_live_slot *s = (march_live_slot *)calloc(1, sizeof *s);
    if (!s) { fputs("march: out of memory\n", stderr); exit(1); }
    atomic_store_explicit(&s->in_use, 1, memory_order_relaxed);
    march_live_slot *head = atomic_load_explicit(&march_live_slot_head, memory_order_relaxed);
    do {
        atomic_store_explicit(&s->next, head, memory_order_relaxed);
    } while (!atomic_compare_exchange_weak_explicit(&march_live_slot_head, &head, s,
                 memory_order_release, memory_order_relaxed));
    march_live_self_set(s);
    return s;
}

static inline void march_live_add(march_live_slot *s, int64_t d) {
    atomic_store_explicit(&s->count,
        atomic_load_explicit(&s->count, memory_order_relaxed) + d,
        memory_order_relaxed);
}

/* A thread's first bump; out of line so the inlined bump stays a load, a
 * test and a store, with no call frame. */
__attribute__((noinline, cold))
static void march_live_bump_first(int64_t d) {
    march_live_add(march_live_slot_acquire(), d);
}

static inline void march_live_bump(int64_t d) {
    march_live_slot *s = march_live_self_get();
    if (__builtin_expect(s == NULL, 0)) { march_live_bump_first(d); return; }
    march_live_add(s, d);
}

int64_t march_live_allocs(void) {
    int64_t total = atomic_load_explicit(&march_live_residual, memory_order_relaxed);
    for (march_live_slot *s = atomic_load_explicit(&march_live_slot_head, memory_order_acquire);
         s; s = atomic_load_explicit(&s->next, memory_order_acquire))
        total += atomic_load_explicit(&s->count, memory_order_relaxed);
    return total;
}
#define MARCH_ALLOC_BUMP() march_live_bump(1)
#define MARCH_FREE_BUMP()  march_live_bump(-1)

/* If [p] is an FFI resource cell (MARCH_RESOURCE_TAG), run its destructor on
 * the wrapped native pointer before the cell itself is freed.  Called from
 * every RC free-on-zero path.  Cell layout: native_ptr@16, dtor@24. */
void march_decrc(void *p);
/* Only the runtime's reserved cell kinds (all NEGATIVE tags: String, Resource,
 * Float, Task, epoch-pinned Closure, ...) can need work here; ordinary ADT,
 * tuple, record and non-HCR closure cells have a tag >= 0.  The tag test is therefore inlined into the free paths
 * and the rest kept out of line, so a constructor cell's free carries no call
 * frame for a destructor it never runs. */
static void reply_ref_freed(void *ref);   /* "Open calls", below */

__attribute__((noinline, cold))
static void march_run_resource_dtor_slow(void *p, int32_t tag) {
    if (tag == MARCH_REPLY_REF_TAG) {
        reply_ref_freed(p);
    } else if (tag == MARCH_CLOSURE_TAG) {
        march_epoch_unpin((uint32_t)((march_hdr *)p)->pad);
    } else if (tag == MARCH_RESOURCE_TAG) {
        void (*dtor)(void *) = *(void (**)(void *))((char *)p + 24);
        void *native = *(void **)((char *)p + 16);
        if (dtor) dtor(native);
    } else if (tag == MARCH_HANDLE_TAG) {
        /* A handle box releases its descriptor unless closed-and-released
         * or detached already (runtime/march_handle.c). */
        march_handle_dtor(p);
    } else if (tag == MARCH_ATOM_TAG) {
        /* A payload atom (`:ok(7)`, march_runtime.h): the cell owns one
         * reference to each payload slot; march_decrc ignores an immediate
         * (a tagged Int/Bool, a nullary atom's odd hash). */
        int64_t *f = (int64_t *)((char *)p + 16);
        int64_t n = f[1] & 0xFF;
        for (int64_t i = 0; i < n; i++) march_decrc((void *)(intptr_t)f[2 + i]);
    } else if (tag == MARCH_TYPED_ARR_TAG) {
        /* Every slot owns one reference (each typed_array_ producer takes its
         * own); march_decrc ignores a tagged immediate. */
        int64_t len = *(int64_t *)((char *)p + 16);
        void **slots = (void **)((char *)p + 32);   /* TYPED_ARRAY_HDR_SIZE */
        for (int64_t i = 0; i < len; i++) march_decrc(slots[i]);
    } else if (tag == MARCH_TASK_TAG) {
        /* A Task owns its heap result. The trampoline stores
         * task[3] = (raw << 1) | 1, raw being what the apply fn returned (a
         * march_alloc_float box for a Float task, the value itself for any
         * other heap result), and keeps the reference it was handed. Every
         * read takes a reference of its own (task_result_ok, and
         * task_await_unwrap's ptr path in lib/tir/llvm_emit_task.ml), so a
         * task may be awaited or polled any number of times; this releases
         * the Task's own reference when the Task dies.
         *
         * Until 2026-11-12 only a Float box was the Task's: any other heap
         * result was handed to the FIRST awaiter, so a second await (or
         * `let _ = task_await(t)` followed by another) read a value the first
         * reader had already freed. task_poll, which a frame loop calls on
         * one task again and again, made that the common case.
         *
         * The trampoline decides "heap result" while it still owns the
         * result and records it in the header pad (MARCH_TASK_OWNS_RESULT),
         * rather than this reading the result's header here (the history:
         * that read was a heap-use-after-free under the old hand-over rule,
         * ASAN, tcp_recv_eagain_after_park at 14 schedulers, 2026-10-12). A
         * task cancelled while it ran keeps its result here too (readers see
         * the cancel bit in word 2), so it is released now. */
        if (((march_hdr *)p)->pad == MARCH_TASK_OWNS_RESULT) {
            int64_t slot = ((int64_t *)p)[3];
            if (slot & 1) march_decrc((void *)(intptr_t)(slot >> 1));
        }
    }
}

/* The string-stats tally plus the destructor check, for every path that
 * frees a cell: both concern negative-tag cells only, so one inlined test
 * covers them.  The tally lives HERE, not at each free site, because the free
 * sites are many (march_decrc, its _freed / _local / _local_freed siblings,
 * the inline-RC tails, march_free) and the local ones used to skip it: a
 * compiled program reported "frees 0" under MARCH_STRING_STATS=1. */
__attribute__((noinline, cold))
static void march_rc_last_special(void *p, int32_t tag) {
    if (tag == MARCH_STRING_TAG && str_stats_on())
        str_stats_free(((march_string *)p)->len);
    march_run_resource_dtor_slow(p, tag);
}

/* Call on every free, just before the cell's memory is released. */
static inline void march_run_resource_dtor(void *p) {
    int32_t tag = ((march_hdr *)p)->tag;
    if (__builtin_expect(tag < 0, 0)) march_rc_last_special(p, tag);
}


/* NOT zeroing (march_obj_malloc, 2026-10-02 -- was calloc).  The header is
 * written here; the payload is whatever the allocator's previous tenant left
 * and is the CALLER's to write, every word, before the object is published,
 * read, or RC-walked.  Every caller was audited for that
 * (specs/progress/2026-10-02-march-alloc-malloc.md); the TRMC hole store in
 * lib/tir/llvm_emit_alloc.ml and the task-spawn stores below are the ones
 * that used to lean on the zeroing. */
__attribute__((noinline, cold, noreturn))
static void march_alloc_oom(int64_t sz) {
    march_debug_report_oom("march_alloc", sz);
    fputs("march: out of memory\n", stderr); exit(1);
}

/* The opt-in string-stats tally and GC trace event, out of line: they are off
 * in every ordinary run, and inlined (gc_emit with its TLS site read) they
 * gave march_alloc a ten-register frame on its hot path.  Also reached while
 * either state is still 0 (unresolved), which is where the lazy init runs. */
__attribute__((noinline, cold))
static void march_alloc_note(void *p, int64_t sz) {
    if (str_stats_on()) {
        atomic_fetch_add_explicit(&obj_alloc_count, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&obj_alloc_bytes, sz, memory_order_relaxed);
    }
    if (gc_trace_on()) gc_emit("alloc", p, sz, 1, 0);
}

void *march_alloc(int64_t sz) {
    void *p = march_obj_malloc((size_t)sz);
    if (__builtin_expect(!p, 0)) march_alloc_oom(sz);
    /* Initialize rc=1, tag=0, pad=0 */
    march_hdr *h = (march_hdr *)p;
    h->rc  = 1;
    h->tag = 0;
    h->pad = 0;
    MARCH_ALLOC_BUMP();
    /* Both states are -1 once resolved off; anything else (on, or not yet
     * resolved) takes the out-of-line path, which resolves and acts. */
    if (__builtin_expect((str_stats_state & gc_trace_state) != -1, 0))
        march_alloc_note(p, sz);
    return p;
}

/* Called once while a newly allocated closure is still private. The creator
 * already has a frame pin in compiled hot-reload code; foreign creators without
 * a frame retry current-epoch selection across a concurrent activation. */
void march_clo_capture_epoch(void *clo) {
    uint32_t epoch = march_sched_current_epoch();
    if (!epoch) {
        do { epoch = march_epoch_current(); } while (march_epoch_pin(epoch) != 0);
    } else if (march_epoch_pin(epoch) != 0) {
        fputs("march: closure captured a retired code epoch\n", stderr);
        abort();
    }
    march_hdr *h = clo;
    h->tag = MARCH_CLOSURE_TAG;
    h->pad = (int32_t)epoch;
}

/* FBIP may recycle a unique closure cell for another object. */
void march_clo_forget_epoch(void *clo) {
    march_hdr *h = clo;
    if (h->tag == MARCH_CLOSURE_TAG) {
        march_epoch_unpin((uint32_t)h->pad);
        h->tag = 0;
        h->pad = 0;
    }
}

/* Apply enters before it can release its environment, transferring lifetime
 * protection to the call's frame. Runtime callbacks use the same prologue. */
void march_clo_frame_enter(void *clo) {
    march_hdr *h = clo;
    march_frame_enter_closure(h && h->tag == MARCH_CLOSURE_TAG ? (uint32_t)h->pad : 0);
}

/* ── Reference counting ──────────────────────────────────────────────── */
/*
 * RC operations use C11 atomics to be safe under concurrent access.
 *
 * ABA fix: we use atomic_fetch_sub and check the RETURNED previous value.
 * This avoids the race where thread A loads rc=1, thread B increments to 2,
 * thread A stores rc=0 and frees.  With fetch_sub the decrement is atomic
 * with the value read, so only the thread that observes prev==1 calls free.
 *
 * The fields in march_hdr / march_string are plain int64_t (not _Atomic) so
 * that LLVM-generated FBIP code can access them without atomic semantics.
 * We cast to _Atomic int64_t * at the RC call sites; this is safe because
 * _Atomic int64_t has the same size and alignment as int64_t on all targets.
 */


/* ── Marking a long-lived value immortal ─────────────────────────────────
 * A value every thread reads for the life of the program (an HTTP server's
 * plug pipeline, with the route table it captures) is retained and released on
 * every request.  Each of those is an atomic write to one shared cache line,
 * so the threads take turns and the server stops scaling.  An immortal cell
 * (rc >= MARCH_RC_IMMORTAL) is neither retained nor released: its line is only
 * ever read, and every core keeps its own copy.
 *
 * Marking one cell is easy; finding the cells it owns is not, because a slot
 * may hold a raw integer that looks like a pointer (docs/value-representation.md).
 * The value's own release function already knows: it visits exactly the
 * children the value owns, with the types the compiler gave them.  So
 * march_immortalize RUNS that release, with this thread's releases switched to
 * marking: each one makes its cell immortal and answers "that was the last
 * reference", so the release goes on to the children.  Nothing is freed.  A
 * cell already immortal answers "not freed", so a shared subtree is walked
 * once.  Where a release is shallow (a closure with no registered drop), the
 * children just stay counted: the immortal parent keeps its reference to them
 * for ever.
 *
 * The compiled releases are inline and bypass these functions
 * (lib/tir/llvm_rc_inline.ml) unless march_gc_trace_state says otherwise, so
 * the pass holds it at GC_TRACE_MARKING; any other thread that looks meanwhile
 * takes the out-of-line path and behaves as usual. */
#define GC_TRACE_MARKING (-2)
static _Thread_local int tl_rc_marking;

static inline int rc_marking(void) {
    return __builtin_expect(gc_trace_state != -1, 0) && tl_rc_marking;
}

/* One release under the pass: 1 = marked, go on to the children. */
__attribute__((noinline, cold))
static int rc_mark(void *p) {
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return 0;
    switch (((march_hdr *)p)->tag) {
    case MARCH_RESOURCE_TAG: case MARCH_HANDLE_TAG: case MARCH_TASK_TAG:
    case MARCH_TIMER_TOKEN_TAG: case MARCH_CANCEL_TOKEN_TAG:
    case MARCH_REPLY_REF_TAG:
        return 0;   /* something must still happen at its last release */
    default: break;
    }
    /* Added, not stored, and twice the threshold: another holder's release
     * that has already passed its immortal check may still subtract one. */
    atomic_fetch_add_explicit((_Atomic int64_t *)&((march_hdr *)p)->rc,
                              2 * MARCH_RC_IMMORTAL, memory_order_relaxed);
    /* Under a real trace (the state is positive; the pass's own stand-in is
     * not), say so: the leak report then counts the cell as immortal, not as
     * live at exit. */
    if (gc_trace_state > 0)
        gc_emit("immortal", p, 0, MARCH_RC_IMMORTAL, ((march_hdr *)p)->tag);
    return 1;
}

void march_incrc(void *p) {
    if (!IS_HEAP_PTR(p)) return;
    /* Immortal: not counted, so its holders never contend (see march_decrc). */
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return;
    /* Relaxed: caller already holds a reference so the object is alive. */
    int64_t prev = atomic_fetch_add_explicit(
        (_Atomic int64_t *)&((march_hdr *)p)->rc, 1, memory_order_relaxed);
    if (gc_trace_on())
        gc_emit("inc_ref", p, 0, prev + 1, ((march_hdr *)p)->tag);
}

void march_decrc(void *p) {
    if (!IS_HEAP_PTR(p)) return;
    /* An immortal cell (rc >= MARCH_RC_IMMORTAL: a static, program-image
     * object such as send's shared Some(())) is never released, so it is never
     * decremented either: decrementing would make every holder contend on the
     * one cache line and walk the count toward zero.  One relaxed load of a line
     * the decrement touches anyway. */
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return;
    if (rc_marking()) { rc_mark(p); return; }
    /* acq_rel: release our writes before decrement; acquire before free so
     * we see all other threads' writes to the object. */
    int32_t tag  = ((march_hdr *)p)->tag;
    int64_t prev = atomic_fetch_sub_explicit(
        (_Atomic int64_t *)&((march_hdr *)p)->rc, 1, memory_order_acq_rel);
    if (gc_trace_on())
        gc_emit(prev == 1 ? "free" : "dec_ref", p, 0, prev - 1, tag);
    if (prev == 1) {
        march_run_resource_dtor(p);  /* also tallies string stats */
        MARCH_FREE_BUMP();
        free(p);
    } else if (prev < 1) {
        /* RC underflow: double-decrement detected — abort to surface the bug
         * rather than silently double-freeing and corrupting the heap. */
        fprintf(stderr, "march: RC underflow (rc was %lld) at %p — aborting\n",
                (long long)prev, p);
        march_abort(__func__);
    }
}

/* ── Releasing a closure that dies without being called ───────────────────
 * An apply function releases its environment's captures when IT frees the
 * environment.  A closure released anywhere else (dropped from a list, a
 * record, a Vault, or never applied) is a value of a function type at that
 * site, which names no layout, so the release used to free the cell and leak
 * every capture.  The compiler synthesizes a capture-release function per
 * closure type whose environment owns its captures and registers it here
 * under the closure's apply function (field 0), once, from main's prologue
 * (march_clo_register_drops).  march_clo_release runs it when the release
 * frees the cell.  A hot patch registers its own pairs from its
 * __march_init (specs/progress/2026-10-13-hcr-patch-closures-not-in-drop-table.md).
 * A closure with no entry -- a runtime trampoline, a type whose environment
 * borrows, one built by a local REPL fragment, which does not register -- is
 * released exactly as before: never a crash, at worst the old leak.  See
 * specs/progress/2026-10-05-dropped-closure-captures.md.
 *
 * A remote-shell fragment registers its own pairs when it starts
 * (lib/tir/llvm_repl.ml emit_repl_expr ~register_drops), while the
 * scheduler runs and other threads look entries up, so registration is
 * serialised by a mutex and lookups take no lock:
 *   - an entry is filled in place, its release before its key.  A lookup
 *     reads entries with relaxed loads, which is enough: it only looks up
 *     the key of a closure it holds, and that closure was built by code that
 *     ran after the key was registered and reached this thread through a
 *     synchronising handoff, so both stores happen before the lookup.  A
 *     lookup racing a new key's insertion is for some other key, and at
 *     worst probes past the new entry.  (Acquire loads here cost ~10% on a
 *     closure-release-heavy microbenchmark on an M3.)
 *   - growing copies into a new table published with a release store, read
 *     with an acquire load, so a lookup never sees the new table before its
 *     copied entries.  The old table is never freed, since a lookup may still
 *     be probing it; the tables a run ever retires add up to less than the
 *     live one.
 * Keys are never removed: a fragment's code is never unloaded, and neither
 * is a hot patch's (march_dispatch_retain_image), so every entry's apply and
 * drop stay mapped and no later image can reuse a registered address. */
typedef void (*march_clo_drop_fn)(void *clo);
typedef struct { _Atomic(void *) apply; _Atomic(void *) drop; } march_clo_drop_entry;
typedef struct { size_t cap; march_clo_drop_entry e[]; } march_clo_drop_table;  /* cap: a power of two */
static _Atomic(march_clo_drop_table *) g_clo_drops = NULL;
static size_t g_clo_drops_n = 0;     /* under g_clo_drops_mu */
static pthread_mutex_t g_clo_drops_mu = PTHREAD_MUTEX_INITIALIZER;

static size_t clo_drop_slot(void *apply, size_t cap) {
    uintptr_t h = (uintptr_t)apply;
    h ^= h >> 33; h *= 0xff51afd7ed558ccdULL; h ^= h >> 33;
    return (size_t)h & (cap - 1);
}

/* Under g_clo_drops_mu. */
static void clo_drop_insert(march_clo_drop_table *tab, void *apply, void *drop) {
    size_t i = clo_drop_slot(apply, tab->cap);
    void *a;
    while ((a = atomic_load_explicit(&tab->e[i].apply, memory_order_relaxed)) && a != apply)
        i = (i + 1) & (tab->cap - 1);
    atomic_store_explicit(&tab->e[i].drop, drop, memory_order_relaxed);
    atomic_store_explicit(&tab->e[i].apply, apply, memory_order_release);
}

void march_clo_register_drops(void **pairs, int64_t n) {
    if (n <= 0) return;
    pthread_mutex_lock(&g_clo_drops_mu);
    march_clo_drop_table *tab = atomic_load_explicit(&g_clo_drops, memory_order_relaxed);
    size_t cap0 = tab ? tab->cap : 0;
    size_t want = g_clo_drops_n + (size_t)n;
    if (want * 2 > cap0) {
        size_t cap = cap0 ? cap0 : 64;
        while (want * 2 > cap) cap *= 2;
        march_clo_drop_table *nt = calloc(1, sizeof *nt + cap * sizeof nt->e[0]);
        if (!nt) {   /* out of memory: keep the old (shallow) behaviour */
            pthread_mutex_unlock(&g_clo_drops_mu);
            return;
        }
        nt->cap = cap;
        for (size_t i = 0; i < cap0; i++) {
            void *a = atomic_load_explicit(&tab->e[i].apply, memory_order_relaxed);
            if (a) clo_drop_insert(nt, a, atomic_load_explicit(&tab->e[i].drop, memory_order_relaxed));
        }
        atomic_store_explicit(&g_clo_drops, nt, memory_order_release);
        tab = nt;   /* the old one is retired, never freed (see above) */
    }
    for (int64_t k = 0; k < n; k++) {
        void *apply = pairs[2 * k];
        if (!apply) continue;
        clo_drop_insert(tab, apply, pairs[2 * k + 1]);
    }
    g_clo_drops_n = want;
    pthread_mutex_unlock(&g_clo_drops_mu);
}

static march_clo_drop_fn clo_drop_lookup(void *apply) {
    march_clo_drop_table *tab = atomic_load_explicit(&g_clo_drops, memory_order_acquire);
    if (!tab || !apply) return NULL;
    size_t i = clo_drop_slot(apply, tab->cap);
    void *a;
    while ((a = atomic_load_explicit(&tab->e[i].apply, memory_order_relaxed))) {
        if (a == apply)
            return (march_clo_drop_fn)atomic_load_explicit(&tab->e[i].drop, memory_order_relaxed);
        i = (i + 1) & (tab->cap - 1);
    }
    return NULL;
}

void march_clo_release(void *p) {
    if (!IS_HEAP_PTR(p)) return;
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return;
    march_clo_drop_fn drop = clo_drop_lookup(*(void **)((char *)p + 16));
    if (!drop) { march_decrc(p); return; }
    if (rc_marking()) { if (rc_mark(p)) drop(p); return; }
    int32_t tag  = ((march_hdr *)p)->tag;
    int64_t prev = atomic_fetch_sub_explicit(
        (_Atomic int64_t *)&((march_hdr *)p)->rc, 1, memory_order_acq_rel);
    if (gc_trace_on())
        gc_emit(prev == 1 ? "free" : "dec_ref", p, 0, prev - 1, tag);
    if (prev == 1) {
        drop(p);            /* releases the captures; reads the cell, frees nothing of it */
        march_run_resource_dtor(p);
        MARCH_FREE_BUMP();
        free(p);
    } else if (prev < 1) {
        fprintf(stderr, "march: RC underflow in march_clo_release (rc was %lld) at %p — aborting\n",
                (long long)prev, p);
        march_abort(__func__);
    }
}

static pthread_mutex_t rc_mark_mu = PTHREAD_MUTEX_INITIALIZER;

static void *rc_mark_main(void *clo) {
    tl_rc_marking = 1;
    march_clo_release(clo);
    return NULL;
}

/* A value and the release that knows what it owns, for rc_mark_value_main. */
struct rc_mark_job { void *v; void (*drop)(void *); };

static void *rc_mark_value_main(void *arg) {
    struct rc_mark_job *job = arg;
    tl_rc_marking = 1;
    if (job->drop) job->drop(job->v); else march_decrc(job->v);
    return NULL;
}

/* Make [v] and everything it owns immortal by running [drop], its type's
 * deep drop, under the marking pass (NULL: [v] is one cell).  The caller
 * holds a reference and keeps it.  On a thread of its own, for the reason
 * march_immortalize_closure gives.  If the thread cannot be made the value
 * stays counted; the caller's reference, never released, keeps it alive. */
static void march_immortalize_value(void *v, void (*drop)(void *)) {
    if (!IS_HEAP_PTR(v)) return;
    (void)gc_trace_on();   /* resolve the state before replacing it */
    pthread_mutex_lock(&rc_mark_mu);
    int saved = __atomic_load_n(&gc_trace_state, __ATOMIC_RELAXED);
    if (saved == -1)
        __atomic_store_n(&gc_trace_state, GC_TRACE_MARKING, __ATOMIC_RELAXED);
    struct rc_mark_job job = { v, drop };
    pthread_t t;
    if (pthread_create(&t, NULL, rc_mark_value_main, &job) == 0) pthread_join(t, NULL);
    __atomic_store_n(&gc_trace_state, saved, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&rc_mark_mu);
}

/* Make closure [clo] and everything it owns immortal (see rc_mark).  The
 * caller holds a reference and keeps it.  Runs on a thread of its own: a
 * release function has preemption points, and a green thread that switched
 * there would leave the marking flag set for whatever ran next. */
void march_immortalize_closure(void *clo) {
    if (!IS_HEAP_PTR(clo)) return;
    (void)gc_trace_on();   /* resolve the state before replacing it */
    pthread_mutex_lock(&rc_mark_mu);
    int saved = __atomic_load_n(&gc_trace_state, __ATOMIC_RELAXED);
    if (saved == -1)
        __atomic_store_n(&gc_trace_state, GC_TRACE_MARKING, __ATOMIC_RELAXED);
    pthread_t t;
    if (pthread_create(&t, NULL, rc_mark_main, clo) == 0) pthread_join(t, NULL);
    /* else: the value stays counted, which is only slower */
    __atomic_store_n(&gc_trace_state, saved, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&rc_mark_mu);
}

int64_t march_decrc_freed(void *p) {
    if (!IS_HEAP_PTR(p)) return 1;
    /* Immortal: not freed, so the caller must not release its children. */
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return 0;
    if (rc_marking()) return rc_mark(p);
    int32_t tag  = ((march_hdr *)p)->tag;
    int64_t prev = atomic_fetch_sub_explicit(
        (_Atomic int64_t *)&((march_hdr *)p)->rc, 1, memory_order_acq_rel);
    if (gc_trace_on())
        gc_emit(prev <= 1 ? "free" : "dec_ref", p, 0, prev - 1, tag);
    if (prev == 1) {
        march_run_resource_dtor(p); MARCH_FREE_BUMP(); free(p); return 1;
    }
    if (prev < 1) {
        /* RC underflow: decrement-on-zero (or worse) detected.  Without this
         * guard we'd silently double-free.  Mirror march_decrc's behaviour. */
        fprintf(stderr,
                "march: RC underflow in march_decrc_freed (rc was %lld) at %p — aborting\n",
                (long long)prev, p);
        march_abort(__func__);
    }
    return 0;
}

void march_free(void *p) {
    /* Immortal cells (compiled-in string literals) belong to the program
     * image and are shared by every evaluation of their literal site, so the
     * unconditional free below must not reach them.  Defensive rather than a
     * fix for a known reproducer: the RC paths can't free an immortal cell
     * (its count never reaches zero), but march_free bypasses the count
     * entirely — Perceus emits EFree instead of a decrement for a dead
     * LINEAR/AFFINE binding (perceus.ml), and the shapes that produce such a
     * binding are not obviously closed to a value that came from a literal.
     * One predictable branch on an already-cold path is worth not risking a
     * free() of static-lifetime memory that every later evaluation of that
     * literal site still hands out. */
    if (IS_HEAP_PTR(p) && march_rc_peek(p) >= MARCH_RC_IMMORTAL) return;
    if (rc_marking()) { if (IS_HEAP_PTR(p)) rc_mark(p); return; }
#ifdef MARCH_RC_CHECKS
    /* Sanitizer builds only (bin/main.ml passes -DMARCH_RC_CHECKS with
     * -fsanitize): an EFree reaches here for a binding Perceus proved unique,
     * so a count above 1 means another holder is about to read freed memory.
     * Abort now, naming the object, instead of letting ASAN report the
     * use-after-free at the other holder's next read.  With tracing on the
     * trace is flushed first so the object's history is complete. */
    if (IS_HEAP_PTR(p) && march_rc_peek(p) > 1) {
        int32_t site = march_rc_site;
        if (gc_trace_on()) {
            pthread_mutex_lock(&gc_trace_mutex);
            fflush(gc_trace_file);
            pthread_mutex_unlock(&gc_trace_mutex);
        }
        fprintf(stderr,
                "march: march_free of a SHARED object at %p (rc %lld, tag %d, site %d)"
                " — aborting.%s\n",
                p, (long long)march_rc_peek(p), (int)((march_hdr *)p)->tag, (int)site,
                gc_trace_on()
                  ? "  History: scripts/gc-trace-report.py --addr <addr> trace/gc"
                  : "  Rebuild with --rc-trace and run under MARCH_TRACE_GC=1 for its history.");
        march_abort(__func__);
    }
#endif
    if (gc_trace_on() && IS_HEAP_PTR(p))
        gc_emit("free", p, 0, 0, ((march_hdr *)p)->tag);
    /* A dead LINEAR binding reaches here through EFree, bypassing march_decrc,
     * and march_decrc is where a resource cell's destructor ran.  Without this
     * a dead RingBuf (or any FFI resource cell) would be shallow-freed: its
     * 40-byte cell gone, its backing store and every element it still held
     * leaked, silently.  No accepted program reached that path while every
     * resource cell was unrestricted or must-consume, but the moment one can
     * be dead (an affine buffer, a later relaxation) the leak is real, so the
     * same tag check march_decrc makes at zero is made here.  One predictable
     * branch on an already-cold path. */
    if (IS_HEAP_PTR(p)) march_run_resource_dtor(p);
    free(p);
}

#ifdef MARCH_RC_CHECKS
/* Sanitizer builds: the TRMC hole fill (ESetField, lib/tir/llvm_emit.ml)
 * calls this with the slot's previous contents.  The hole was stored null at
 * allocation and nothing may write it before the fill; a non-null value means
 * the cell was published or reused early, the window the null store exists
 * to keep safe.  Never emitted in a release build (the call changes the IR,
 * which the sanitize CAS tag already separates). */
void march_hole_fill_check(void *cell, int64_t field, void *prev) {
    if (prev == NULL) return;
    fprintf(stderr,
            "march: TRMC hole fill into cell %p field %lld found %p, not null — aborting\n",
            cell, (long long)field, prev);
    march_abort(__func__);
}
#endif

/* Pending-drop list of a flattened tail-call loop; see march_runtime.h.
 * Layout: a header (len, cap) followed by cap (release, value) pairs.  The
 * buffer is plain malloc memory owned by one invocation of one loop function,
 * never a March value, so it is invisible to live_allocs and to the RC paths. */
typedef struct {
    void (*release)(void *);
    void *v;
} march_tco_defer_item;

typedef struct {
    int64_t len;
    int64_t cap;
    march_tco_defer_item items[];
} march_tco_defer_buf;

void *march_tco_defer_push(void *buf, void (*release)(void *), void *v) {
    march_tco_defer_buf *b = (march_tco_defer_buf *)buf;
    if (b == NULL || b->len == b->cap) {
        int64_t cap = b ? b->cap * 2 : 16;
        march_tco_defer_buf *nb = (march_tco_defer_buf *)realloc(
            b, sizeof(march_tco_defer_buf) + (size_t)cap * sizeof(march_tco_defer_item));
        if (nb == NULL) {
            fprintf(stderr, "march: out of memory growing a tail-call pending-drop list\n");
            march_abort(__func__);
        }
        if (b == NULL) nb->len = 0;
        nb->cap = cap;
        b = nb;
    }
    b->items[b->len].release = release;
    b->items[b->len].v = v;
    b->len++;
    return b;
}

void march_tco_defer_drain(void *buf) {
    march_tco_defer_buf *b = (march_tco_defer_buf *)buf;
    if (b == NULL) return;
    for (int64_t i = b->len - 1; i >= 0; i--)
        b->items[i].release(b->items[i].v);
    free(b);
}

/* The callee half of the closure-call convention (march_clo_arg_retain in
 * march_runtime.h is the caller half): every closure caller, compiled or C,
 * KEEPS a boxed Float argument, while an apply fn owns its parameters. An
 * apply fn whose parameter is still erased (TVar after mono) cannot tell a
 * Float box from any other heap value statically, so its prologue
 * (Llvm_toplevel.emit_fn) calls this to take its own reference to a Float box.
 * Every other value is already the callee's and passes through. */
void march_clo_param_own(void *p) {
    if (IS_HEAP_PTR(p) && ((march_hdr *)p)->tag == MARCH_FLOAT_TAG)
        march_incrc(p);
}

/* The matching caller half for an ERASED argument: compiled code passing a
 * TVar value to a closure handed the callee a reference, which the callee
 * never consumes when the value is a Float box. Called BEFORE the call (a
 * non-Float argument is the callee's and may be freed during it); returns the
 * box for the caller to release afterwards, or NULL (a no-op release). */
void *march_clo_float_arg(void *p) {
    return (IS_HEAP_PTR(p) && ((march_hdr *)p)->tag == MARCH_FLOAT_TAG) ? p : NULL;
}

/* Non-atomic reference counting — for values provably local to one thread.
 * These must NOT be called on values that may be concurrently accessed from
 * another actor.  The callers (Perceus-generated code) guarantee this.
 *
 * Per-process arena bookkeeping (audit M4): march_alloc currently uses
 * plain calloc, so there is no per-process march_heap_t to update.  When
 * the per-process arena (runtime/march_heap.c) becomes the default
 * allocator, march_decrc_local's free-on-rc=0 path needs to call
 * march_heap_record_death(owning_heap, sizeof(*p)) so march_heap_should_gc
 * sees the dead bytes — without that the GC trigger never fires.  Tracked
 * by march_heap_record_death's existence; this comment is the marker for
 * where the call needs to land. */
/* Set on OS threads that run compiled March code OUTSIDE the scheduler
 * (e.g. HTTP thread-pool workers in runtime/march_http.c).  When set, the
 * "local" refcount ops below take the atomic path so values shared across
 * those threads (the pipeline closure, module-level string constants) are not
 * raced.  Without it, concurrent pool workers corrupt the heap (use-after-free,
 * SIGSEGV in march_string_concat). */
_Thread_local int march_tls_concurrent_rc = 0;
void march_rc_set_thread_concurrent(int on) { march_tls_concurrent_rc = on; }

/* Called by each scheduler worker thread on its native stack before it runs
 * any green thread (sched_thread_entry): make the allocator set up its
 * per-thread state now, where there is stack for it (see the caller). */
void march_alloc_thread_warm(void) {
#ifdef MARCH_USE_MIMALLOC
    (void)mi_heap_get_default();
    mi_free(mi_malloc(16));
#else
    free(malloc(16));
#endif
}

void march_incrc_local(void *p) {
    if (!IS_HEAP_PTR(p)) return;
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return;  /* see march_incrc */
    /* When called from a scheduler worker thread, multiple tasks may share the
     * same heap object (e.g. an Array backing parallel chunks).  Use atomic
     * increment to avoid a data race on the RC field.  Same for non-scheduler
     * threads explicitly flagged as running March code concurrently. */
    if (march_sched_in_scheduler() || march_tls_concurrent_rc) {
        march_incrc(p);
        return;
    }
    ((march_hdr *)p)->rc++;
    if (gc_trace_on())
        gc_emit("inc_ref", p, 0, ((march_hdr *)p)->rc, ((march_hdr *)p)->tag);
}

void march_decrc_local(void *p) {
    if (!IS_HEAP_PTR(p)) return;
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return;  /* see march_decrc */
    if (rc_marking()) { rc_mark(p); return; }
    /* Matching atomic path for the scheduler context (see march_incrc_local). */
    if (march_sched_in_scheduler() || march_tls_concurrent_rc) {
        march_decrc(p);
        return;
    }
    march_hdr *h = (march_hdr *)p;
    h->rc--;
    if (gc_trace_on())
        gc_emit(h->rc <= 0 ? "free" : "dec_ref", p, 0, h->rc, h->tag);
    if (h->rc <= 0) {
        if (h->rc < 0) {
            fprintf(stderr, "march: local RC underflow at %p — aborting\n", p);
            march_abort(__func__);
        }
        march_run_resource_dtor(p);
        MARCH_FREE_BUMP();
        free(p);
        /* TODO(audit-M4): when per-process arena becomes the default
         * allocator, plumb the owning march_heap_t* through to here and
         * call march_heap_record_death(heap, sz). */
    }
}

/* Sibling of march_decrc_local that reports whether the release freed the
 * object, for a caller that has work to do only on the path where it did
 * (Drop.run's closure-capture releases).
 *
 * It exists rather than reusing march_decrc_freed because the two differ in
 * ATOMICITY POLICY, not just in the return value: march_decrc_freed is
 * unconditionally atomic, while the "local" ops take a non-atomic fast path
 * off the scheduler.  Substituting one for the other at a site the compiler
 * previously emitted as march_decrc_local leaves that object decremented
 * atomically at one site and non-atomically at another, and a read-modify-write
 * pair split that way loses updates in both directions — a premature free.
 * Measured: swapping in march_decrc_freed at the closure-environment release,
 * with no other change and no child releases at all, took
 * test/native/node_discovery.march from 0 crashes in 60 runs to 21 in 40.
 * Mirror march_decrc_local's branch structure exactly; only the report is new.
 *
 * Returns 0 for a non-heap pointer — the opposite of march_decrc_freed, and
 * deliberately: "nothing was freed" is the answer that makes a caller skip its
 * child releases, which is the safe direction for a stack-promoted or
 * tagged-scalar value. */
int64_t march_decrc_local_freed(void *p) {
    if (!IS_HEAP_PTR(p)) return 0;
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return 0;  /* see march_decrc */
    if (rc_marking()) return rc_mark(p);
    if (march_sched_in_scheduler() || march_tls_concurrent_rc)
        return march_decrc_freed(p);
    march_hdr *h = (march_hdr *)p;
    h->rc--;
    if (gc_trace_on())
        gc_emit(h->rc <= 0 ? "free" : "dec_ref", p, 0, h->rc, h->tag);
    if (h->rc <= 0) {
        if (h->rc < 0) {
            fprintf(stderr, "march: local RC underflow at %p — aborting\n", p);
            march_abort(__func__);
        }
        march_run_resource_dtor(p);
        MARCH_FREE_BUMP();
        free(p);
        return 1;
    }
    return 0;
}

/* Last-reference tails for the compiler's inline refcount fast path
 * (lib/tir/llvm_rc_inline.ml). The inline code has ALREADY decremented the
 * count with an atomic sub and seen [prev] <= 1, so these must not decrement
 * again: they run exactly what march_decrc / march_decrc_local run at that
 * point. [prev] == 1 means the caller held the last reference and the object is
 * solely owned; [prev] < 1 is an underflow. The fast path only runs with GC
 * tracing resolved off, so no trace event is due here. */
__attribute__((noinline, cold, noreturn))
static void march_rc_last_underflow(void *p, int64_t prev, int local) {
    if (local)
        fprintf(stderr, "march: local RC underflow at %p — aborting\n", p);
    else
        fprintf(stderr, "march: RC underflow (rc was %lld) at %p — aborting\n",
                (long long)prev, p);
    march_abort(__func__);
}

/* The out-of-line remainder of a last-reference free: a negative-tag cell
 * (string stats, resource / task destructor), or a thread's first gauge bump. */
__attribute__((noinline, cold))
static void march_rc_last_free_slow(void *p, int32_t tag) {
    if (tag < 0) march_rc_last_special(p, tag);
    MARCH_FREE_BUMP();
    free(p);
}

/* Hot: one call per freed cell.  Everything but the tag test, the gauge and
 * the free is out of line and reached by a TAIL call, so the common
 * constructor-cell case runs without a stack frame and tail-calls the
 * allocator's free. */
void march_rc_last_atomic(void *p, int64_t prev) {
    if (__builtin_expect(prev != 1, 0)) march_rc_last_underflow(p, prev, 0);
    int32_t tag = ((march_hdr *)p)->tag;
    march_live_slot *s = march_live_self_fast();
    if (__builtin_expect(tag < 0 || s == NULL, 0)) { march_rc_last_free_slow(p, tag); return; }
    march_live_add(s, -1);
    free(p);
}

void march_rc_last_local(void *p, int64_t prev) {
    if (__builtin_expect(prev != 1, 0)) march_rc_last_underflow(p, prev, 1);
    int32_t tag = ((march_hdr *)p)->tag;
    march_live_slot *s = march_live_self_fast();
    if (__builtin_expect(tag < 0 || s == NULL, 0)) { march_rc_last_free_slow(p, tag); return; }
    march_live_add(s, -1);
    free(p);
}

/* Release one reference and report whether it was the LAST one, WITHOUT
 * freeing the cell.  Returns 1 when the caller held the only reference: the
 * count is now zero, no other thread can reach the cell, and the caller owns
 * its storage outright.  It must read whatever it needs from the cell and then
 * hand it to march_free_last.  Returns 0 when other references remain (the
 * caller must not touch the cell again), for an immortal cell, and for a value
 * that is not a heap pointer.
 *
 * This is what a synthesized deep drop (lib/tir/drop.ml) releases a record or
 * tuple with.  march_decrc_freed frees the shell at the last decrement, so a
 * drop built on it has to load every child field BEFORE it decrements, on the
 * shared path too, where they are thrown away: a 105-field record paid 75
 * loads and spills per shared release.  Deferring the free moves the loads
 * behind the "was last" branch; the shared path is the header test and one
 * atomic subtract.
 *
 * Unconditionally atomic, like march_decrc_freed, which it replaces at those
 * sites: the count is decremented the same way at every site that touches the
 * object (see march_decrc_local_freed above for what mixing policies costs).
 * The trace event is the one march_decrc_freed emits ("free" at the last
 * reference), so a gc trace is unchanged; march_free_last emits nothing. */
int64_t march_decrc_last(void *p) {
    if (!IS_HEAP_PTR(p)) return 0;
    if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return 0;
    if (rc_marking()) return rc_mark(p);
    int32_t tag  = ((march_hdr *)p)->tag;
    int64_t prev = atomic_fetch_sub_explicit(
        (_Atomic int64_t *)&((march_hdr *)p)->rc, 1, memory_order_acq_rel);
    if (gc_trace_on())
        gc_emit(prev <= 1 ? "free" : "dec_ref", p, 0, prev - 1, tag);
    if (prev == 1) return 1;
    if (prev < 1) {
        fprintf(stderr,
                "march: RC underflow in march_decrc_last (rc was %lld) at %p — aborting\n",
                (long long)prev, p);
        march_abort(__func__);
    }
    return 0;
}

/* Free a cell whose count march_decrc_last just took to zero: the tail of a
 * last-reference release (destructor / string stats for a reserved cell kind,
 * the live gauge, the free), with no decrement and no trace event. */
void march_free_last(void *p) {
    if (rc_marking()) return;   /* march_decrc_last marked it: keep the cell */
#ifdef MARCH_RC_CHECKS
    /* Sanitizer builds: the count must be exactly zero here.  Anything else
     * means the cell was resurrected or this is not the march_decrc_last
     * owner, and the free below would pull it out from under a live holder. */
    if (march_rc_peek(p) != 0) {
        fprintf(stderr,
                "march: march_free_last of a cell at %p whose count is %lld, not 0 — aborting\n",
                p, (long long)march_rc_peek(p));
        march_abort(__func__);
    }
#endif
    march_rc_last_atomic(p, 1);
}

/* ── Deep drop without deep recursion ────────────────────────────────────
 *
 * A synthesized deep-drop function (lib/tir/drop.ml, __drop$T) releases a
 * dying cell's children by calling their drop functions.  The last of those
 * calls is a tail call, compiled to a loop, so a list's spine costs no stack;
 * every other one is an ordinary call.  When the child's type leads back to
 * the parent's (JsonValue -> List(JsonValue) -> JsonValue, a tree's left
 * subtree), each level of nesting in the VALUE was another frame: freeing a
 * JSON document 5,000 arrays deep overflowed a debug build's green-thread
 * stack (about 20,000 in a release build), however the value was made.
 *
 * For such a type Drop emits __dropd$T(x, depth), which passes depth + 1 to
 * a nested child's __dropd$U and the same depth to its tail call, and
 * __drop$T(x) = __dropd$T(x, 0).  Past a fixed depth (Drop's
 * [nest_depth_limit]) it calls this function instead.  The first call on a
 * green thread runs the child's drop from depth 0 and then drains whatever
 * that queued; a call made while that is under way only queues.  So the
 * stack holds at most twice that many nested drops, and the rest of the
 * value waits on the heap.  Freeing order does not matter: everything queued
 * is already unreachable.  Ordinary values never get here and pay only the
 * depth argument.
 *
 * The state is per green thread: a drop function checks for a yield at
 * entry, so a green thread can be switched out mid-drop and resumed on
 * another OS thread.  Off any green thread it is thread-local. */
typedef void (*march_drop_fn)(void *);
typedef struct { void *p; march_drop_fn f; } march_drop_item;

static _Thread_local int    drop_draining_main;
static _Thread_local size_t drop_len_main, drop_cap_main;
static _Thread_local void  *drop_q_main;

void march_drop_nested(void *child, void (*drop)(void *)) {
    march_proc *proc = march_sched_current();
    int    *draining = proc ? &proc->drop_depth : &drop_draining_main;
    size_t *len      = proc ? &proc->drop_len   : &drop_len_main;
    size_t *cap      = proc ? &proc->drop_cap   : &drop_cap_main;
    void  **q        = proc ? &proc->drop_q     : &drop_q_main;
    if (*draining) {
        if (*len == *cap) {
            size_t ncap = *cap ? *cap * 2 : 256;
            void *nq = realloc(*q, ncap * sizeof(march_drop_item));
            if (!nq) {
                fprintf(stderr, "march: out of memory queueing a nested drop\n");
                march_abort(__func__);
            }
            *q = nq;
            *cap = ncap;
        }
        ((march_drop_item *)*q)[(*len)++] = (march_drop_item){ child, drop };
        return;
    }
    *draining = 1;
    drop(child);
    /* The green thread may have moved to another OS thread while drop() ran,
     * but its state moved with it (it lives on the proc), so these pointers
     * still name this green thread's queue. */
    while (*len > 0) {
        march_drop_item it = ((march_drop_item *)*q)[--(*len)];
        it.f(it.p);
    }
    *draining = 0;
}

/* march_panic: a panic unwinds out of whatever was running, so a drain it
 * interrupted would leave the flag set for good, and every later deep drop
 * on this green thread would only queue.  (A drop function does not panic;
 * this is the same guard log_depth has.)  Anything left queued is drained by
 * the next deep drop. */
void march_drop_depth_reset(void) {
    march_proc *proc = march_sched_current();
    if (proc) proc->drop_depth = 0; else drop_draining_main = 0;
}

/* ── IOList hash ─────────────────────────────────────────────────────── */

/* IOList variant tags (must match iolist.march stdlib):
     0 = Empty
     1 = Str(String)          field[0] at offset 16
     2 = Segments(List(IOList)) field[0] at offset 16
   List variant tags:
     0 = Nil
     1 = Cons(head, tail)     head at offset 16, tail at offset 24 */
static uint64_t piolist_hash_walk(void *iol, uint64_t h) {
    static const uint64_t FNV_PRIME  = UINT64_C(1099511628211);
    static const uint64_t FNV_OFFSET = UINT64_C(14695981039346656037);
    if (!h) h = FNV_OFFSET; /* unused — caller passes offset */
    if (!iol) return h;
    int32_t tag = *(int32_t *)((char *)iol + 8);
    if (tag == 1) { /* Str(String) */
        march_string *s = *(march_string **)((char *)iol + 16);
        if (s) {
            for (int64_t i = 0; i < s->len; i++) {
                h ^= (uint64_t)(unsigned char)s->data[i];
                h *= FNV_PRIME;
            }
        }
    } else if (tag == 2) { /* Segments(List(IOList)) */
        void *list = *(void **)((char *)iol + 16);
        while (list) {
            int32_t ltag = *(int32_t *)((char *)list + 8);
            if (ltag != 1) break; /* Nil */
            void *head = *(void **)((char *)list + 16);
            list       = *(void **)((char *)list + 24);
            h = piolist_hash_walk(head, h);
        }
    }
    /* tag == 0 (Empty) — nothing to hash */
    return h;
}

void *march_iolist_hash_fnv1a(void *iol) {
    static const uint64_t FNV_OFFSET = UINT64_C(14695981039346656037);
    uint64_t h = piolist_hash_walk(iol, FNV_OFFSET);
    char buf[17];
    snprintf(buf, sizeof(buf), "%016" PRIx64, h);
    return march_string_lit(buf, 16);
}

/* ── Strings ─────────────────────────────────────────────────────────── */

/* march_string layout: [rc:i64][tag:i32][pad:i32][len:i64][data:char[]]
 * The tag word (offset 8) carries MARCH_STRING_TAG so the cell is
 * distinguishable from ADT/tuple/record cells in the type-erased
 * march_value_to_string path. */
void *march_string_alloc(int64_t len) {
    march_string *s = march_obj_malloc(sizeof(march_string) + (size_t)len + 1);
    if (!s) {
        march_debug_report_oom("march_string_alloc", len);
        fputs("march: out of memory\n", stderr); exit(1);
    }
    s->rc  = 1;
    s->tag = MARCH_STRING_TAG;
    s->pad = 0;
    s->len = len;
    MARCH_ALLOC_BUMP();
    if (str_stats_on()) str_stats_alloc(len);
    /* Strings are the commonest leaked object and the gauge above counts
     * them, so the trace must see their births too (it did not until the
     * site-id work, 2026-10-06: every string history began at its first
     * inc_ref, with no allocation site). */
    if (gc_trace_on()) gc_emit("alloc", s, len, 1, MARCH_STRING_TAG);
    return s;
}

void *march_string_lit(const char *utf8, int64_t len) {
    march_string *s = march_string_alloc(len);
    march_str_copy(s->data, utf8, (size_t)len);
    s->data[len] = '\0';
    return s;
}

/* Get-or-create the single immortal march_string for one literal site.
 * See march_runtime.h for why literals must not allocate per evaluation.
 * Thread-safe: two threads reaching a cold cell both build a string, the
 * CAS loser frees its copy and adopts the winner's, so every caller
 * observes the same pointer. */
void *march_string_lit_static(const char *utf8, int64_t len, void **cell) {
    _Atomic(void *) *slot = (_Atomic(void *) *)cell;
    void *cached = atomic_load_explicit(slot, memory_order_acquire);
    if (cached) return cached;
    march_string *s = march_string_alloc(len);
    memcpy(s->data, utf8, (size_t)len);
    s->data[len] = '\0';
    s->rc = MARCH_RC_IMMORTAL;
    void *winner = NULL;
    if (atomic_compare_exchange_strong_explicit(
            slot, &winner, (void *)s, memory_order_acq_rel, memory_order_acquire)) {
        /* Lives for the program: the report lists it apart from leaks. */
        if (gc_trace_on()) gc_emit("immortal", s, 0, MARCH_RC_IMMORTAL, MARCH_STRING_TAG);
        return s;
    }
    MARCH_FREE_BUMP();
    if (gc_trace_on()) gc_emit("free", s, 0, 0, MARCH_STRING_TAG);
    free(s);
    return winner;
}

/* See march_runtime.h.  The CAS loser cannot free its string: [init] may
 * have returned a string that something else also holds (`let a = b`), and
 * it is immortal by now in any case. */
void *march_module_let_string(void **cell, void *(*init)(void)) {
    _Atomic(void *) *slot = (_Atomic(void *) *)cell;
    void *cached = atomic_load_explicit(slot, memory_order_acquire);
    if (cached) return cached;
    void *s = init();
    if (!IS_HEAP_PTR(s)) return s;
    if (march_rc_peek(s) < MARCH_RC_IMMORTAL) {
        __atomic_store_n(&((march_hdr *)s)->rc, MARCH_RC_IMMORTAL, __ATOMIC_RELAXED);
        if (gc_trace_on()) gc_emit("immortal", s, 0, MARCH_RC_IMMORTAL, MARCH_STRING_TAG);
    }
    void *winner = NULL;
    if (atomic_compare_exchange_strong_explicit(
            slot, &winner, s, memory_order_acq_rel, memory_order_acquire))
        return s;
    return winner;
}

/* See march_runtime.h. */
void *march_module_let_value(void **cell, void *(*init)(void), void (*drop)(void *)) {
    _Atomic(void *) *slot = (_Atomic(void *) *)cell;
    void *cached = atomic_load_explicit(slot, memory_order_acquire);
    if (cached) return cached;
    void *v = init();
    if (!IS_HEAP_PTR(v)) return v;
    march_immortalize_value(v, drop);
    void *winner = NULL;
    if (atomic_compare_exchange_strong_explicit(
            slot, &winner, v, memory_order_acq_rel, memory_order_acquire))
        return v;
    return winner;
}

/* Two digits per step from a 200-byte pair table, written straight into the
 * result.  Until 2026-12 this was snprintf("%lld"), which takes the locale
 * lock on every call -- 7% of a 50-row ~H page. */
static const char march_dec_pairs[201] =
    "00010203040506070809101112131415161718192021222324252627282930313233343536373839"
    "40414243444546474849505152535455565758596061626364656667686970717273747576777879"
    "8081828384858687888990919293949596979899";

void *march_int_to_string(int64_t n) {
    uint64_t u = n < 0 ? (uint64_t)0 - (uint64_t)n : (uint64_t)n;
    char tmp[24];
    char *e = tmp + sizeof tmp, *p = e;
    while (u >= 100) {
        unsigned r = (unsigned)(u % 100);
        u /= 100;
        p -= 2; memcpy(p, march_dec_pairs + 2 * r, 2);
    }
    if (u >= 10) { p -= 2; memcpy(p, march_dec_pairs + 2 * u, 2); }
    else         { *--p = (char)('0' + u); }
    if (n < 0) *--p = '-';
    int64_t len = (int64_t)(e - p);
    march_string *s = march_string_alloc(len);
    memcpy(s->data, p, (size_t)len);
    s->data[len] = '\0';
    return s;
}

/* Byte-for-byte reproduce the interpreter's OCaml `string_of_float`
 * (eval.ml), which is `valid_float_lexem (format_float "%.12g" f)`:
 *   - `%.12g` gives the same 12-significant-digit form as OCaml's
 *     format_float (both defer to the platform libc);
 *   - valid_float_lexem appends a bare '.' when every character is a
 *     digit or leading '-', so a whole number prints "1." not "1"/"1.0".
 * The old `%g` (6 sig-figs, and no trailing dot) diverged from the
 * interpreter on both precision and whole numbers — the golden oracle
 * (specs/lang/golden/g09_float_show.march) now pins the agreement.
 * Shared by march_float_to_string and march_print_float so the two cannot
 * drift. Writes into [buf] (64 bytes) and returns the length. */
static void sf_shortest(double v, uint64_t *f, int *e);

/* `%.12g` of a normal, nonzero, finite f without snprintf (~6x faster), or
 * -1 to ask the caller for snprintf.  Writes at most 20 bytes.
 *
 * %.12g rounds f's EXACT binary value to 12 significant digits.  This rounds
 * f's shortest round-trip decimal d (sf_shortest, at most 17 digits) instead.
 * The two agree unless f and d fall on opposite sides of a 12-digit rounding
 * midpoint.  d is within half an ulp of f, and for a normal double half an
 * ulp is below 2^-53 * f < 1.12e-4 units of the 12th significant digit, so
 * when d's digits past the 12th (as a 5-digit number T, d being at most 17
 * digits) are more than 12 away from the midpoint 50000, f is on the same
 * side as d.  Inside that band (about 1 value in 2000 with more than 12
 * digits, none with 12 or fewer), and for subnormals, whose ulp is not
 * small relative to their value, it returns -1.
 *
 * The layout is C's %g: scientific when the decimal exponent X is below -4
 * or at least the precision (12), trailing zeros and a bare '.' dropped, and
 * an exponent of at least two digits. */
static int march_format_g12_fast(char *buf, double f) {
    uint64_t bits;
    memcpy(&bits, &f, 8);
    int bq = (int)((bits >> 52) & 0x7ff);
    char *o = buf;
    if (bits >> 63) *o++ = '-';
    if ((bits << 1) == 0) { *o++ = '0'; *o = '\0'; return (int)(o - buf); }   /* 0, -0 */
    if (bq == 0 || bq == 0x7ff) return -1;          /* subnormal, inf/NaN */
    uint64_t m;
    int e;
    sf_shortest(fabs(f), &m, &e);
    char dig[20];
    int n = 0;
    { char rev[20]; int r = 0; do { rev[r++] = (char)('0' + m % 10); m /= 10; } while (m); while (r) dig[n++] = rev[--r]; }
    int x = e + n - 1;                               /* decimal exponent of the first digit */
    uint64_t head = 0;
    for (int i = 0; i < 12; i++) head = head * 10 + (uint64_t)(i < n ? dig[i] - '0' : 0);
    if (n > 12) {
        int64_t t = 0;
        for (int i = 12; i < 17; i++) t = t * 10 + (i < n ? dig[i] - '0' : 0);
        if (t >= 50000 - 12 && t <= 50000 + 12) return -1;
        if (t > 50000 && ++head == 1000000000000ULL) { head = 100000000000ULL; x++; }
    }
    int k = 12;                                      /* significant digits left */
    while (k > 1 && head % 10 == 0) { head /= 10; k--; }
    for (int i = k - 1; i >= 0; i--) { dig[i] = (char)('0' + head % 10); head /= 10; }
    if (x < -4 || x >= 12) {
        *o++ = dig[0];
        if (k > 1) { *o++ = '.'; memcpy(o, dig + 1, (size_t)(k - 1)); o += k - 1; }
        *o++ = 'e';
        *o++ = x < 0 ? '-' : '+';
        int ax = x < 0 ? -x : x;
        if (ax >= 100) *o++ = (char)('0' + ax / 100);
        *o++ = (char)('0' + ax / 10 % 10);
        *o++ = (char)('0' + ax % 10);
    } else if (x >= 0) {
        for (int i = 0; i <= x; i++) *o++ = i < k ? dig[i] : '0';
        if (k > x + 1) { *o++ = '.'; memcpy(o, dig + x + 1, (size_t)(k - x - 1)); o += k - x - 1; }
    } else {
        *o++ = '0'; *o++ = '.';
        for (int i = -1; i > x; i--) *o++ = '0';
        memcpy(o, dig, (size_t)k); o += k;
    }
    *o = '\0';
    return (int)(o - buf);
}

static int march_format_float_ocaml(char *buf, double f) {
    /* NaN has no meaningful sign: glibc prints a sign-bit-set NaN (x86's
     * default NaN from inf - inf) as "-nan" and arm64's as "nan".  Print "nan"
     * everywhere, as the interpreter and the JS runtime do. */
    if (isnan(f)) { memcpy(buf, "nan", 4); return 3; }
    int len = march_format_g12_fast(buf, f);
    if (len < 0) len = snprintf(buf, 64, "%.12g", f);
    if (len < 0) len = 0;
    if (len > 63) len = 63;
    int bare_int = 1;
    for (int i = 0; i < len; i++) {
        char c = buf[i];
        if (!((c >= '0' && c <= '9') || c == '-')) { bare_int = 0; break; }
    }
    if (bare_int && len > 0 && len < 63) {
        buf[len++] = '.';
        buf[len] = '\0';
    }
    return len;
}

void *march_float_to_string(double f) {
    char buf[64];
    int len = march_format_float_ocaml(buf, f);
    return march_string_lit(buf, len);
}

/* Checked float division.  Unlike integer sdiv, LLVM's fdiv follows IEEE 754
 * and returns ±infinity or NaN on division by zero — no hardware trap.
 * The compiled backend calls this helper instead of emitting a raw fdiv so
 * that `1.0 / 0.0` and `1.0 /. 0.0` behave consistently with the interpreter
 * (which raises "division by zero").
 *
 * NOTE: We check for exact 0.0 (bit-for-bit), matching OCaml's `b <> 0.0`
 * guard in eval.ml.  Subnormal divisors are allowed through intentionally. */
void march_panic_owned(void *s);  /* defined below, under "Panic" */
double march_checked_fdiv(double a, double b) {
    /* A panic, like march_checked_div_op, not exit(1): exit took the whole
     * process down, so a float division by zero inside a test failed the
     * entire runner and inside a supervised actor skipped supervision. */
    if (b == 0.0) { march_panic_owned(march_string_lit("division by zero", 16)); return 0.0; }
    return a / b;
}

void *march_bool_to_string(int64_t b) {
    return b ? march_string_lit("true", 4) : march_string_lit("false", 5);
}

void *march_string_concat(void *a, void *b) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    int64_t total;
    /* Bug fix: sa->len + sb->len can overflow int64_t for very large strings,
     * wrapping to a small value and causing the subsequent malloc to allocate
     * far less memory than the memcpy writes.  Abort cleanly instead. */
    if (__builtin_add_overflow(sa->len, sb->len, &total)) {
        fputs("march: runtime error: string too large (concat overflow)\n", stderr); exit(1);
    }
    march_string *s = march_string_alloc(total);
    march_str_copy(s->data, sa->data, (size_t)sa->len);
    march_str_copy(s->data + sa->len, sb->data, (size_t)sb->len);
    s->data[total] = '\0';
    return s;
}

/* ── Ord: compare — returns -1 / 0 / 1 ─────────────────────────────────── */

int64_t march_compare_int(int64_t x, int64_t y) {
    return (x > y) - (x < y);
}

/* `compare` on Float (and the `compare_float` builtin): a total preorder that
 * matches the interpreter (OCaml's Float.compare). NaN equals NaN and is LESS
 * than every non-NaN value; otherwise the IEEE order, so -0.0 and +0.0 compare
 * equal. A plain `(x > y) - (x < y)` returned 0 for any NaN operand, making NaN
 * "equal" to everything and breaking sorts / Map keys built on compare.
 * `==` / `<` stay IEEE (they are lowered inline with fcmp, not through here). */
int64_t march_compare_float(double x, double y) {
    int xn = x != x, yn = y != y;
    if (xn || yn) return yn - xn;
    return (x > y) - (x < y);
}

/* IEEE three-way compare (0 when either operand is NaN): the ordering the
 * erased relational operators (`<`/`<=`/`>`/`>=` via [march_poly_compare])
 * and SIMD lane ordering have always used. Kept separate from
 * [march_compare_float] so the NaN-total `compare` fix does not turn an
 * erased `nan < 1.0` true. */
static int64_t march_ieee_compare_double(double x, double y) {
    return (x > y) - (x < y);
}

/* ── Boxed Float (float-boxing design, stage 1 — additive) ─────────────── */

/* Heap-box a Float for storage in a type-erased (ptr) slot: a 24-byte cell
 * tagged MARCH_FLOAT_TAG, discriminable from tagged ints (odd) and ADT/record
 * cells (tag >= 0). Perceus treats it as an ordinary heap value. Nothing emits
 * this yet — the codegen flip that populates erased slots with boxes is
 * stage 2 (specs/plans/2026-07-13-float-boxing-design.md). */
void *march_alloc_float(double v) {
    march_float_box *b = (march_float_box *)march_alloc(sizeof(march_float_box));
    b->tag = MARCH_FLOAT_TAG;
    b->val = v;
    return b;
}

double march_unbox_float(void *p) {
    return ((march_float_box *)p)->val;
}

/* ── Boxed SIMD vector (128-bit) ─────────────────────────────────────── */

/* Heap-box a 128-bit SIMD vector for storage in a type-erased (ptr) slot: a
 * 32-byte leaf cell tagged MARCH_SIMD_TAG with the vector kind in the hdr pad
 * slot and the 16-byte payload at offset 16 (16-aligned). No interior
 * pointers, so the ordinary rc==0 free path (march_decrc / march_free) frees
 * it with no special-case walk — see those functions' tag switches, which
 * handle MARCH_STRING_TAG/MARCH_RESOURCE_TAG specially but need no case for
 * MARCH_SIMD_TAG. */
void *march_simd_alloc(int64_t kind) {
    void *p = march_alloc(32);
    march_hdr *h = (march_hdr *)p;
    h->tag = MARCH_SIMD_TAG;
    h->pad = (int32_t)kind;
    return p;
}

void march_simd_bounds_panic(int64_t i, int64_t lanes, int64_t len) {
    fprintf(stderr,
        "march: runtime error: simd load/store out of bounds (index %lld, lanes %lld, length %lld)\n",
        (long long)i, (long long)lanes, (long long)len);
    exit(1);
}

/* Lane-index panic for extract/replace with a DYNAMIC index the refinement
 * checker could not prove in range (an unprovable obligation is silently
 * Skipped, so it is not a backstop). Separate from
 * march_simd_bounds_panic because the load/store message's (index, lanes,
 * length) triple would describe the wrong rule here: the lane rule is
 * simply 0 <= i < lanes. The interpreter raises its own error for the
 * same case (eval.ml's simd_*_extract/replace arms). */
void march_simd_lane_panic(int64_t i, int64_t lanes) {
    fprintf(stderr,
        "march: runtime error: simd lane index out of bounds (index %lld, lanes %lld)\n",
        (long long)i, (long long)lanes);
    exit(1);
}

/* SIMD vector kind byte (see MARCH_SIMD_TAG's doc comment): 0=f32x4 1=f64x2
 * 2=i32x4 3=i64x2 4=u8x16, stored in the hdr pad slot. Shared by
 * [march_poly_eq]/[march_poly_compare] (generic erased-slot compare) below
 * and any other tag-dispatched consumer that needs to interpret a SIMD
 * box's 16-byte payload (offset 16) by lane. */

/* Lane-wise equality by kind. Floats use the native `==` operator so a NaN
 * lane compares unequal (matches the interpreter's OCaml `<>` on VF32x4/
 * VF64x2 arrays) and +0.0/-0.0 compare equal (IEEE `==`, not bit-identity —
 * matches [impl Eq(F32x4)]'s per-lane `simd_f32x4_extract(...) ==
 * simd_f32x4_extract(...)` chain, itself ordinary Float `==`). Integer
 * kinds compare exactly (a plain memcmp would also work for them, but the
 * explicit per-lane loop keeps every kind's comparator shaped the same). */
static int64_t march_simd_eq(void *a, void *b) {
    int32_t ka = ((march_hdr *)a)->pad, kb = ((march_hdr *)b)->pad;
    if (ka != kb) return 0;
    const char *pa = (const char *)a + 16, *pb = (const char *)b + 16;
    switch (ka) {
        case 0: { /* f32x4 */
            float fa[4], fb[4];
            memcpy(fa, pa, sizeof(fa)); memcpy(fb, pb, sizeof(fb));
            for (int i = 0; i < 4; i++) if (fa[i] != fb[i]) return 0;
            return 1;
        }
        case 1: { /* f64x2 */
            double da[2], db[2];
            memcpy(da, pa, sizeof(da)); memcpy(db, pb, sizeof(db));
            for (int i = 0; i < 2; i++) if (da[i] != db[i]) return 0;
            return 1;
        }
        case 2: /* i32x4 */
        case 3: /* i64x2 */
        case 4: /* u8x16 */
            return memcmp(pa, pb, 16) == 0 ? 1 : 0;
        default: return 0;
    }
}

/* Ordered lane-wise compare by kind, for [march_poly_compare]'s total-order
 * contract: different kinds order by kind index (arbitrary but total and
 * stable); same kind orders lexicographically lane 0..N-1, each lane via
 * [march_compare_int]/[march_ieee_compare_double] ("0 for unordered/equal,
 * else sign of difference" — a NaN lane compares as 0/unordered against
 * everything, including itself, same as [march_poly_compare]'s boxed-float
 * arm; NOT the NaN-total [march_compare_float] that `compare` uses). */
static int64_t march_simd_compare(void *a, void *b) {
    int32_t ka = ((march_hdr *)a)->pad, kb = ((march_hdr *)b)->pad;
    if (ka != kb) return march_compare_int(ka, kb);
    const char *pa = (const char *)a + 16, *pb = (const char *)b + 16;
    switch (ka) {
        case 0: { /* f32x4 */
            float fa[4], fb[4];
            memcpy(fa, pa, sizeof(fa)); memcpy(fb, pb, sizeof(fb));
            for (int i = 0; i < 4; i++) {
                int64_t c = march_ieee_compare_double((double)fa[i], (double)fb[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        case 1: { /* f64x2 */
            double da[2], db[2];
            memcpy(da, pa, sizeof(da)); memcpy(db, pb, sizeof(db));
            for (int i = 0; i < 2; i++) {
                int64_t c = march_ieee_compare_double(da[i], db[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        case 2: { /* i32x4 */
            int32_t ia[4], ib[4];
            memcpy(ia, pa, sizeof(ia)); memcpy(ib, pb, sizeof(ib));
            for (int i = 0; i < 4; i++) {
                int64_t c = march_compare_int(ia[i], ib[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        case 3: { /* i64x2 */
            int64_t ia[2], ib[2];
            memcpy(ia, pa, sizeof(ia)); memcpy(ib, pb, sizeof(ib));
            for (int i = 0; i < 2; i++) {
                int64_t c = march_compare_int(ia[i], ib[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        case 4: { /* u8x16 */
            const uint8_t *ua = (const uint8_t *)pa, *ub = (const uint8_t *)pb;
            for (int i = 0; i < 16; i++) {
                int64_t c = march_compare_int((int64_t)ua[i], (int64_t)ub[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        default: return 0;
    }
}

int64_t march_compare_string(void *a, void *b) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    size_t min_len = sa->len < sb->len ? (size_t)sa->len : (size_t)sb->len;
    int cmp = memcmp(sa->data, sb->data, min_len);
    if (cmp != 0) return cmp > 0 ? 1 : -1;
    if (sa->len < sb->len) return -1;
    if (sa->len > sb->len) return 1;
    return 0;
}

/* ── Hash ────────────────────────────────────────────────────────────────── */

/* All hashes are masked to 62 bits (non-negative, <= 2^62-1). The
 * tree-walking interpreter's Int is a 63-bit OCaml native int, so a full
 * uint64 hash cannot be represented there identically; masking to 62 bits
 * lands the value in a range BOTH backends represent exactly, giving
 * cross-backend hash() equality (the interpreter reimplements these same
 * algorithms + mask in lib/eval/eval.ml). Hash values are never persisted
 * or wire-serialized (in-memory hashtable use only) and stdlib masks
 * further to 30 bits, so narrowing the range is harmless. */
#define MARCH_HASH_MASK UINT64_C(0x3FFFFFFFFFFFFFFF)

int64_t march_hash_int(int64_t x) {
    /* Finalizer from splitmix64 */
    uint64_t v = (uint64_t)x;
    v ^= v >> 30; v *= UINT64_C(0xbf58476d1ce4e5b9);
    v ^= v >> 27; v *= UINT64_C(0x94d049bb133111eb);
    v ^= v >> 31;
    return (int64_t)(v & MARCH_HASH_MASK);
}

int64_t march_hash_float(double x) {
    uint64_t bits;
    /* -0.0 == 0.0, so it must hash as 0.0 (equal keys hash equal). */
    if (x == 0.0) x = 0.0;
    memcpy(&bits, &x, sizeof(bits));
    /* march_hash_int already masks. */
    return march_hash_int((int64_t)bits);
}

int64_t march_hash_string(void *s) {
    march_string *ms = (march_string *)s;
    /* FNV-1a 64-bit */
    uint64_t h = UINT64_C(14695981039346656037);
    for (int64_t i = 0; i < ms->len; i++) {
        h ^= (uint8_t)ms->data[i];
        h *= UINT64_C(1099511628211);
    }
    return (int64_t)(h & MARCH_HASH_MASK);
}

int64_t march_hash_bool(int64_t b) { return b; }

int64_t march_string_eq(void *a, void *b) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    return sa->len == sb->len && memcmp(sa->data, sb->data, (size_t)sa->len) == 0 ? 1 : 0;
}

/* Equality for a value of statically-unknown (generic / TVar) type, as stored
 * in a polymorphic slot.  Used by structural-eq codegen for generic ADT fields,
 * where the static type gives no comparison strategy.  Dispatch on the runtime
 * shape:
 *   - identical bits (same pointer or same tagged immediate) -> equal;
 *   - any tagged immediate (low bit set) or non-heap value -> compare by value
 *     (handled by the identity check above; differing immediates are not equal);
 *   - two heap strings (MARCH_STRING_TAG) -> compare by content;
 *   - other heap values (nested ADTs/records reached through an erased slot) ->
 *     fall back to identity, since a full structural compare needs static type
 *     info unavailable here.  This is no worse than the previous pointer compare
 *     and fixes the common case of generic containers of strings. */
int64_t march_poly_eq(void *a, void *b) {
    if (a == b) return 1;
    if (!IS_HEAP_PTR(a) || !IS_HEAP_PTR(b)) return 0;
    int32_t ta = ((march_hdr *)a)->tag, tb = ((march_hdr *)b)->tag;
    if (ta == MARCH_STRING_TAG && tb == MARCH_STRING_TAG)
        return march_string_eq(a, b);
    /* Boxed floats compare by VALUE, not box identity — two distinct boxes of
     * 3.5 are equal (float-boxing design). Also fixes the historical hazard
     * where two distinct raw-float-bit patterns got dereferenced here. */
    if (ta == MARCH_FLOAT_TAG && tb == MARCH_FLOAT_TAG)
        return march_unbox_float(a) == march_unbox_float(b) ? 1 : 0;
    /* Boxed SIMD vectors (MARCH_SIMD_TAG, march_simd_alloc): compare by lane
     * VALUE, not box identity — without this arm two distinct boxes holding
     * the same lanes fell through to the `return 0` default (silently
     * "not equal" for content that IS equal), and worse, a compiled generic
     * comparison of two DIFFERENT vectors could read as equal via whatever
     * the caller's fallback happened to be. See march_simd_eq's doc comment
     * for the exact lane-compare semantics (NaN != NaN, +0.0 == -0.0). */
    if (ta == MARCH_SIMD_TAG && tb == MARCH_SIMD_TAG)
        return march_simd_eq(a, b);
    /* Two payload atoms (`:ok(7)`) reached through an erased slot. */
    if (ta == MARCH_ATOM_TAG && tb == MARCH_ATOM_TAG)
        return march_atom_eq(a, b);
    return 0;
}

/* Ordered generic compare for erased-slot operands (-1/0/1). See the header
 * doc. Nothing calls this yet — the fallback_cmp codegen wiring is stage 2. */
int64_t march_poly_compare(void *a, void *b) {
    if (a == b) return 0;
    /* Tagged immediates (odd low bit) → untag and integer-compare. A raw heap
     * ptr on one side and a tagged int on the other cannot be ordered
     * meaningfully; the tagged-vs-tagged case is the real one. */
    int a_imm = ((uintptr_t)a & 1u) != 0;
    int b_imm = ((uintptr_t)b & 1u) != 0;
    if (a_imm && b_imm) {
        int64_t ia = (intptr_t)a >> 1, ib = (intptr_t)b >> 1;
        return march_compare_int(ia, ib);
    }
    if (!IS_HEAP_PTR(a) || !IS_HEAP_PTR(b)) return 0;
    int32_t ta = ((march_hdr *)a)->tag, tb = ((march_hdr *)b)->tag;
    if (ta == MARCH_FLOAT_TAG && tb == MARCH_FLOAT_TAG)
        return march_ieee_compare_double(march_unbox_float(a), march_unbox_float(b));
    if (ta == MARCH_STRING_TAG && tb == MARCH_STRING_TAG)
        return march_compare_string(a, b);
    /* Boxed SIMD vectors: same rationale as march_poly_eq's arm above — a
     * lane-wise total order (kind, then lexicographic by lane) instead of
     * meaningless box-identity comparison. See march_simd_compare. */
    if (ta == MARCH_SIMD_TAG && tb == MARCH_SIMD_TAG)
        return march_simd_compare(a, b);
    return 0;  /* structural order needs static type info unavailable here */
}

int64_t march_string_byte_length(void *s) {
    return s ? ((march_string *)s)->len : 0;
}

/* Random access to a single byte, as 0..255.
 *
 * Exists so that a scanner (JSON, TOML, YAML, XML ...) can inspect the input
 * one byte at a time WITHOUT allocating.  The alternative available in March
 * before this — string_split(s, "") or string_slice(s, i, 1) — allocates a
 * heap string per byte inspected, which is what made Json.parse allocate
 * ~2 strings per input byte regardless of how many strings the document
 * actually contained.
 *
 * Out-of-range (negative, or >= len) returns -1 rather than trapping: a
 * scanner's natural loop condition is "read until something that isn't part of
 * this token", and -1 is not a valid byte, so end-of-input falls out of the
 * same comparison as any other terminator with no separate length check. */
int64_t march_string_byte_at(void *s, int64_t i) {
    march_string *ss = (march_string *)s;
    if (!ss || i < 0 || i >= ss->len) return -1;
    return (int64_t)(unsigned char)ss->data[i];
}

int64_t march_string_is_empty(void *s) {
    return (!s || ((march_string *)s)->len == 0) ? 1 : 0;
}

/* Returns Option(Int) using the niche representation: None=0, Some(n)=(n<<1)|1.
 *
 * March integers are 63-bit (the low bit is the immediate tag), so the valid
 * range is [-2^62, 2^62-1].  We must reject anything outside that range BEFORE
 * the (n<<1)|1 tag, otherwise the shift overflows the sign bit and silently
 * returns a corrupt Some(garbage) — e.g. "4611686018427387904" (2^62) would
 * come back as Some(-4611686018427387904).  The interpreter (int_of_string,
 * 63-bit OCaml int) rejects these as None, so we match it here.
 *
 * The grammar is the same on every backend: the whole string, by length, is
 * `[+-]?[0-9]+`.  Hand-scanned rather than strtoll, which skips leading
 * whitespace and stops at an embedded NUL. */
void *march_string_to_int(void *s) {
    march_string *str = (march_string *)s;
    const char *p = str->data, *e = str->data + str->len;
    int neg = 0;
    if (p < e && (*p == '+' || *p == '-')) { neg = *p == '-'; p++; }
    if (p == e) return (void *)0;  /* None: no digits */
    /* The magnitude may reach 2^62 (for -2^62); anything past it is out of
     * range. Checked BEFORE the multiply, so acc * 10 + d never exceeds
     * 2^62 and cannot wrap uint64 (a check after it let 20-digit inputs
     * such as "18446744073709551620" wrap to Some(4)). */
    const uint64_t limit = UINT64_C(1) << 62;
    uint64_t acc = 0;
    for (; p < e; p++) {
        if (*p < '0' || *p > '9') return (void *)0;  /* None: not decimal */
        uint64_t d = (uint64_t)(*p - '0');
        if (acc > (limit - d) / 10) return (void *)0;  /* None: out of range */
        acc = acc * 10 + d;
    }
    if (!neg && acc == limit) return (void *)0;  /* 2^62 itself */
    int64_t n = neg ? -(int64_t)acc : (int64_t)acc;
    return (void *)(((uint64_t)n << 1) | 1);  /* Some(n) */
}

/* Returns a new String by joining all String elements of a March List(String)
 * with the given separator.
 *
 * March List(String) layout:
 *   Nil  tag=0, no fields → 16 bytes
 *   Cons tag=1, 2 ptr fields at offsets 16 (head String) and 24 (tail List)
 */
/* Three-way concat: sum the lengths, allocate once, copy once.
 *
 * A left-deep `++` chain re-copies the growing prefix at every link, so k parts
 * cost k-1 allocations and O(k^2) bytes copied.  Folding the chain in groups of
 * three (desugar.ml) brings that to ceil((k-1)/2) allocations, halving both the
 * allocation count and the intermediate copying at k=3 and k=5.
 *
 * Fixed arity rather than a variadic n-ary form on purpose: March builtin
 * signatures are fixed-arity `Mono (TArrow ...)`, and the only variable-length
 * alternative -- taking a List(String), i.e. march_string_join -- has to
 * materialize cons cells first, which measured at 59% of its cost at k=5.
 *
 * All three operands are borrowed: this neither retains nor releases them. */
void *march_string_concat3(void *a, void *b, void *c) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    march_string *sc = (march_string *)c;
    int64_t total = sa->len + sb->len + sc->len;
    march_string *r = march_string_alloc(total);
    march_str_copy(r->data, sa->data, (size_t)sa->len);
    march_str_copy(r->data + sa->len, sb->data, (size_t)sb->len);
    march_str_copy(r->data + sa->len + sb->len, sc->data, (size_t)sc->len);
    r->data[total] = '\0';
    return r;
}

/* N-ary concat: sum the lengths of `n` parts, allocate once, copy once.
 *
 * `parts` is a caller-owned array of n march_string* -- codegen builds it with
 * an alloca in the calling frame, so there is no heap allocation for the
 * spread and nothing here to free.  A C variadic (`..., ...`) would have done
 * the same job, but an explicit array keeps the ABI identical on every target
 * (arm64 passes variadic arguments differently from fixed ones) and makes the
 * function callable from tests.
 *
 * This is what makes interpolation linear.  The march_string_concat3 fold is
 * fine for a handful of short operands, but it re-copies the accumulated
 * prefix at every link, so k parts cost O(k^2) bytes copied -- with 4KB
 * operands that is the difference between 0.5s and 0.03s at k=32.  Desugar
 * therefore emits concat3 for k<=3 (where a single concat3 IS a single
 * allocate-and-copy, so there is nothing to improve) and this for k>=4.
 *
 * All parts are borrowed: this neither retains nor releases them. */
void *march_string_concat_n(int64_t n, void **parts) {
    int64_t total = 0;
    for (int64_t i = 0; i < n; i++)
        total += ((march_string *)parts[i])->len;
    march_string *r = march_string_alloc(total);
    char *w = r->data;
    for (int64_t i = 0; i < n; i++) {
        march_string *p = (march_string *)parts[i];
        march_str_copy(w, p->data, (size_t)p->len);
        w += p->len;
    }
    r->data[total] = '\0';
    return r;
}

void *march_string_join(void *list, void *sep) {
    march_string *sep_s = (march_string *)sep;
    int64_t sep_len = sep_s ? sep_s->len : 0;
    /* First pass: count elements and total byte length */
    int64_t total = 0;
    int64_t count = 0;
    void *cur = list;
    while (cur) {
        int32_t tag = *(int32_t *)((char *)cur + 8);
        if (tag == 0) break;           /* Nil */
        void *head = *(void **)((char *)cur + 16);
        total += ((march_string *)head)->len;
        count++;
        cur = *(void **)((char *)cur + 24);
    }
    if (count > 1) total += sep_len * (count - 1);
    /* Allocate result string */
    march_string *result = march_string_alloc(total);
    /* Second pass: fill */
    char *dst = result->data;
    int64_t first = 1;
    cur = list;
    while (cur) {
        int32_t tag = *(int32_t *)((char *)cur + 8);
        if (tag == 0) break;
        void *head = *(void **)((char *)cur + 16);
        march_string *hs = (march_string *)head;
        if (!first && sep_len > 0) {
            march_str_copy(dst, sep_s->data, (size_t)sep_len);
            dst += sep_len;
        }
        march_str_copy(dst, hs->data, (size_t)hs->len);
        dst += hs->len;
        first = 0;
        cur = *(void **)((char *)cur + 24);
    }
    *dst = '\0';
    return result;
}

/* ── I/O ─────────────────────────────────────────────────────────────── */

/* A shell fragment's output goes to its capture buffer, not stdout
 * (march_shell.c sets the running proc's out_capture).  1 when captured. */
static int capture_output(const char *data, size_t n) {
    march_proc *p = march_sched_current();
    march_out_capture *c = p ? p->out_capture : NULL;
    if (!c) return 0;
    size_t room = c->len < c->cap ? c->cap - c->len : 0;
    size_t take = n < room ? n : room;
    if (take && c->buf) { memcpy(c->buf + c->len, data, take); c->len += take; }
    c->dropped += n - take;
    return 1;
}

/* ── Log output buffer ───────────────────────────────────────────────────
 *
 * A log line used to cost one write(2): the no-appender fallback fwrote each
 * line to unbuffered stderr, and Logger.appender_stdout / appender_stderr
 * println / IO.warn each entry.  A server logging every request paid ~4 us
 * of kernel time per request for it (Bastion's Middleware.logger, macOS).
 *
 * Now log lines are appended to a buffer per fd (1, 2) and written together:
 *   - by the flusher thread, about LOGBUF_DELAY_NS after the first line
 *     lands in an empty buffer;
 *   - at once, when a line would take the buffer past LOGBUF_CAP;
 *   - before any other write to the same fd (println, print, print_int,
 *     print_float, print_stderr), so log lines and ordinary output keep their
 *     order;
 *   - at exit (atexit), before an uncaught panic's report, before the test
 *     runner's _exit, and before fork (pthread_atfork), so the child does not
 *     write the parent's lines again.
 * A log line counts as one while the current green thread is inside
 * march_logger_dispatch (march_proc.log_depth, or log_depth_main off the
 * scheduler): that is the default stderr line and every println / IO.warn an
 * appender makes.  Lines still pending when the process is killed by a
 * signal (SIGKILL, or a fault: the crash handlers cannot take a mutex) are
 * lost: at most LOGBUF_DELAY_NS of output. */
#define LOGBUF_CAP       (64 * 1024)
#define LOGBUF_DELAY_NS  1000000L

typedef struct {
    pthread_mutex_t mu;
    char           *buf;
    size_t          len, cap;
} march_logbuf;

static march_logbuf logbufs[2] = {
    { PTHREAD_MUTEX_INITIALIZER, NULL, 0, 0 },   /* fd 1 */
    { PTHREAD_MUTEX_INITIALIZER, NULL, 0, 0 },   /* fd 2 */
};
static _Thread_local int log_depth_main;
static pthread_mutex_t logbuf_flusher_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  logbuf_flusher_cv = PTHREAD_COND_INITIALIZER;
static int             logbuf_flusher_started;
static int             logbuf_flusher_pending;
static pthread_once_t  logbuf_once = PTHREAD_ONCE_INIT;
static pthread_mutex_t march_stdout_mu;   /* defined with march_println */

static int *log_depth_slot(void) {
    march_proc *p = march_sched_current();
    return p ? &p->log_depth : &log_depth_main;
}

/* Write every byte of iov[0..cnt) to fd, or stop at a real error.  A single
 * write/writev may be interrupted by a signal (EINTR, or a short count when
 * some bytes were already copied) or, on an O_NONBLOCK stdout such as a pipe
 * a parent set non-blocking, report EAGAIN; each of those used to drop the
 * rest of the line, which truncated output during shutdown.  EAGAIN waits for
 * POLLOUT and retries.  Consumes iov (advances base/len in place). */
static void write_all_iov(int fd, struct iovec *iov, int cnt) {
    while (cnt > 0) {
        if (iov[0].iov_len == 0) { iov++; cnt--; continue; }
        ssize_t w = writev(fd, iov, cnt);
        if (w < 0) {
            int e = errno;
            if (e == EINTR) continue;
            if (e == EAGAIN || e == EWOULDBLOCK) {
                struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
                if (poll(&pfd, 1, -1) < 0 && errno != EINTR) return;
                continue;
            }
            return;
        }
        size_t done = (size_t)w;
        while (cnt > 0 && done >= iov[0].iov_len) { done -= iov[0].iov_len; iov++; cnt--; }
        if (cnt > 0) { iov[0].iov_base = (char *)iov[0].iov_base + done; iov[0].iov_len -= done; }
    }
}

static void write_all_fd(int fd, const char *p, size_t n) {
    struct iovec iov = { .iov_base = (void *)p, .iov_len = n };
    write_all_iov(fd, &iov, 1);
}

static void logbuf_write_fd(int fd, const char *p, size_t n) {
    write_all_fd(fd, p, n);
}

/* Caller holds b->mu.  fd 1 also takes march_stdout_mu, which march_println
 * writes under: a println and a flush on two threads must not interleave
 * inside one another (writev is not atomic across threads on darwin). */
static void logbuf_flush_locked(int fd, march_logbuf *b) {
    if (b->len == 0) return;
    if (fd == 1) {
        pthread_mutex_lock(&march_stdout_mu);
        logbuf_write_fd(1, b->buf, b->len);
        pthread_mutex_unlock(&march_stdout_mu);
    } else {
        /* stderr is unbuffered stdio; fwrite takes its lock, like
         * march_print_stderr's fwrite. */
        fwrite(b->buf, 1, b->len, stderr);
    }
    b->len = 0;
}

static void logbuf_flush(int fd) {
    march_logbuf *b = &logbufs[fd - 1];
    if (__atomic_load_n(&b->len, __ATOMIC_RELAXED) == 0) return;
    pthread_mutex_lock(&b->mu);
    logbuf_flush_locked(fd, b);
    pthread_mutex_unlock(&b->mu);
}

void march_logbuf_flush_all(void) {
    logbuf_flush(1);
    logbuf_flush(2);
}

static void *logbuf_flusher_main(void *arg) {
    (void)arg;
    pthread_mutex_lock(&logbuf_flusher_mu);
    for (;;) {
        while (!logbuf_flusher_pending)
            pthread_cond_wait(&logbuf_flusher_cv, &logbuf_flusher_mu);
        logbuf_flusher_pending = 0;
        pthread_mutex_unlock(&logbuf_flusher_mu);
        struct timespec d = { 0, LOGBUF_DELAY_NS };
        nanosleep(&d, NULL);
        march_logbuf_flush_all();
        pthread_mutex_lock(&logbuf_flusher_mu);
    }
    return NULL;
}

static void logbuf_atfork_prepare(void) {
    pthread_mutex_lock(&logbufs[0].mu);
    pthread_mutex_lock(&logbufs[1].mu);
    logbuf_flush_locked(1, &logbufs[0]);
    logbuf_flush_locked(2, &logbufs[1]);
    pthread_mutex_lock(&logbuf_flusher_mu);
}
static void logbuf_atfork_parent(void) {
    pthread_mutex_unlock(&logbuf_flusher_mu);
    pthread_mutex_unlock(&logbufs[1].mu);
    pthread_mutex_unlock(&logbufs[0].mu);
}
static void logbuf_atfork_child(void) {
    /* The flusher thread does not exist in the child. */
    logbuf_flusher_started = 0;
    logbuf_flusher_pending = 0;
    logbuf_atfork_parent();
}

static void logbuf_init_once(void) {
    atexit(march_logbuf_flush_all);
    pthread_atfork(logbuf_atfork_prepare, logbuf_atfork_parent, logbuf_atfork_child);
}

static void logbuf_kick_flusher(void) {
    pthread_mutex_lock(&logbuf_flusher_mu);
    if (!logbuf_flusher_started) {
        pthread_t t;
        pthread_attr_t a;
        pthread_attr_init(&a);
        pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
        pthread_attr_setstacksize(&a, 64 * 1024);
        if (pthread_create(&t, &a, logbuf_flusher_main, NULL) == 0)
            logbuf_flusher_started = 1;
        pthread_attr_destroy(&a);
        if (!logbuf_flusher_started) {
            /* No thread: write now rather than hold lines indefinitely. */
            pthread_mutex_unlock(&logbuf_flusher_mu);
            march_logbuf_flush_all();
            return;
        }
    }
    logbuf_flusher_pending = 1;
    pthread_cond_signal(&logbuf_flusher_cv);
    pthread_mutex_unlock(&logbuf_flusher_mu);
}

/* Append [a] then [b] (either may be empty) to fd's log buffer. */
static void logbuf_append(int fd, const char *a, size_t na, const char *b2, size_t nb) {
    pthread_once(&logbuf_once, logbuf_init_once);
    march_logbuf *b = &logbufs[fd - 1];
    size_t n = na + nb;
    pthread_mutex_lock(&b->mu);
    if (b->len + n > LOGBUF_CAP) {
        logbuf_flush_locked(fd, b);
        if (n > LOGBUF_CAP) {
            /* Bigger than the whole buffer: write it through, in order. */
            if (fd == 1) pthread_mutex_lock(&march_stdout_mu);
            logbuf_write_fd(fd, a, na);
            logbuf_write_fd(fd, b2, nb);
            if (fd == 1) pthread_mutex_unlock(&march_stdout_mu);
            pthread_mutex_unlock(&b->mu);
            return;
        }
    }
    if (b->cap < b->len + n) {
        size_t nc = b->cap ? b->cap : 4096;
        while (nc < b->len + n) nc *= 2;
        char *nb2 = realloc(b->buf, nc);
        if (!nb2) {
            logbuf_flush_locked(fd, b);
            if (fd == 1) pthread_mutex_lock(&march_stdout_mu);
            logbuf_write_fd(fd, a, na);
            logbuf_write_fd(fd, b2, nb);
            if (fd == 1) pthread_mutex_unlock(&march_stdout_mu);
            pthread_mutex_unlock(&b->mu);
            return;
        }
        b->buf = nb2;
        b->cap = nc;
    }
    int was_empty = b->len == 0;
    memcpy(b->buf + b->len, a, na);
    memcpy(b->buf + b->len + na, b2, nb);
    __atomic_store_n(&b->len, b->len + n, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&b->mu);
    if (was_empty) logbuf_kick_flusher();
}

static int in_log_dispatch(void) { return *log_depth_slot() > 0; }

/* march_panic: an appender that panics unwinds past its dispatch. */
void march_log_depth_reset(void) { *log_depth_slot() = 0; }

void march_print(void *s) {
    march_string *ms = (march_string *)s;
    if (capture_output(ms->data, (size_t)ms->len)) return;
    logbuf_flush(1);
    write_all_fd(1, ms->data, (size_t)ms->len);
}

/* `print_int(n)` / `print_float(f)`: the interpreter writes `string_of_int n`
 * / `string_of_float f` with no newline (eval_builtins.ml).  Format on the
 * stack and issue the same single write(2) march_print does, so there is no
 * intermediate heap string to allocate and release. */
void march_print_int(int64_t n) {
    char buf[32];
    int len = snprintf(buf, sizeof(buf), "%lld", (long long)n);
    if (len > 0 && !capture_output(buf, (size_t)len)) { logbuf_flush(1); write_all_fd(1, buf, (size_t)len); }
}

void march_print_float(double f) {
    char buf[64];
    int len = march_format_float_ocaml(buf, f);
    if (len > 0 && !capture_output(buf, (size_t)len)) { logbuf_flush(1); write_all_fd(1, buf, (size_t)len); }
}

/* Serialises march_println against itself across OS threads.  See the comment
 * in march_println for why the writev alone is not enough.
 *
 * Held only across the one writev(2) below, and march_println is never reached
 * from a signal handler (the preempt handler does two volatile scalar stores;
 * the SIGSEGV/SIGBUS stack-growth handler does not print), so this cannot
 * self-deadlock.  march_print — no newline, one write(2), one buffer — has
 * nothing to tear between and stays lock-free. */
static pthread_mutex_t march_stdout_mu = PTHREAD_MUTEX_INITIALIZER;

void march_println(void *s) {
    march_string *ms = (march_string *)s;
    /* Emit the payload AND its trailing newline in a single writev(2) syscall.
     * Two separate write() calls let another thread's println interleave
     * between the data and the '\n', tearing lines together (and stranding a
     * lone newline) — visible in multi-node/multi-actor programs run with >1 OS
     * scheduler thread.
     *
     * The single writev is necessary but NOT sufficient, and the comment that
     * used to sit here claimed otherwise ("a single vectored write to a regular
     * file/pipe is atomic (POSIX)").  POSIX says no such thing about competing
     * writers, and darwin 25.5.0/arm64 demonstrably splits it: with four green
     * threads spread over the scheduler pool printing a fixed 32-byte payload,
     * EVERY run of 1200 lines tore, ~140 lines per run, always between the two
     * iovecs — one thread's iov[0], then another thread's whole line, then the
     * first thread's iov[1].  That is what produces the two signature shapes,
     * a doubled line and a stranded empty one.  Reproduced to a regular file
     * and to a pipe.
     *
     * So take a lock as well.  The lock is what actually provides the
     * guarantee; the writev stays because halving the syscall count is worth
     * keeping and because it keeps the critical section to one syscall.
     * (specs/progress/2026-08-21-println-writev-not-atomic-across-threads.md) */
    if (capture_output(ms->data, (size_t)ms->len)) { capture_output("\n", 1); return; }
    if (in_log_dispatch()) { logbuf_append(1, ms->data, (size_t)ms->len, "\n", 1); return; }
    logbuf_flush(1);
    struct iovec iov[2];
    iov[0].iov_base = ms->data;
    iov[0].iov_len  = (size_t)ms->len;
    iov[1].iov_base = (void *)"\n";
    iov[1].iov_len  = 1;
    /* write_all_iov, not one writev: a signal landing mid-write (SIGTERM
     * during shutdown, the preemption tick) could leave a short count and
     * the rest of the line was dropped. */
    pthread_mutex_lock(&march_stdout_mu);
    write_all_iov(1, iov, 2);
    pthread_mutex_unlock(&march_stdout_mu);
}

/* Writes the String verbatim, NO newline, like the interpreter's print_stderr.
 * Every caller (IO.warn, Logger.appender_stderr) appends its own "\n"; the
 * newline this used to add doubled each of them in compiled programs. */
void march_print_stderr(void *s) {
    march_string *ms = (march_string *)s;
    if (in_log_dispatch()) { logbuf_append(2, ms->data, (size_t)ms->len, "", 0); return; }
    logbuf_flush(2);
    fwrite(ms->data, 1, (size_t)ms->len, stderr);
}

/* One whole line (no 4096-byte cap: a longer line used to come back in
 * pieces, one per call, where the interpreter returns it whole), minus its
 * trailing "\n" and "\r". */
void *march_io_read_line(void) {
    char *buf = NULL;
    size_t cap = 0;
    ssize_t n = getline(&buf, &cap, stdin);
    if (n <= 0) {
        free(buf);
        return march_string_lit("", 0);
    }
    size_t len = (size_t)n;
    if (len > 0 && buf[len-1] == '\n') { buf[--len] = '\0'; }
    if (len > 0 && buf[len-1] == '\r') { buf[--len] = '\0'; }
    void *r = march_string_lit(buf, (int64_t)len);
    free(buf);
    return r;
}

/* io_read_line_opt : Unit -> Option(String).  Option(String) is
 * niche-encoded in compiled March (see march_file_read_line): the line itself
 * is Some, NULL is None.  None means end of input (or a read error), so a
 * blank line, Some(""), differs from EOF, which march_io_read_line cannot
 * say. */
void *march_io_read_line_opt(void) {
    char *buf = NULL;
    size_t cap = 0;
    ssize_t n = getline(&buf, &cap, stdin);
    if (n < 0) {
        free(buf);
        return NULL;
    }
    size_t len = (size_t)n;
    if (len > 0 && buf[len-1] == '\n') { buf[--len] = '\0'; }
    if (len > 0 && buf[len-1] == '\r') { buf[--len] = '\0'; }
    void *r = march_string_lit(buf, (int64_t)len);
    free(buf);
    return r;
}

/* Reads directly off fd 0 via read(2), bypassing stdio's buffer -- unlike
 * march_io_read_line above, which reads through fgets/stdin's own buffer.
 * Do not interleave read_byte and read_line in the same compiled program:
 * fgets may have already buffered bytes past the last line it returned,
 * and those bytes are invisible to this function's direct read(0, ...). */
int64_t march_io_read_byte(void) {
    unsigned char c;
    ssize_t n = read(0, &c, 1);
    if (n <= 0) return -1;  /* EOF (n==0) or error (n<0) both surface as -1 */
    return (int64_t)c;
}

/* ── Integer math helpers ────────────────────────────────────────────────── */

void march_panic(void *s);  /* defined below, under "Panic" */
void march_panic_owned(void *s);  /* likewise: a fresh message the panic owns */

/* Wraps modulo 2^64 (unsigned arithmetic: signed overflow is UB in C); the
 * compiled caller then reduces to March's 63-bit Int.  A negative exponent
 * panics with the interpreter's message. */
int64_t march_int_pow(int64_t base, int64_t exp) {
    if (exp < 0) {
        march_panic_owned(march_string_lit("int_pow: negative exponent", 26));
        return 0;
    }
    uint64_t result = 1, b = (uint64_t)base;
    while (exp > 0) {
        if (exp & 1) result *= b;
        b *= b;
        exp >>= 1;
    }
    return (int64_t)result;
}

/* ── March call stack (for backtraces) ───────────────────────────────────── */

/* Thread-local pointer to the top of the current thread's March call stack.
 * NULL when the stack is empty (program entry or after full unwind). */
static _Thread_local march_frame_t *march_call_stack_top = NULL;

/* Called at every March function entry (before the body executes).
 * frame must be a pointer to a stack-allocated march_frame_t in the caller. */
void march_frame_push(march_frame_t *frame) {
    frame->prev = march_call_stack_top;
    march_call_stack_top = frame;
}

/* Called at every March function exit (before ret). */
void march_frame_pop(void) {
    if (march_call_stack_top)
        march_call_stack_top = march_call_stack_top->prev;
}

/* Reset the call stack (used in test mode between test runs). */
void march_frame_reset(void) {
    march_call_stack_top = NULL;
}

/* ── Panic ───────────────────────────────────────────────────────────────── */

/* Forward declaration so march_panic_ext / march_todo_ext can call march_panic
 * which is defined just below. */
void march_panic(void *s);

/* Forward declaration: do_actor_death (defined further below, after the
 * restart strategies) is called from actor_green_thread's crash-recovery
 * branch (below) and from march_kill / the restart helpers, both of which
 * are also defined earlier in the file than do_actor_death itself. */
static void do_actor_death(void *actor, march_death_reason reason,
                           const char *message, size_t message_len);

/* panic_ / todo_ / unreachable_: internal runtime primitives called by the
 * March prelude's panic/todo/unreachable wrappers.  They call march_panic and
 * return NULL (unreachable, but needed to satisfy the polymorphic return type
 * the compiler assigns to expressions of type `a`). */
/* Which diverging primitive raised the panic being caught, as the prefix the
 * interpreter puts on its message ("panic: boom", "todo: later";
 * eval_builtins.ml's panic_ / todo_).  march_panic's fail buffer holds the
 * bare message -- the compiled test runner prints it that way -- so
 * __try_call / __try_call_val prepend this when building their Err.  Set
 * immediately before march_panic, which moves it into the catching
 * march_catch (and clears it) before unwinding.
 *
 * Thread-local: it is set and read on one thread with no yield between
 * (march_panic copies it into the catching march_catch before unwinding),
 * so concurrent panics on other threads never see each other's prefix. */
static _Thread_local const char *march_panic_prefix = NULL;
#define PANIC_PREFIX_SET(v) (march_panic_prefix = (v))
#define PANIC_PREFIX_GET()  (march_panic_prefix)

/* 1 when the message about to reach march_panic is a reference the panic
 * owns: the argument of panic_ / todo_ (extern_owned_builtins in
 * lib/tir/borrow.ml: the caller transfers it and, the call never returning,
 * could not release it anyway) or unreachable_'s fresh string.  march_panic
 * then releases it once it has no more use for it, on every path that
 * unwinds instead of exiting.  Without this a caught panic whose message was
 * built at run time (`panic("boom " ++ int_to_string(i))` under
 * __try_call_val) leaked that String on every catch.  Every other caller of
 * march_panic passes a string it still owns (or a literal) and leaves the
 * flag clear.  Set immediately before march_panic and consumed by it, like
 * the prefix.  march_panic_user sets it too (below). */
static _Thread_local int march_panic_msg_owned = 0;

void *march_panic_ext(void *s) {
    PANIC_PREFIX_SET("panic: ");
    march_panic_msg_owned = 1;
    march_panic(s);
    return NULL;
}

void *march_todo_ext(void *s) {
    PANIC_PREFIX_SET("todo: ");
    march_panic_msg_owned = 1;
    march_panic(s);
    return NULL;
}

/* The `panic` builtin (lib/tir/llvm_builtins.ml): user `panic(msg)` and the
 * compiler's own assert / non-exhaustive panics. */
void march_panic_user(void *s) {
    PANIC_PREFIX_SET("panic: ");
    /* `panic` is unlisted in lib/tir/borrow.ml, so its argument is owned
     * (the default for a builtin): the caller transfers a reference. */
    march_panic_msg_owned = 1;
    march_panic(s);
}

/* march_panic for a runtime panic whose message is a fresh string nothing
 * else holds (march_string_lit of a C message): the panic owns it, so a
 * catcher that handles the panic releases it (march_panic_msg_owned). */
void march_panic_owned(void *s) {
    march_panic_msg_owned = 1;
    march_panic(s);
}

/* unreachable_ takes no argument; the message is the interpreter's
 * (eval_builtins.ml's unreachable_), with no further prefix. */
void *march_unreachable_ext(void) {
    PANIC_PREFIX_SET(NULL);
    march_panic_owned(march_string_lit("unreachable: reached unreachable code", 37));
    return NULL;
}

/* The pid of the actor whose death is releasing values on this OS thread, or
 * -1: a reply channel freed meanwhile reports "actor died" (Open calls). */
static _Thread_local int64_t tl_dying_actor_pid = -1;

/* Leaving March frames by a jump, with their pending releases run.
 *
 * The driver defines MARCH_UNWIND_PADS for a program that has cleanup pads
 * (lib/tir/unwind.ml).  Its frames are walked with a forced unwind: each
 * frame's pad releases what the frame held, and the stop function ends the
 * walk at the frame that owns [jb] with the plain _longjmp every other program
 * does at once.  Without the define this file must name no unwinder symbol:
 * zig and static links do not all provide one.  The walk also ends, the same
 * way, at a frame with no unwind table; what the frames above it held then
 * leaks, as without pads.
 *
 * [jb] must be a local of the trap's own function: its address says where the
 * walk ends.  The unwind state is malloc'd because a pad runs with the stack
 * cut back to its own frame, over anything the raising frame kept. */

#ifdef MARCH_UNWIND_PADS
enum { march_unwind_pads = 1 };

typedef struct {
    struct _Unwind_Exception exc;
    jmp_buf                 *jb;
} march_unwind_state;

static _Unwind_Reason_Code unwind_stop(int version, _Unwind_Action actions,
                                       _Unwind_Exception_Class cls,
                                       struct _Unwind_Exception *exc,
                                       struct _Unwind_Context *ctx, void *arg) {
    (void)version; (void)cls; (void)exc;
    march_unwind_state *st = (march_unwind_state *)arg;
    /* The CFA reported for a frame is its own stack pointer, so the trap's
     * frame still reads below [jb]; it is C and has no cleanup.  Its caller is
     * the first at or above. */
    if ((actions & _UA_END_OF_STACK)
            || (uintptr_t)_Unwind_GetCFA(ctx) > (uintptr_t)st->jb) {
        jmp_buf *jb = st->jb;
        free(st);
        _longjmp(*jb, 1);
    }
    return _URC_NO_REASON;
}

__attribute__((noreturn, noinline))
static void march_unwind_jump(jmp_buf *jb) {
#ifdef MARCH_UNWIND_ASAN
    /* The frames jumped over leave their stack redzones poisoned, and the pads
     * run on that stack.  ASan clears them for a throw or a longjmp, not for a
     * forced unwind. */
    __asan_handle_no_return();
#endif
    march_unwind_state *st = calloc(1, sizeof *st);
    if (st) {
        st->jb = jb;
        _Unwind_ForcedUnwind(&st->exc, unwind_stop, st);
        free(st);   /* returned: no unwind information at all */
    }
    _longjmp(*jb, 1);
}
#else
enum { march_unwind_pads = 0 };
#define march_unwind_jump(jb) _longjmp(*(jb), 1)
#endif

/* ── Catching a panic ─────────────────────────────────────────────────
 * __try_call, __try_call_val, try_finally and the REPL guard each push a
 * march_catch on their own C stack and pop it when they return.  The chain
 * is per green thread (march_proc.catch_top, which migrates with the proc
 * between scheduler threads) or, for code running on no green thread (main,
 * an event-loop thread), per OS thread.  march_panic unwinds to the
 * innermost catcher, after copying the message and prefix into it.
 *
 * Until 2026-12 the catchers shared the test harness's process-global
 * march_test_jmp_buf / march_test_fail_buf (saving and restoring them around
 * the call), so two threads inside a catcher at once overwrote each other's
 * jmp_buf and a panic -- or just Darwin's setjmp, which reloads its return
 * address from the buffer -- jumped into the other thread's stack.  Depot's
 * Pool.with_conn runs every query under __try_call_val, so any concurrent
 * server hit it.  The test harness keeps the global: it runs on one thread,
 * outside every catcher. */
typedef struct march_catch {
    jmp_buf             jb;
    struct march_catch *prev;
    int                 handled;   /* 1: the catch is the handling (not a crash
                                      to report); 0: try_finally, re-raises */
    const char         *prefix;    /* march_panic_prefix at the panic */
    void               *msg;       /* the panic's message, a march_string the
                                      catcher owns; NULL until it panics */
} march_catch;

static _Thread_local void *tl_catch_top = NULL;

static void **catch_slot(void) {
    march_proc *p = march_sched_current();
    return p ? &p->catch_top : &tl_catch_top;
}

/* 1 if a catcher on this thread will handle a panic raised now (so it is
 * not a crash to report). */
static int catch_chain_handles(void) {
    for (march_catch *k = (march_catch *)*catch_slot(); k; k = k->prev)
        if (k->handled) return 1;
    return 0;
}

/* Push k; the caller then does `if (setjmp(k->jb) == 0) { ... }` and, on
 * both paths, catch_pop(k). */
static void catch_push(march_catch *k, int handled) {
    void **slot = catch_slot();
    k->prev    = (march_catch *)*slot;
    k->handled = handled;
    k->prefix  = NULL;
    k->msg     = NULL;
    *slot = k;
}

static void catch_pop(march_catch *k) {
    *catch_slot() = k->prev;
}

/* The Err message of a caught panic: the prefix march_panic_ext /
 * march_todo_ext recorded, then the message (or [fallback] when none).
 * Consumes k->msg. */
static void *march_caught_panic_message(march_catch *k, const char *fallback) {
    march_string *ms = (march_string *)k->msg;
    const char *msg = ms ? ms->data : fallback;
    size_t ml = ms ? (size_t)ms->len : strlen(fallback);
    const char *pre = k->prefix ? k->prefix : "";
    size_t pl = strlen(pre);
    char *buf = (char *)malloc(pl + ml + 1);
    if (!buf) { fputs("march: out of memory\n", stderr); exit(1); }
    memcpy(buf, pre, pl);
    memcpy(buf + pl, msg, ml);
    buf[pl + ml] = '\0';
    void *str = march_string_lit(buf, (int64_t)(pl + ml));
    free(buf);
    if (ms) march_decrc(ms);
    k->msg = NULL;
    return str;
}

int64_t march_pid_index_of(void *actor);
static void crash_ring_push(int64_t pid, const char *type, int kind,
                            uint32_t code_epoch, int64_t supervisor, int restart,
                            const char *message, size_t message_len);

/* ── Diagnostics: crash observers ────────────────────────────────────────
 * specs/todos/2026-10-14-runtime-diagnostics-crash-observers.md;
 * stdlib/diagnostics.march is the March side.
 *
 * Diagnostics.observe_crashes registers a closure here.  A panic nobody
 * handles builds one report and calls every observer registered at that
 * moment, in registration order, from inside march_panic: on the failing
 * green thread, with its stack still intact (so the backtrace is the
 * panic's), and before the existing test-trap / crash-trap / exit decision
 * runs.  An observer cannot change that decision:
 *   - a panic inside an observer lands on the proc's diag_jmp, abandons that
 *     observer, and dispatch moves on to the next one;
 *   - no report is dispatched while one is being dispatched on this proc;
 *   - march_test_in_test and the catch chain are cleared for the dispatch,
 *     so an observer's panic never unwinds into a try_finally that encloses
 *     the ORIGINAL panic.
 * Observers run inline, so they must not block: the documented contract is
 * to hand the report to an actor or queue and return.
 *
 * "Nobody handles" means march_panic_handled is 0 (the test harness) and no
 * catcher on this thread handles it (catch_chain_handles).  try_finally
 * catches a panic too, but only to run its cleanup and re-raise, so its
 * march_catch is not marked handled; its re-raise sets
 * march_panic_reraise so the same panic is not reported twice.  The report
 * is built at the ORIGINAL panic, which is why with_context's context (a
 * try_finally) is still in place when it is captured.
 *
 * What the observer closure receives is a Diagnostics.DiagCrash cell, built
 * here, which stdlib/diagnostics.march turns into a CrashReport (the runtime
 * cannot build an ADT whose constructor tags the compiler picks; DiagCrash
 * and DiagFrame are single-constructor types, tag 0, with raw Int fields,
 * like Logger's AppenderCall). */
int march_panic_handled = 0;
/* Thread-local, like march_panic_prefix: try_finally sets it and calls
 * march_panic at once, which reads and clears it before anything can park
 * (the prefix store and march_panic's start up to the read are plain loads
 * and stores, with no reduction check), so the flag never changes OS thread
 * between its set and its read.  Process-wide, one scheduler thread's
 * re-raise flag could be consumed by another thread's genuine crash (its
 * report lost) and leave the re-raise itself reported twice. */
static _Thread_local int march_panic_reraise = 0;

#define MARCH_DIAG_KIND_PANIC         0
#define MARCH_DIAG_KIND_ACTOR_CRASHED 1
#define MARCH_DIAG_MAX_FRAMES         64

typedef struct diag_observer {
    int64_t id;
    void *cb;                      /* one reference, owned by the registry */
    struct diag_observer *next;
} diag_observer;
static diag_observer  *g_diag_observers = NULL;   /* registration order */
static int64_t         g_diag_next_id   = 1;      /* under g_diag_mu */
static _Atomic int64_t g_diag_count     = 0;      /* march_panic's fast path */
static pthread_mutex_t g_diag_mu = PTHREAD_MUTEX_INITIALIZER;

/* Code that runs on no green thread (the main OS thread outside the
 * scheduler, a foreign thread) keeps its context and landing here. */
static _Thread_local void    *diag_tl_ctx = NULL;
static _Thread_local jmp_buf *diag_tl_jmp = NULL;

static _Thread_local void    *diag_tl_site_file = NULL;
static _Thread_local int64_t  diag_tl_site_line = 0;
static _Thread_local int64_t  diag_tl_site_col = 0;
static _Thread_local int64_t  diag_tl_site_end_col = 0;

static void **diag_ctx_slot(void) {
    march_proc *p = march_sched_current();
    return p ? &p->diag_ctx : &diag_tl_ctx;
}

/* __panic_site(file, line): lowering emits this right before a direct
 * panic / todo / unreachable call, after the message is evaluated, so the
 * march_panic that follows can report where it was called (Rust's
 * track_caller, for the three diverging prelude functions).  [file] is a
 * String literal, immortal, so it is kept without a reference.  On the proc,
 * not in TLS: the prelude wrapper between here and march_panic can reach a
 * reduction check and resume on another OS thread. */
void *march_panic_site(void *file, int64_t line, int64_t col, int64_t end_col) {
    march_proc *p = march_sched_current();
    if (p) {
        p->diag_site_file = file; p->diag_site_line = line;
        p->diag_site_col = col;   p->diag_site_end_col = end_col;
    } else {
        diag_tl_site_file = file; diag_tl_site_line = line;
        diag_tl_site_col = col;   diag_tl_site_end_col = end_col;
    }
    return NULL;
}

/* Take (and clear) the recorded site; [col] and [end_col] are its columns. */
static int64_t diag_take_site(void **file, int64_t *col, int64_t *end_col) {
    march_proc *p = march_sched_current();
    void   **fslot = p ? &p->diag_site_file : &diag_tl_site_file;
    int64_t *lslot = p ? &p->diag_site_line : &diag_tl_site_line;
    *col     = p ? p->diag_site_col     : diag_tl_site_col;
    *end_col = p ? p->diag_site_end_col : diag_tl_site_end_col;
    *file = *fslot;
    int64_t line = *lslot;
    *fslot = NULL;
    *lslot = 0;
    return *file ? line : 0;
}

static jmp_buf **diag_jmp_slot(void) {
    march_proc *p = march_sched_current();
    return p ? &p->diag_jmp : &diag_tl_jmp;
}

static void *make_nil(void);
static void *make_cons(void *head, void *tail);

/* Consumes [cb]; the handle is a positive id, never reused. */
int64_t march_diag_observe(void *cb) {
    diag_observer *e = (diag_observer *)malloc(sizeof *e);
    if (!e) { fputs("march: out of memory registering a crash observer\n", stderr); exit(1); }
    e->cb = cb;
    e->next = NULL;
    pthread_mutex_lock(&g_diag_mu);
    e->id = g_diag_next_id++;
    diag_observer **pp = &g_diag_observers;
    while (*pp) pp = &(*pp)->next;
    *pp = e;
    atomic_fetch_add_explicit(&g_diag_count, 1, memory_order_relaxed);
    pthread_mutex_unlock(&g_diag_mu);
    return e->id;
}

/* Idempotent: an unknown or already-removed id is a no-op.  A dispatch in
 * flight holds its own reference to every observer it snapshotted, so
 * removing one mid-dispatch neither frees it nor stops that dispatch. */
void *march_diag_unobserve(int64_t id) {
    diag_observer *found = NULL;
    pthread_mutex_lock(&g_diag_mu);
    for (diag_observer **pp = &g_diag_observers; *pp; pp = &(*pp)->next) {
        if ((*pp)->id == id) {
            found = *pp;
            *pp = found->next;
            atomic_fetch_sub_explicit(&g_diag_count, 1, memory_order_relaxed);
            break;
        }
    }
    pthread_mutex_unlock(&g_diag_mu);
    if (found) {
        march_decrc(found->cb);
        free(found);
    }
    return NULL;
}

/* A NEW reference to this green thread's context (a fresh Nil when unset). */
void *march_diag_context_get(void) {
    void *c = *diag_ctx_slot();
    if (!c) return make_nil();
    march_incrc(c);
    return c;
}

/* Consumes [ctx]; releases the context it replaces. */
void *march_diag_context_set(void *ctx) {
    void **slot = diag_ctx_slot();
    void *old = *slot;
    *slot = ctx;
    if (old) march_decrc(old);
    return NULL;
}

/* The scheduler's reap of a dead proc that still held a context. */
void march_diag_proc_exit(void *ctx) {
    march_decrc(ctx);
}

/* The panic's own stack as return addresses, innermost first.  Native
 * unwinding through the CFI LLVM emits: no per-call instrumentation, and
 * nothing at all is paid by a program that never reports a crash. */
#ifdef __APPLE__
/* macOS backtrace() follows frame pointers, which compiled March functions
 * do not keep, so it lost every caller past the first.  The unwinder reads
 * the compact unwind info instead (glibc's backtrace() already does). */
#include <unwind.h>
typedef struct { void **pcs; int n, max; } diag_unwind_acc;
static _Unwind_Reason_Code diag_unwind_step(struct _Unwind_Context *c, void *arg) {
    diag_unwind_acc *a = (diag_unwind_acc *)arg;
    if (a->n >= a->max) return _URC_END_OF_STACK;
    void *ip = (void *)_Unwind_GetIP(c);
    if (!ip) return _URC_END_OF_STACK;
    a->pcs[a->n++] = ip;
    return _URC_NO_REASON;
}
#endif

static int diag_capture_stack(void **pcs, int max) {
#if defined(__APPLE__)
    diag_unwind_acc a = { pcs, 0, max };
    _Unwind_Backtrace(diag_unwind_step, &a);
    return a.n;
#elif defined(MARCH_HAVE_EXECINFO)
    return backtrace(pcs, max);
#else
    (void)pcs; (void)max;
    return 0;
#endif
}

/* Is [name] runtime or startup code rather than a March function?  The
 * runtime's global C symbols are march_- or __march_-prefixed; `main` and
 * `start` are the C entry. */
static int diag_runtime_symbol(const char *name) {
    return strncmp(name, "march_", 6) == 0 || strncmp(name, "__march", 7) == 0
        || strncmp(name, "_march", 6) == 0 || strcmp(name, "main") == 0
        || strcmp(name, "start") == 0;
}

/* Where March code is entered from the runtime: the walk ends here.  The
 * green-thread entry (march_scheduler.c) and the actor and task loops are
 * static, so they are named only where dladdr sees local symbols (macOS). */
static int diag_entry_symbol(const char *name) {
    return strcmp(name, "proc_trampoline") == 0
        || strcmp(name, "actor_green_thread") == 0
        || strcmp(name, "march_thunk_trampoline") == 0
        || strcmp(name, "march_main_entry_thunk") == 0;
}

/* Diagnostics.DiagFrame(fn_name, file, line): a fresh cell. */
static void *diag_frame_cell(const char *fn_name, size_t len) {
    void *cell = march_alloc(16 + 3 * 8);
    void **fp = (void **)((char *)cell + 16);
    fp[0] = march_string_lit(fn_name, (int64_t)len);
    fp[1] = march_string_lit("", 0);
    *(int64_t *)&fp[2] = 0;
    return cell;
}

/* The function tables a compiled program registers
 * (lib/tir/llvm_toplevel.ml's fn_table_block), one per LLVM unit: every
 * function the unit defines, with its source name, file and definition line
 * (NULL / 0 for compiler glue), in definition order, bounded above by the
 * unit's end marker (march_text_end).  A program emitted as one unit
 * registers one.
 *
 * Each registration is its own march_fn_unit, with its own text bounds and
 * its own index sorted by address.  A unit is indexed on the first lookup
 * that reaches it, not at startup: only a crash report reads it.  Units are
 * prepended to g_fn_units and never removed or changed once published, so a
 * lookup walks the list without a lock and a unit registered after the first
 * lookup is simply indexed by the next one.  g_fn_units_mu serialises
 * registration and indexing; [state] is the per-unit once flag.  Lookups come
 * from panic paths on any thread, never from a signal handler. */
typedef struct {
    const char *name;
    const char *file;
    int64_t     line;
    void       *fn;     /* last: see fn_table_block */
} march_fn_info;

enum { FN_UNIT_NEW = 0, FN_UNIT_USABLE = 1, FN_UNIT_UNUSABLE = 2 };

typedef struct march_fn_unit {
    const march_fn_info  *table;     /* as registered, definition order */
    int64_t               len;       /* > 0 */
    uintptr_t             text_end;  /* exclusive upper bound */
    march_fn_info        *sorted;    /* by address; set before state leaves NEW */
    _Atomic int           state;     /* FN_UNIT_* */
    struct march_fn_unit *next;      /* fixed before the unit is published */
} march_fn_unit;

static _Atomic(march_fn_unit *) g_fn_units    = NULL;
static pthread_mutex_t          g_fn_units_mu = PTHREAD_MUTEX_INITIALIZER;

void march_fn_table_register(const void *table, const int64_t *len, void *text_end) {
    int64_t n = len ? *len : 0;
    if (!table || n <= 0) return;             /* nothing a lookup could find */
    pthread_mutex_lock(&g_fn_units_mu);
    march_fn_unit *head = atomic_load_explicit(&g_fn_units, memory_order_relaxed);
    for (march_fn_unit *u = head; u; u = u->next)
        if (u->table == (const march_fn_info *)table) {   /* already registered */
            pthread_mutex_unlock(&g_fn_units_mu);
            return;
        }
    march_fn_unit *u = (march_fn_unit *)malloc(sizeof *u);
    if (u) {
        u->table    = (const march_fn_info *)table;
        u->len      = n;
        u->text_end = (uintptr_t)text_end;
        u->sorted   = NULL;
        atomic_init(&u->state, FN_UNIT_NEW);
        u->next     = head;
        atomic_store_explicit(&g_fn_units, u, memory_order_release);
    }
    pthread_mutex_unlock(&g_fn_units_mu);
}

static int fn_info_cmp(const void *a, const void *b) {
    uintptr_t x = (uintptr_t)((const march_fn_info *)a)->fn;
    uintptr_t y = (uintptr_t)((const march_fn_info *)b)->fn;
    return x < y ? -1 : x > y;
}

/* Sort [u]'s index if no lookup has yet; whether the unit is usable. */
static int fn_unit_index(march_fn_unit *u) {
    int st = atomic_load_explicit(&u->state, memory_order_acquire);
    if (st != FN_UNIT_NEW) return st == FN_UNIT_USABLE;
    pthread_mutex_lock(&g_fn_units_mu);
    st = atomic_load_explicit(&u->state, memory_order_relaxed);
    if (st == FN_UNIT_NEW) {
        st = FN_UNIT_UNUSABLE;
        march_fn_info *s = (march_fn_info *)malloc((size_t)u->len * sizeof *s);
        if (s) {
            memcpy(s, u->table, (size_t)u->len * sizeof *s);
            qsort(s, (size_t)u->len, sizeof *s, fn_info_cmp);
            /* The end marker must lie above every function, or the unit was
             * not laid out in one piece and the bound means nothing: do
             * without it. */
            if (u->text_end <= (uintptr_t)s[u->len - 1].fn) free(s);
            else { u->sorted = s; st = FN_UNIT_USABLE; }
        }
        atomic_store_explicit(&u->state, st, memory_order_release);
    }
    pthread_mutex_unlock(&g_fn_units_mu);
    return st == FN_UNIT_USABLE;
}

/* The entry whose function contains [pc]; NULL outside every registered unit
 * (runtime code, libc, a hot-reload patch, the gap between two units) or with
 * no usable table. */
static const march_fn_info *fn_table_lookup(uintptr_t pc) {
    for (march_fn_unit *u = atomic_load_explicit(&g_fn_units, memory_order_acquire);
         u; u = u->next) {
        if (!fn_unit_index(u)) continue;
        if (pc < (uintptr_t)u->sorted[0].fn || pc >= u->text_end) continue;
        int64_t lo = 0, hi = u->len - 1;
        while (lo < hi) {                 /* the last entry at or below pc */
            int64_t mid = lo + (hi - lo + 1) / 2;
            if ((uintptr_t)u->sorted[mid].fn <= pc) lo = mid; else hi = mid - 1;
        }
        return &u->sorted[lo];
    }
    return NULL;
}

/* Whether any registered unit has a usable table. */
static int fn_table_usable(void) {
    int usable = 0;
    for (march_fn_unit *u = atomic_load_explicit(&g_fn_units, memory_order_acquire);
         u; u = u->next)
        if (fn_unit_index(u)) usable = 1;
    return usable;
}

int march_fn_table_resolve(const void *pc, const char **name,
                           const char **file, int64_t *line) {
    const march_fn_info *e = fn_table_lookup((uintptr_t)pc);
    if (!e) return 0;
    if (name) *name = e->name;
    if (file) *file = e->file;
    if (line) *line = e->line;
    return 1;
}

/* The March frames of [pcs], from the function table: every pc inside a
 * named entry, innermost first.  Runtime frames are simply not in it, so the
 * panic machinery, the scheduler and the C entry drop out on their own. */
static void *diag_frames_from_table(void **pcs, int n) {
    void *lst = make_nil();
    const march_fn_info *kept[MARCH_DIAG_MAX_FRAMES];
    int k = 0;
    for (int i = 0; i < n && k < MARCH_DIAG_MAX_FRAMES; i++) {
        const march_fn_info *e = fn_table_lookup((uintptr_t)pcs[i] - 1);
        if (e && e->name) kept[k++] = e;
    }
    for (int i = k - 1; i >= 0; i--) {
        void *cell = march_alloc(16 + 3 * 8);
        void **fp = (void **)((char *)cell + 16);
        fp[0] = march_string_lit(kept[i]->name, (int64_t)strlen(kept[i]->name));
        fp[1] = march_string_lit(kept[i]->file, (int64_t)strlen(kept[i]->file));
        *(int64_t *)&fp[2] = kept[i]->line;
        lst = make_cons(cell, lst);
    }
    return lst;
}

/* The March frames of [pcs], innermost first, as a fresh List(DiagFrame):
 * from the function table when the program registered one, else (a program
 * built without it, a JIT) by dladdr.  Names come from dladdr, so a frame resolves only when its symbol is
 * visible to it: every symbol of a macOS executable, but on Linux only the
 * dynamic table of an --export-dynamic (hot-reload) build.  The walk skips
 * the panic machinery (everything up to and including march_panic, static
 * helpers included), keeps only frames of the executable's own image, skips
 * runtime symbols, and ends where March code was entered: at march_main
 * (reported as `main`, the March function it is) or a green-thread entry.
 * Stdlib frames are kept. */
static void *diag_frames_list(void **pcs, int n) {
    if (fn_table_usable()) return diag_frames_from_table(pcs, n);
#ifdef MARCH_HAVE_EXECINFO
    Dl_info self_info;
    void *self_base = dladdr((void *)&march_diag_observe, &self_info)
                      ? self_info.dli_fbase : NULL;
    const char *names[MARCH_DIAG_MAX_FRAMES];
    int kept = 0;
    int start = 0;
    for (int i = 0; i < n; i++) {
        Dl_info info;
        if (dladdr((void *)((uintptr_t)pcs[i] - 1), &info) && info.dli_sname
            && strcmp(info.dli_sname, "march_panic") == 0) {
            start = i + 1;
            break;
        }
    }
    for (int i = start; i < n && kept < MARCH_DIAG_MAX_FRAMES; i++) {
        Dl_info info;
        /* A return address points just past its call; step back into it so
         * a call that ends a function resolves to that function. */
        void *pc = (void *)((uintptr_t)pcs[i] - 1);
        if (!dladdr(pc, &info) || !info.dli_sname) continue;
        if (self_base && info.dli_fbase != self_base) continue;
        const char *name = info.dli_sname;
        if (strcmp(name, "march_main") == 0) { names[kept++] = "main"; break; }
        if (diag_entry_symbol(name)) break;
        if (diag_runtime_symbol(name)) continue;
        names[kept++] = name;
    }
    void *lst = make_nil();
    for (int i = kept - 1; i >= 0; i--)
        lst = make_cons(diag_frame_cell(names[i], strlen(names[i])), lst);
    return lst;
#else
    (void)pcs; (void)n;
    return make_nil();
#endif
}

/* Diagnostics.DiagCrash(kind, message, frames, pid, supervised, context,
 * site_file, site_line): a fresh cell holding its own reference to each
 * heap field ([message], [frames], [ctx] and [site_file] are borrowed). */
static void *diag_crash_cell(int kind, void *message, void *frames,
                             int64_t pid, int supervised, void *ctx,
                             void *site_file, int64_t site_line) {
    void *cell = march_alloc(16 + 8 * 8);
    void **fp = (void **)((char *)cell + 16);
    *(int64_t *)&fp[0] = kind;
    march_incrc(message);   fp[1] = message;
    march_incrc(frames);    fp[2] = frames;
    *(int64_t *)&fp[3] = pid;
    *(int64_t *)&fp[4] = supervised;
    march_incrc(ctx);       fp[5] = ctx;
    march_incrc(site_file); fp[6] = site_file;
    *(int64_t *)&fp[7] = site_line;
    return cell;
}

int64_t march_pid_index_of(void *actor);

static void diag_dispatch(int kind, const char *msg, size_t msg_len,
                          void *site_file, int64_t site_line) {
    pthread_mutex_lock(&g_diag_mu);
    int64_t n = 0;
    for (diag_observer *e = g_diag_observers; e; e = e->next) n++;
    void **cbs = n > 0 ? (void **)malloc((size_t)n * sizeof(void *)) : NULL;
    if (n > 0 && !cbs) { pthread_mutex_unlock(&g_diag_mu); return; }
    int64_t i = 0;
    for (diag_observer *e = g_diag_observers; e; e = e->next) {
        march_incrc(e->cb);
        cbs[i++] = e->cb;
    }
    pthread_mutex_unlock(&g_diag_mu);
    if (n == 0) return;

    void *pcs[MARCH_DIAG_MAX_FRAMES];
    int npc = diag_capture_stack(pcs, MARCH_DIAG_MAX_FRAMES);
    void *frames  = diag_frames_list(pcs, npc);
    void *message = march_string_lit(msg, (int64_t)msg_len);
    void *ctx     = march_diag_context_get();
    /* "" and 0 when the panic did not come from a recorded call site. */
    void *site    = site_line > 0 ? site_file : march_string_lit("", 0);
    if (site_line > 0) march_incrc(site);
    march_proc *cp = march_sched_current();
    int64_t pid = (cp && cp->actor) ? march_pid_index_of(cp->actor) : -1;
    int supervised = kind == MARCH_DIAG_KIND_ACTOR_CRASHED;

    /* An observer's panic must land on diag_jmp, not on a try_finally (or
     * test trap) around the panic being reported; nor may it leave a prefix
     * behind for a __try_call that catches the original. */
    int saved_in_test = march_test_in_test;
    const char *saved_prefix = PANIC_PREFIX_GET();
    march_test_in_test = 0;
    void **cslot = catch_slot();
    void *saved_catch = *cslot;
    *cslot = NULL;
    jmp_buf **jslot = diag_jmp_slot();
    for (volatile int64_t k = 0; k < n; k++) {
        void *frame_mark = march_frame_mark();
        march_cap_mark_t auth_mark = march_cap_mark();
        jmp_buf jb;
        *jslot = &jb;
        if (_setjmp(jb) == 0) {
            void *report = diag_crash_cell(kind, message, frames, pid, supervised, ctx,
                                           site, site_line > 0 ? site_line : 0);
            void *cb = cbs[k];
            void *(*fn)(void *, void *) = *(void *(**)(void *, void *))((char *)cb + 16);
            (void)fn(cb, report);   /* consumes cb's reference and report */
        }
        /* else: the observer panicked; what it held is abandoned, like a
         * crashed actor's frames. */
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        *jslot = NULL;
    }
    march_test_in_test = saved_in_test;
    *catch_slot() = saved_catch;
    PANIC_PREFIX_SET(saved_prefix);
    march_decrc(frames);
    march_decrc(message);
    march_decrc(ctx);
    march_decrc(site);
    free(cbs);
}

/* ── The unhandled-failure report on stderr ──────────────────────────────
 * What an unhandled panic prints before the process exits, in the layout of
 * a compile error (lib/errors/errors.ml's render_diagnostic) and of the
 * interpreter's report (bin/main.ml's report_runtime_failure): header,
 * headline with its code, the panic call's source line with a caret, then
 * the functions it was reached through.  A compiled frame carries its
 * function's definition line only, so the report shows where each function
 * starts and says so.  Source lines are read from the file named at compile
 * time; when it is not there the report gives file:line instead. */

#define MARCH_REPORT_MAX_CALLS 8

/* Line [line] of [file] into [buf], without its newline; 0 if unreadable. */
static int report_source_line(const char *file, int64_t line, char *buf, size_t cap) {
    if (!file || !*file || line <= 0) return 0;
    FILE *f = fopen(file, "r");
    if (!f) return 0;
    int64_t n = 1;
    int ok = 0;
    while (fgets(buf, (int)cap, f)) {
        size_t l = strlen(buf);
        int whole = l > 0 && buf[l - 1] == '\n';
        if (n == line) {
            while (l > 0 && (buf[l - 1] == '\n' || buf[l - 1] == '\r')) buf[--l] = '\0';
            ok = 1;
            break;
        }
        if (whole) n++;
    }
    fclose(f);
    return ok;
}

static int report_digits(int64_t n) {
    int d = 1;
    while (n >= 10) { n /= 10; d++; }
    return d;
}

static int report_has_prefix(const char *msg, size_t len, const char *pre) {
    size_t pl = strlen(pre);
    return len >= pl && memcmp(msg, pre, pl) == 0;
}

static void failure_report(const char *msg, size_t len, void *site_file,
                           int64_t site_line, int64_t col, int64_t end_col) {
    static int show_full = -1;
    if (show_full < 0) {
        const char *env = getenv("MARCH_BACKTRACE");
        show_full = (env && strcmp(env, "full") == 0) ? 1 : 0;
    }
    /* The functions on the stack, innermost first; a recursion's repeats
     * are one entry. */
    const march_fn_info *calls[MARCH_DIAG_MAX_FRAMES];
    int ncalls = 0, hidden = 0;
    if (fn_table_usable()) {
        void *pcs[MARCH_DIAG_MAX_FRAMES];
        int npc = diag_capture_stack(pcs, MARCH_DIAG_MAX_FRAMES);
        for (int i = 0; i < npc; i++) {
            const march_fn_info *e = fn_table_lookup((uintptr_t)pcs[i] - 1);
            if (!e || !e->name || !e->file) continue;
            if (!show_full && strncmp(e->file, "stdlib/", 7) == 0) { hidden++; continue; }
            if (ncalls > 0 && calls[ncalls - 1] == e) continue;
            calls[ncalls++] = e;
        }
    }
    char site_path[1024];
    site_path[0] = '\0';
    if (site_file && site_line > 0) {
        march_string *sf = (march_string *)site_file;
        size_t l = (size_t)sf->len < sizeof site_path - 1 ? (size_t)sf->len : sizeof site_path - 1;
        memcpy(site_path, sf->data, l);
        site_path[l] = '\0';
    }
    const char *head_file = site_path[0] ? site_path : (ncalls > 0 ? calls[0]->file : "");

    /* A failed `assert` panics with its own rendered report
     * (march_assert_fail): print that as it is, then the functions. */
    int own_report = len >= 3 && memcmp(msg, "-- ", 3) == 0;
    if (own_report) {
        fwrite(msg, 1, len, stderr);
        fputc('\n', stderr);
        site_path[0] = '\0';
        goto functions;
    }

    int dashes = 53 - 7 - (*head_file ? (int)strlen(head_file) + 1 : 0);
    if (dashes < 2) dashes = 2;
    fputs("-- RUNTIME ", stderr);
    for (int i = 0; i < dashes; i++) fputc('-', stderr);
    if (*head_file) fprintf(stderr, " %s", head_file);
    fputs("\n\n", stderr);

    const char *pre = PANIC_PREFIX_GET();
    const char *code = "panic";
    if (len == 28 && memcmp(msg, "non-exhaustive pattern match", 28) == 0) {
        fputs("The program panicked: no pattern of this `match` matched.", stderr);
    } else if (report_has_prefix(msg, len, "assertion failed")) {
        fputs("An assertion failed", stderr);
        fwrite(msg + 16, 1, len - 16, stderr);
    } else if (report_has_prefix(msg, len, "unreachable: ")) {
        fputs("The program reached code marked `unreachable`: ", stderr);
        fwrite(msg + 13, 1, len - 13, stderr);
    } else {
        if (pre && strcmp(pre, "todo: ") == 0) fputs("The program reached a `todo`: ", stderr);
        else if (pre) fputs("The program panicked: ", stderr);
        else { fputs("The program stopped with a run-time error: ", stderr); code = "runtime_error"; }
        fwrite(msg, 1, len, stderr);
    }
    fprintf(stderr, " [%s]\n", code);

functions: ;
    int shown = ncalls < MARCH_REPORT_MAX_CALLS ? ncalls : MARCH_REPORT_MAX_CALLS;
    int64_t widest = site_path[0] ? site_line : 0;
    for (int i = 0; i < shown; i++) if (calls[i]->line > widest) widest = calls[i]->line;
    int gutter = report_digits(widest);
    char text[1024];

    if (site_path[0]) {
        fputc('\n', stderr);
        if (report_source_line(site_path, site_line, text, sizeof text)) {
            int64_t tl = (int64_t)strlen(text);
            fprintf(stderr, "%*lld | %s\n", gutter, (long long)site_line, text);
            /* A negative column: the site is the enclosing function, not
             * the failing expression (march_int_overflow), so no caret. */
            if (col >= 0 && col <= tl) {
                int64_t stop = (end_col > col && end_col <= tl) ? end_col : tl;
                int64_t carets = stop - col > 0 ? stop - col : 1;
                for (int64_t i = 0; i < gutter + 3 + col; i++) fputc(' ', stderr);
                for (int64_t i = 0; i < carets; i++) fputc('^', stderr);
                fputc('\n', stderr);
            } else {
                fputs("    The failure is inside this function.\n", stderr);
            }
        } else {
            fprintf(stderr, "    at %s:%lld\n", site_path, (long long)site_line);
        }
    }
    if (shown > 0) {
        fputs("\n    It was reached through these functions, innermost first:\n\n", stderr);
        const char *prev = head_file;
        for (int i = 0; i < shown; i++) {
            const march_fn_info *e = calls[i];
            if (report_source_line(e->file, e->line, text, sizeof text)) {
                if (strcmp(e->file, prev) != 0) fprintf(stderr, "    in %s:\n", e->file);
                fprintf(stderr, "%*lld | %s\n", gutter, (long long)e->line, text);
            } else {
                fprintf(stderr, "    `%s`, defined at %s:%lld\n", e->name, e->file,
                        (long long)e->line);
            }
            prev = e->file;
        }
        fputc('\n', stderr);
        if (ncalls > shown)
            fprintf(stderr, "    %d more not shown.\n", ncalls - shown);
        fputs("    Each line is where that function starts: a compiled program does not record\n"
              "    the line of each call, and leaves out functions the optimiser merged into\n"
              "    their callers. Run the program with `march` instead of compiling it to see\n"
              "    each call.\n", stderr);
        if (hidden > 0)
            fputs("    Functions of the standard library are left out; set MARCH_BACKTRACE=full\n"
                  "    to see them.\n", stderr);
    }
    fputc('\n', stderr);
}

void march_panic(void *s) {
    march_string *ms = (march_string *)s;
    march_log_depth_reset();
    march_drop_depth_reset();
    /* Whether this panic owns [ms] (see march_panic_msg_owned); consumed
     * here so a later panic from another caller never inherits it. */
    int msg_owned = march_panic_msg_owned;
    march_panic_msg_owned = 0;
    void *report_file = NULL;
    int64_t report_line = 0, site_col = 0, site_end_col = 0;
    /* Diagnostics (see "Diagnostics: crash observers" above).  First: a
     * panic raised by a crash observer itself, outside any try_finally of
     * the observer's own, ends that observer and nothing else. */
    {
        /* Every panic consumes the recorded site and the re-raise flag,
         * reported or not, an observer's own included, so neither is left
         * for the next panic.  (An observer panicking inside its own
         * try_finally re-raises onto diag_jmp below; taking the flag after
         * that longjmp left it set, and the next real crash went
         * unreported.) */
        void *site_file = NULL;
        int64_t site_line = diag_take_site(&site_file, &site_col, &site_end_col);
        int reraise = march_panic_reraise;
        march_panic_reraise = 0;
        jmp_buf **dj = diag_jmp_slot();
        march_catch *k = (march_catch *)*catch_slot();
        if (*dj && !k && !march_test_in_test) _longjmp(**dj, 1);
        if (!*dj && !reraise && !march_panic_handled
            && atomic_load_explicit(&g_diag_count, memory_order_relaxed) > 0
            && !catch_chain_handles()) {
            march_proc *cp = march_sched_current();
            diag_dispatch(cp && cp->crash_jmp ? MARCH_DIAG_KIND_ACTOR_CRASHED
                                              : MARCH_DIAG_KIND_PANIC,
                          ms->data, (size_t)ms->len, site_file, site_line);
        }
        report_file = site_file;
        report_line = site_line;
    }
    /* Inside a catcher on this thread: hand it the message and unwind to it
     * (see "Catching a panic").  The prefix is consumed here, like the
     * recorded site above. */
    {
        march_catch *k = (march_catch *)*catch_slot();
        if (k) {
            k->prefix = PANIC_PREFIX_GET();
            PANIC_PREFIX_SET(NULL);
            /* An owned message moves to the catcher, which releases it
             * (march_caught_panic_message); a borrowed one is copied. */
            k->msg = msg_owned ? (void *)ms : march_string_lit(ms->data, ms->len);
            march_unwind_jump(&k->jb);
        }
    }
    /* In test mode, capture the message and longjmp back to the test runner
       instead of terminating the process. */
    if (march_test_in_test) {
        /* Reset the call stack so it doesn't bleed into the next test. */
        march_frame_reset();
        int len = (int)ms->len < (int)sizeof(march_test_fail_buf) - 1
                  ? (int)ms->len : (int)sizeof(march_test_fail_buf) - 1;
        memcpy(march_test_fail_buf, ms->data, (size_t)len);
        march_test_fail_buf[len] = '\0';
        if (msg_owned) march_decrc(ms);
        _longjmp(march_test_jmp_buf, 1);
    }
    /* Compiled actor supervision: a panic inside a supervised child's
     * message handler longjmp's back into actor_green_thread instead of
     * exit(1)-ing the whole process (see march_proc.crash_jmp's doc
     * comment in march_scheduler.h for why this is stored on the proc,
     * not a _Thread_local — this scheduler is work-stealing across
     * multiple OS threads, so the currently-running proc can migrate). */
    march_proc *cur_proc = march_sched_current();
    if (cur_proc && cur_proc->crash_jmp) {
        size_t len = (size_t)ms->len;
        char *copy = (char *)malloc(len + 1);
        if (!copy) {
            fputs("march: out of memory copying actor crash reason\n", stderr);
            exit(1);
        }
        memcpy(copy, ms->data, len);
        copy[len] = '\0';
        free(cur_proc->crash_message);
        cur_proc->crash_message = copy;
        cur_proc->crash_message_len = len;
        /* The crash reason is the copy; an owned message is done with. */
        if (msg_owned) march_decrc(ms);
        if (march_unwind_pads && cur_proc->crash_jmp == cur_proc->death_jmp)
            tl_dying_actor_pid = cur_proc->pid;   /* reset where it lands */
        march_unwind_jump(cur_proc->crash_jmp);
    }
    /* Uncaught: the log lines written before it come out before its report. */
    march_logbuf_flush_all();
    {
        /* The crash ring sees an unsupervised panic too, for the crash
         * dump that runs at exit (R7 of the observe plan). */
        int64_t pid = (cur_proc && cur_proc->actor)
            ? march_pid_index_of(cur_proc->actor) : -1;
        crash_ring_push(pid, NULL, MARCH_CRASH_KIND_PANIC,
                        cur_proc ? atomic_load_explicit(&cur_proc->code_epoch,
                                                        memory_order_relaxed) : 0,
                        -1, 0, ms->data, (size_t)ms->len);
    }
    failure_report(ms->data, (size_t)ms->len, report_file, report_line,
                   site_col, site_end_col);
    fflush(stderr);
    /* MARCH_CRASH_DUMP: the unsupervised panic leaves a dump (see
     * march_observe_snapshot.c; a no-op when unset). */
    (void)march_fatal_dump("panic");
    exit(1);
}

/* ── Checked integer division / remainder ────────────────────────────────── */
/*
 * The compiled backend lowers int_div / int_mod / int_mod_euclid /
 * int_div_euclid through these helpers instead of emitting a raw
 * sdiv/srem/urem so that a zero
 * divisor traps via march_panic — matching the interpreter, which raises
 * "<op>: division by zero" (see eval.ml).  Raw hardware division by zero is
 * undefined (SIGFPE on x86, garbage on some ARM paths); pre-fix, compiled
 * code silently returned a junk value and kept running, and the property
 * runner reported a crashing property as passing.
 *
 * march_panic longjmps back to the test harness when inside a test (so
 * __try_call / the property runner catches it); otherwise it prints and
 * exits 1.  The message text matches the interpreter byte-for-byte so the
 * two backends agree under the oracle.
 *
 * Non-zero behaviour: idiv/imod use signed C operators (matching sdiv/srem);
 * ediv/emod implement signed Euclidean division/remainder (non-negative
 * remainder), mirroring eval.ml's int_div_euclid/int_mod_euclid. */
static int64_t march_div_by_zero(const char *op) {
    char buf[64];
    int  n = snprintf(buf, sizeof buf, "%s: division by zero", op);
    march_panic_owned(march_string_lit(buf, (int64_t)n));
    return 0; /* unreachable: march_panic does not return */
}

int64_t march_checked_idiv(int64_t a, int64_t b) {
    if (b == 0) return march_div_by_zero("int_div");
    return a / b;
}

int64_t march_checked_imod(int64_t a, int64_t b) {
    if (b == 0) return march_div_by_zero("int_mod");
    return a % b;
}

/* Euclidean remainder (int_mod_euclid): the remainder is always non-negative
 * and strictly less than |b|. Mirrors eval.ml byte-for-byte:
 *   r = a mod b; if r < 0 then r + abs b else r
 * The previous lowering used unsigned `%`, which agrees with this only when the
 * divisor is positive; for a NEGATIVE divisor it diverged from the interpreter
 * (e.g. int_mod_euclid(-7, -3) → -7 unsigned vs. 2 Euclidean). Signed `%` gives
 * a remainder with the dividend's sign, so the correction adds |b| when it is
 * negative. (abs(b) for b == INT64_MIN is unrepresentable, matching eval.ml's
 * own OCaml `abs min_int` edge — not defended here, no caller reaches it.) */
int64_t march_checked_emod(int64_t a, int64_t b) {
    if (b == 0) return march_div_by_zero("int_mod_euclid");
    int64_t r = a % b;
    if (r < 0) return r + (b < 0 ? -b : b);
    return r;
}

/* Euclidean division (int_div_euclid): the quotient q such that the Euclidean
 * remainder a - q*b is always non-negative. Mirrors eval.ml byte-for-byte:
 *   q = a / b; r = a - q*b; if r < 0 then (b > 0 ? q-1 : q+1) else q
 * C's `/` truncates toward zero like OCaml's, so the correction step is what
 * turns truncated division into Euclidean division. Signed throughout, the
 * div-side pair of march_checked_emod above. */
int64_t march_checked_ediv(int64_t a, int64_t b) {
    if (b == 0) return march_div_by_zero("int_div_euclid");
    int64_t q = a / b;
    int64_t r = a - q * b;
    if (r < 0) return (b > 0) ? q - 1 : q + 1;
    return q;
}

/* Floor division / modulo (int_div_floor / int_mod_floor): the quotient rounds
 * toward -infinity and the remainder takes the DIVISOR's sign. Mirrors eval.ml:
 *   q = a / b; r = a - q*b; if r != 0 && (r < 0) != (b < 0) then q - 1 else q
 * For b > 0 this equals the Euclidean pair; they differ only for b < 0. */
int64_t march_checked_ifloordiv(int64_t a, int64_t b) {
    if (b == 0) return march_div_by_zero("int_div_floor");
    int64_t q = a / b;
    int64_t r = a - q * b;
    if (r != 0 && ((r < 0) != (b < 0))) return q - 1;
    return q;
}

int64_t march_checked_ifloormod(int64_t a, int64_t b) {
    if (b == 0) return march_div_by_zero("int_mod_floor");
    int64_t r = a % b;
    if (r != 0 && ((r < 0) != (b < 0))) return r + b;
    return r;
}

/* The `/` and `%` infix operators (is_int_arith in llvm_emit.ml) lower to these
 * instead of march_checked_idiv/imod because the interpreter raises the BARE
 * messages "division by zero" / "modulo by zero" for the operator forms — with
 * no "int_div:" / "int_mod:" prefix (see eval.ml base_env entries for "/" and
 * "%").  The oracle compares stdout via __try_call, so the text must match the
 * interpreter byte-for-byte. */
/* An extern returning Int handed back a C int64_t outside [-2^62, 2^62),
 * which has no March Int (63 bits).  Called by the range-checking wrapper
 * the compiler emits for such an extern (Llvm_toplevel.ffi_int_shim_wanted);
 * the text matches the interpreter's (Eval.dynamic_ffi_call). */
void march_ffi_int_range_panic(const char *sym, int64_t v) {
    char buf[512];
    int n = snprintf(buf, sizeof buf, "extern `%s` returned %lld, outside Int's range",
                     sym, (long long)v);
    if (n < 0) n = 0;
    if (n >= (int)sizeof buf) n = (int)sizeof buf - 1;
    march_panic_owned(march_string_lit(buf, n));
}

int64_t march_checked_div_op(int64_t a, int64_t b) {
    if (b == 0) { march_panic_owned(march_string_lit("division by zero", 16)); return 0; }
    return a / b;
}

int64_t march_checked_mod_op(int64_t a, int64_t b) {
    if (b == 0) { march_panic_owned(march_string_lit("modulo by zero", 14)); return 0; }
    return a % b;
}

/* An Int `+ - *` or negation whose result left the 63-bit range
 * (specs/lang/type-system.md, "Int width and overflow"): the cold edge of
 * Llvm_ctx.emit_checked_int_op.  [op] is 0 add, 1 subtract, 2 multiply,
 * 3 negate; the messages are the interpreter's (eval_runtime.ml's
 * arith_overflow) byte for byte, since the oracle compares them.  [file] and
 * [line] are the enclosing function's source site (a C string, or NULL),
 * recorded the way march_panic_site records a `panic` call's. */
void march_int_overflow(int64_t op, const char *file, int64_t line) {
    static const char *const msgs[] = {
        "attempt to add with overflow", "attempt to subtract with overflow",
        "attempt to multiply with overflow", "attempt to negate with overflow",
    };
    const char *m = (op >= 0 && op < 4) ? msgs[op] : msgs[0];
    if (file && line > 0)
        march_panic_site(march_string_lit(file, (int64_t)strlen(file)), line, -1, 0);
    march_panic_owned(march_string_lit(m, (int64_t)strlen(m)));
    abort();  /* march_panic does not return */
}

/* int_shl / int_shr with a count that is not a literal in [0, 62].  March Int
 * is 63-bit (specs/lang/type-system.md, "Int width and overflow"), so a count
 * outside [0, 62] panics with the interpreter's message instead of being a
 * poison LLVM shift.  int_shl's result is wrapped to 63 bits by the caller;
 * int_shr is arithmetic (sign-propagating) on both backends. */
int64_t march_checked_shl(int64_t a, int64_t n) {
    if (n < 0 || n >= 63) {
        march_panic_owned(march_string_lit("int_shl: shift out of range", 27));
        return 0;
    }
    return (int64_t)((uint64_t)a << n);
}

int64_t march_checked_shr(int64_t a, int64_t n) {
    if (n < 0 || n >= 63) {
        march_panic_owned(march_string_lit("int_shr: shift out of range", 27));
        return 0;
    }
    return a >> n;
}

/* ── Test harness ────────────────────────────────────────────────────────── */

/* State used by the test runner.  These are process-global because test
   binaries are single-threaded during test execution. */
jmp_buf  march_test_jmp_buf;
int      march_test_in_test  = 0;
/* 16 KiB: a failed assertion's report (march_assert_fail) carries a
   source line, both values and a caret line each, and a property failure
   (stdlib/check.march) nests one inside its own. */
char     march_test_fail_buf[16384];

static int  test_verbose    = 0;
static char test_filter[256] = "";

/* Counters across all march_test_run calls */
static int test_total   = 0;
static int test_failed  = 0;

/* Failure list — stored as a flat array of (name, msg) string pairs.
   At most 2048 failures recorded to avoid unbounded allocation. */
#define MARCH_TEST_MAX_FAILURES 2048
static char *test_failure_names[MARCH_TEST_MAX_FAILURES];
static char *test_failure_msgs[MARCH_TEST_MAX_FAILURES];
static int   test_failure_count = 0;

/* `forge test --affected` names the tests to run by position and reads back
   which ones ran.  --only=FILE holds one position per line (0 is the first
   test of the binary); --results=FILE gets a line "<position> ok" or
   "<position> fail" as each test ends, flushed, so a run that dies says
   nothing about the test it died in. */
static int            test_index    = 0;
static unsigned char *test_only     = NULL;
static long           test_only_len = 0;
static FILE          *test_results  = NULL;

static void test_read_only(const char *path) {
    FILE *f = fopen(path, "r");
    if (!f) {
        /* Never fall back to running everything: the caller would believe
           its selection was used. */
        fprintf(stderr, "march: cannot read the test selection %s\n", path);
        _exit(2);
    }
    test_only = (unsigned char *)calloc(1, 1);
    long n;
    while (fscanf(f, "%ld", &n) == 1) {
        if (n < 0) continue;
        if (n >= test_only_len) {
            long len = n * 2 + 64;
            test_only = (unsigned char *)realloc(test_only, (size_t)len);
            memset(test_only + test_only_len, 0, (size_t)(len - test_only_len));
            test_only_len = len;
        }
        test_only[n] = 1;
    }
    fclose(f);
}

static void test_result(int index, const char *verdict) {
    if (!test_results) return;
    fprintf(test_results, "%d %s\n", index, verdict);
    fflush(test_results);
}

/* Parse --verbose / -v, --filter=..., --only=FILE and --results=FILE. */
void march_test_init(int32_t argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--verbose") == 0 || strcmp(argv[i], "-v") == 0) {
            test_verbose = 1;
        } else if (strncmp(argv[i], "--filter=", 9) == 0) {
            strncpy(test_filter, argv[i] + 9, sizeof(test_filter) - 1);
            test_filter[sizeof(test_filter) - 1] = '\0';
        } else if (strncmp(argv[i], "--only=", 7) == 0) {
            test_read_only(argv[i] + 7);
        } else if (strncmp(argv[i], "--results=", 10) == 0) {
            test_results = fopen(argv[i] + 10, "w");
            if (!test_results) {
                fprintf(stderr, "march: cannot write the test results to %s\n", argv[i] + 10);
                _exit(2);
            }
        }
    }
}

/* The running test's panic header (march_test_header): a rendered
   `-- TEST FAILURE --` report pointing at its `test "..."` line, with \x01
   where the panic message goes (lib/errors/test_report.ml, panic_header).
   The test body sets it first thing (Lower_tests); march_test_run clears
   it before each test. */
static const char *test_cur_header = NULL;
static int64_t     test_cur_header_len = 0;

void *march_test_header(void *header) {
    march_string *s = (march_string *)header;
    test_cur_header = s ? s->data : NULL;
    test_cur_header_len = s ? s->len : 0;
    return NULL;
}

/* The message a failed test reports: a rendered report as it is, any
   other panic message put into the test's panic header. */
static char *test_failure_message(void) {
    const char *fail = march_test_fail_buf[0] ? march_test_fail_buf : "assertion failed";
    if (strncmp(fail, "-- TEST FAILURE ", 16) == 0 || !test_cur_header)
        return strdup(fail);
    const char *hole = memchr(test_cur_header, '\x01', (size_t)test_cur_header_len);
    if (!hole) return strdup(fail);
    size_t pre = (size_t)(hole - test_cur_header);
    size_t post = (size_t)test_cur_header_len - pre - 1;
    size_t fl = strlen(fail);
    char *m = (char *)malloc(pre + fl + post + 1);
    memcpy(m, test_cur_header, pre);
    memcpy(m + pre, fail, fl);
    memcpy(m + pre + fl, hole + 1, post);
    m[pre + fl + post] = '\0';
    return m;
}

/* Print [msg] with every non-empty line indented by [indent]. */
static void test_print_indented(const char *indent, const char *msg) {
    const char *p = msg;
    while (*p) {
        const char *nl = strchr(p, '\n');
        size_t n = nl ? (size_t)(nl - p) : strlen(p);
        if (n > 0) printf("%s%.*s", indent, (int)n, p);
        printf("\n");
        if (!nl) break;
        p = nl + 1;
    }
}

/* Run the setup_all function once before any tests. */
void march_test_setup_all(void (*fn)(void)) {
    if (fn) fn();
}

/* ── Crash-trapping test mode (MARCH_TEST_TRAP_SIGNALS=1) ────────────────
   Converts hardware faults (SIGSEGV/SIGBUS/SIGILL/SIGFPE) and abort()
   (SIGABRT — e.g. the RC-underflow guard) that occur INSIDE a test into
   ordinary recorded failures via the existing march_test_jmp_buf panic
   path, so one suite run reports EVERY crashing test instead of dying at
   the first.  This is an inventory tool for compiler bug hunts: after a
   caught SIGSEGV the heap may be inconsistent, so subsequent results are
   advisory.  Off by default — no behavior change unless the env var is
   set.  Faults outside a test, or on a thread other than the test-runner
   thread (longjmp across threads is UB), re-raise with the default
   handler so real crashes still crash. */
static pthread_t march_test_trap_thread;
static void march_test_signal_handler(int sig) {
    if (march_test_in_test
        && pthread_equal(pthread_self(), march_test_trap_thread)) {
        const char *nm =
            sig == SIGSEGV ? "SIGSEGV" :
            sig == SIGBUS  ? "SIGBUS"  :
            sig == SIGILL  ? "SIGILL"  :
            sig == SIGFPE  ? "SIGFPE"  :
            sig == SIGABRT ? "SIGABRT" : "signal";
        snprintf(march_test_fail_buf, sizeof(march_test_fail_buf),
                 "CRASH: %s — trapped by MARCH_TEST_TRAP_SIGNALS; "
                 "subsequent test results are advisory", nm);
        /* _longjmp leaves the signal mask alone, and the kernel blocked [sig]
         * for this handler: unblock it, or the next such fault would kill the
         * process instead of reaching this handler. */
        sigset_t m;
        sigemptyset(&m);
        sigaddset(&m, sig);
        pthread_sigmask(SIG_UNBLOCK, &m, NULL);
        _longjmp(march_test_jmp_buf, 1);
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

static void march_test_install_traps(void) {
    static int done = 0;
    if (done) return;
    done = 1;
    const char *v = getenv("MARCH_TEST_TRAP_SIGNALS");
    if (!v || !v[0] || strcmp(v, "0") == 0) return;
    march_test_trap_thread = pthread_self();
    int sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT };
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++)
        signal(sigs[i], march_test_signal_handler);
}

/* Run a single test function, with optional per-test setup.
   name is a NUL-terminated C string (from the LLVM constant). */
void march_test_run(void (*fn)(void), const char *name, void (*setup)(void)) {
    int index = test_index++;
    if (test_only && (index >= test_only_len || !test_only[index]))
        return;
    /* Apply filter (case-sensitive substring match). */
    if (test_filter[0] != '\0' && strstr(name, test_filter) == NULL)
        return;
    march_test_install_traps();

    test_total++;
    if (setup) setup();

    march_test_fail_buf[0] = '\0';
    test_cur_header = NULL;
    test_cur_header_len = 0;
    march_test_in_test = 1;
    march_panic_handled = 1;   /* a failing test is not a crash to report */
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    void *catch_mark = *catch_slot();
    int jmp_rc = _setjmp(march_test_jmp_buf);
    march_frame_unwind(frame_mark);
    march_cap_unwind(auth_mark);
    /* A trapped fault (march_test_signal_handler) jumps here past any
       catcher the test was inside; drop them from the chain. */
    *catch_slot() = catch_mark;
    if (jmp_rc == 0) {
        fn();
        march_logbuf_flush_all();
        march_test_in_test = 0;
        march_panic_handled = 0;
        /* Test passed */
        test_result(index, "ok");
        if (test_verbose) {
            printf("  \xe2\x9c\x93 %s\n", name);
            fflush(stdout);
        } else {
            printf(".");
            fflush(stdout);
        }
    } else {
        march_logbuf_flush_all();
        march_test_in_test = 0;
        march_panic_handled = 0;
        /* Test failed (panic / assertion) */
        test_result(index, "fail");
        char *msg = test_failure_message();
        if (test_verbose) {
            printf("  \xe2\x9c\x97 %s\n", name);
            test_print_indented("    ", msg);
            fflush(stdout);
        } else {
            printf("F");
            fflush(stdout);
        }
        if (test_failure_count < MARCH_TEST_MAX_FAILURES) {
            test_failure_names[test_failure_count] = strdup(name);
            test_failure_msgs[test_failure_count]  = msg;
            test_failure_count++;
        } else free(msg);
        test_failed++;
    }
}

/* Print the final summary and return an exit code (0 = all pass, 1 = failures). */
int32_t march_test_report(void) {
    if (!test_verbose) printf("\n");
    if (test_failed > 0 && !test_verbose) {
        printf("\n%d failure(s):\n\n", test_failure_count);
        for (int i = 0; i < test_failure_count; i++) {
            printf("FAIL: \"%s\"\n", test_failure_names[i]);
            test_print_indented("  ", test_failure_msgs[i]);
            printf("\n");
            free(test_failure_names[i]);
            free(test_failure_msgs[i]);
        }
    }
    printf("Finished: %d test%s, %d failure%s\n",
           test_total,  test_total  == 1 ? "" : "s",
           test_failed, test_failed == 1 ? "" : "s");
    march_logbuf_flush_all();
    fflush(stdout);
    fflush(stderr);
    /* Exit immediately with the test result.  A test may have spawned an actor,
       lazily starting the background scheduler thread (sched_bg_entry); letting
       main return would run libc teardown that can join/race that thread,
       hanging the runner (uninterruptible) or crashing it (exit 255) even when
       every test passed.  _exit skips atexit/destructors/thread-joins so the
       runner always terminates with the correct code. */
    int32_t code = test_failed > 0 ? 1 : 0;
    _exit(code);
    return code;
}

/* ── Test-failure reports: march_assert_fail ─────────────────────────────── */
/*
 * __assert_fail(meta, left, right): a failed `assert` in compiled code.
 * Lowering (Lower_expr's EAssert arm) rendered the report's header at
 * compile time, the source line and caret included, and passes it in [meta]
 * with the operator, both sides' source text and a quoting flag per side,
 * separated by \x1f.  [left] / [right] are the operands' `to_string`.  This
 * builds the body below the header and panics with the whole report.
 *
 * The parser, differ and renderer are a line-for-line port of
 * lib/errors/test_report.ml, which the interpreter runs; the two must print
 * byte for byte the same (test/run_test_reports.ml runs every golden case
 * both ways).  Change one, change the other.
 *
 * Only reached when an assertion has already failed, so it favours plain
 * code over speed and frees what it allocates before panicking.
 */

typedef struct { char *p; size_t len, cap; } tr_buf;

static void tr_add_n(tr_buf *b, const char *s, size_t n) {
    if (b->len + n + 1 > b->cap) {
        size_t cap = b->cap ? b->cap : 64;
        while (b->len + n + 1 > cap) cap *= 2;
        b->p = (char *)realloc(b->p, cap);
        b->cap = cap;
    }
    memcpy(b->p + b->len, s, n);
    b->len += n;
    b->p[b->len] = '\0';
}
static void tr_add(tr_buf *b, const char *s) { tr_add_n(b, s, strlen(s)); }
static char *tr_take(tr_buf *b) {
    if (!b->p) { tr_add_n(b, "", 0); }
    char *p = b->p; b->p = NULL; b->len = b->cap = 0; return p;
}
static char *tr_dup_n(const char *s, size_t n) {
    char *p = (char *)malloc(n + 1);
    memcpy(p, s, n); p[n] = '\0'; return p;
}

#define TR_ELLIPSIS "\xe2\x80\xa6"
#define TR_ELIDE_OVER 60

static int tr_cont(char c) { return ((unsigned char)c & 0xc0) == 0x80; }

static int tr_width(const char *s) {
    int w = 0;
    for (; *s; s++) if (!tr_cont(*s)) w++;
    return w;
}

/* test_report.ml's [clip]: at most [max] columns, the last an ellipsis. */
static char *tr_clip(const char *s, int max) {
    if (tr_width(s) <= max) return tr_dup_n(s, strlen(s));
    tr_buf b = {0};
    int w = 0;
    size_t i = 0, n = strlen(s);
    while (i < n && (w < max - 1 || tr_cont(s[i]))) {
        if (!tr_cont(s[i])) w++;
        tr_add_n(&b, s + i, 1);
        i++;
    }
    tr_add(&b, TR_ELLIPSIS);
    return tr_take(&b);
}

/* test_report.ml's [quote]. */
static char *tr_quote(const char *s, size_t n) {
    tr_buf b = {0};
    tr_add(&b, "\"");
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)s[i];
        char tmp[8];
        switch (c) {
        case '"':  tr_add(&b, "\\\""); break;
        case '\\': tr_add(&b, "\\\\"); break;
        case '\n': tr_add(&b, "\\n"); break;
        case '\t': tr_add(&b, "\\t"); break;
        case '\r': tr_add(&b, "\\r"); break;
        default:
            if (c < 0x20 || c == 0x7f) {
                snprintf(tmp, sizeof tmp, "\\x%02x", c);
                tr_add(&b, tmp);
            } else tr_add_n(&b, (const char *)&s[i], 1);
        }
    }
    tr_add(&b, "\"");
    return tr_take(&b);
}

typedef enum { TR_LEAF, TR_STR, TR_LIST, TR_TUPLE, TR_RECORD, TR_CTOR } tr_kind;

typedef struct tr_node {
    tr_kind kind;
    char *text;               /* LEAF/STR: the text; CTOR/RECORD: the name ("" none) */
    const char *sep;          /* RECORD: ": " or " = " */
    int n;
    struct tr_node **items;
    char **keys;              /* RECORD */
} tr_node;

static tr_node *tr_new(tr_kind k) {
    tr_node *v = (tr_node *)calloc(1, sizeof(tr_node));
    v->kind = k; return v;
}

static void tr_free(tr_node *v) {
    if (!v) return;
    for (int i = 0; i < v->n; i++) {
        tr_free(v->items[i]);
        if (v->keys) free(v->keys[i]);
    }
    free(v->items); free(v->keys); free(v->text); free(v);
}

static void tr_push(tr_node *v, tr_node *item, char *key) {
    v->items = (tr_node **)realloc(v->items, sizeof(tr_node *) * (size_t)(v->n + 1));
    v->items[v->n] = item;
    if (v->kind == TR_RECORD) {
        v->keys = (char **)realloc(v->keys, sizeof(char *) * (size_t)(v->n + 1));
        v->keys[v->n] = key;
    }
    v->n++;
}

typedef struct { const char *s; size_t n, pos; int bad; } tr_parser;

static int tr_is_delim(char c) {
    return c == ',' || c == '(' || c == ')' || c == '[' || c == ']'
        || c == '{' || c == '}' || c == '"';
}

static int tr_is_ident(const char *s) {
    if (!*s) return 0;
    if (!(isalpha((unsigned char)s[0]) || s[0] == '_')) return 0;
    for (const char *p = s; *p; p++)
        if (!(isalnum((unsigned char)*p) || *p == '_' || *p == '.')) return 0;
    return 1;
}

/* OCaml's String.trim: ' ', '\012', '\n', '\r', '\t'. */
static int tr_is_trim(char c) {
    return c == ' ' || c == '\012' || c == '\n' || c == '\r' || c == '\t';
}
static char *tr_trim_dup(const char *s, size_t n) {
    size_t a = 0, b = n;
    while (a < b && tr_is_trim(s[a])) a++;
    while (b > a && tr_is_trim(s[b - 1])) b--;
    return tr_dup_n(s + a, b - a);
}

static void tr_skip(tr_parser *p) { while (p->pos < p->n && p->s[p->pos] == ' ') p->pos++; }
static int tr_peek(tr_parser *p) { return p->pos < p->n ? (unsigned char)p->s[p->pos] : -1; }

static tr_node *tr_value(tr_parser *p);

/* Items up to [close]; NULL on an unreadable sequence. */
static tr_node *tr_seq(tr_parser *p, tr_kind k, char close) {
    tr_node *v = tr_new(k);
    tr_skip(p);
    if (tr_peek(p) == close) { p->pos++; return v; }
    for (;;) {
        tr_node *x = tr_value(p);
        if (!x) { tr_free(v); return NULL; }
        tr_push(v, x, NULL);
        tr_skip(p);
        int c = tr_peek(p);
        if (c == ',') { p->pos++; continue; }
        if (c == close) { p->pos++; return v; }
        tr_free(v); return NULL;
    }
}

static tr_node *tr_fields(tr_parser *p, char *name) {
    tr_node *v = tr_new(TR_RECORD);
    v->text = name;
    v->sep = NULL;
    tr_skip(p);
    if (tr_peek(p) == '}') { p->pos++; v->sep = ": "; return v; }
    for (;;) {
        tr_skip(p);
        size_t start = p->pos;
        while (p->pos < p->n && p->s[p->pos] != ':' && p->s[p->pos] != '='
               && !tr_is_delim(p->s[p->pos])) p->pos++;
        int c = tr_peek(p);
        const char *this_sep = c == ':' ? ": " : c == '=' ? " = " : NULL;
        if (!this_sep || (v->sep && strcmp(v->sep, this_sep) != 0)) { tr_free(v); return NULL; }
        v->sep = this_sep;
        char *key = tr_trim_dup(p->s + start, p->pos - start);
        if (!tr_is_ident(key)) { free(key); tr_free(v); return NULL; }
        p->pos++;
        tr_node *x = tr_value(p);
        if (!x) { free(key); tr_free(v); return NULL; }
        tr_push(v, x, key);
        tr_skip(p);
        c = tr_peek(p);
        if (c == ',') { p->pos++; continue; }
        if (c == '}') { p->pos++; return v; }
        tr_free(v); return NULL;
    }
}

static tr_node *tr_value(tr_parser *p) {
    tr_skip(p);
    int c = tr_peek(p);
    if (c < 0) return NULL;
    if (c == '"') {
        size_t start = p->pos;
        p->pos++;
        while (p->pos < p->n && p->s[p->pos] != '"') {
            if (p->s[p->pos] == '\\') p->pos++;
            p->pos++;
        }
        if (p->pos >= p->n) return NULL;
        p->pos++;
        tr_node *v = tr_new(TR_STR);
        v->text = tr_dup_n(p->s + start, p->pos - start);
        return v;
    }
    if (c == '[') { p->pos++; return tr_seq(p, TR_LIST, ']'); }
    if (c == '(') {
        p->pos++;
        tr_node *v = tr_seq(p, TR_TUPLE, ')');
        if (v && v->n == 0) { v->kind = TR_LEAF; v->text = tr_dup_n("()", 2); }
        return v;
    }
    if (c == '{') { p->pos++; return tr_fields(p, tr_dup_n("", 0)); }
    if (tr_is_delim((char)c)) return NULL;
    size_t start = p->pos;
    while (p->pos < p->n && !tr_is_delim(p->s[p->pos])) p->pos++;
    char *text = tr_trim_dup(p->s + start, p->pos - start);
    if (!*text) { free(text); return NULL; }
    if (p->pos < p->n && p->s[p->pos] == '(' && tr_is_ident(text)) {
        p->pos++;
        tr_node *v = tr_seq(p, TR_CTOR, ')');
        if (!v) { free(text); return NULL; }
        v->text = text;
        return v;
    }
    if (p->pos < p->n && p->s[p->pos] == '{' && tr_is_ident(text)) {
        p->pos++;
        return tr_fields(p, text);
    }
    tr_node *v = tr_new(TR_LEAF);
    v->text = text;
    return v;
}

static tr_node *tr_parse(const char *s) {
    tr_parser p = { s, strlen(s), 0, 0 };
    tr_node *v = tr_value(&p);
    if (v) {
        tr_skip(&p);
        if (p.pos == p.n) return v;
        tr_free(v);
    }
    v = tr_new(TR_LEAF);
    v->text = tr_dup_n(s, strlen(s));
    return v;
}

static int tr_eq(const tr_node *a, const tr_node *b) {
    if (a->kind != b->kind || a->n != b->n) return 0;
    if ((a->text || b->text) && (!a->text || !b->text || strcmp(a->text, b->text) != 0)) return 0;
    if (a->kind == TR_RECORD && strcmp(a->sep, b->sep) != 0) return 0;
    for (int i = 0; i < a->n; i++) {
        if (a->keys && strcmp(a->keys[i], b->keys[i]) != 0) return 0;
        if (!tr_eq(a->items[i], b->items[i])) return 0;
    }
    return 1;
}

static void tr_print_to(tr_buf *b, const tr_node *v) {
    switch (v->kind) {
    case TR_LEAF: case TR_STR: tr_add(b, v->text); return;
    case TR_LIST: case TR_TUPLE: case TR_CTOR:
        if (v->kind == TR_CTOR) { tr_add(b, v->text); tr_add(b, "("); }
        else tr_add(b, v->kind == TR_LIST ? "[" : "(");
        for (int i = 0; i < v->n; i++) {
            if (i > 0) tr_add(b, ", ");
            tr_print_to(b, v->items[i]);
        }
        tr_add(b, v->kind == TR_LIST ? "]" : ")");
        return;
    case TR_RECORD:
        if (v->text[0]) { tr_add(b, v->text); tr_add(b, " "); }
        tr_add(b, "{ ");
        for (int i = 0; i < v->n; i++) {
            if (i > 0) tr_add(b, ", ");
            tr_add(b, v->keys[i]); tr_add(b, v->sep);
            tr_print_to(b, v->items[i]);
        }
        tr_add(b, " }");
        return;
    }
}
static char *tr_print(const tr_node *v) { tr_buf b = {0}; tr_print_to(&b, v); return tr_take(&b); }

/* A path step: an index into a list / tuple / constructor, or a field. */
typedef struct { int is_field; int idx; const char *field; } tr_step;
typedef enum { TRK_WHOLE, TRK_CHARS, TRK_LENGTH } tr_dkind;
typedef struct {
    tr_step steps[64]; int nsteps;
    tr_dkind kind; int chars; int nl, nr;
} tr_diff;

/* test_report.ml's [first_diff]; [a] and [b] differ.  A path deeper than 64
   steps stops there and marks the whole part. */
static void tr_first_diff(const tr_node *a, const tr_node *b, tr_diff *d) {
    if (d->nsteps >= 64) { d->kind = TRK_WHOLE; return; }
    int same_shape =
        (a->kind == TR_LIST && b->kind == TR_LIST)
        || (a->kind == TR_TUPLE && b->kind == TR_TUPLE && a->n == b->n)
        || (a->kind == TR_CTOR && b->kind == TR_CTOR && a->n == b->n
            && strcmp(a->text, b->text) == 0);
    if (same_shape) {
        int m = a->n < b->n ? a->n : b->n;
        for (int i = 0; i < m; i++) {
            if (!tr_eq(a->items[i], b->items[i])) {
                d->steps[d->nsteps].is_field = 0;
                d->steps[d->nsteps].idx = i;
                d->steps[d->nsteps].field = NULL;
                d->nsteps++;
                tr_first_diff(a->items[i], b->items[i], d);
                return;
            }
        }
        /* Only a list can get here (equal-length tuples / constructors that
           differ have a differing item). */
        d->kind = TRK_LENGTH; d->nl = a->n; d->nr = b->n;
        return;
    }
    if (a->kind == TR_RECORD && b->kind == TR_RECORD && a->n == b->n
        && strcmp(a->text, b->text) == 0) {
        int keys_same = 1;
        for (int i = 0; i < a->n; i++)
            if (strcmp(a->keys[i], b->keys[i]) != 0) { keys_same = 0; break; }
        if (keys_same) {
            for (int i = 0; i < a->n; i++) {
                if (!tr_eq(a->items[i], b->items[i])) {
                    d->steps[d->nsteps].is_field = 1;
                    d->steps[d->nsteps].idx = i;
                    d->steps[d->nsteps].field = a->keys[i];
                    d->nsteps++;
                    tr_first_diff(a->items[i], b->items[i], d);
                    return;
                }
            }
            d->kind = TRK_WHOLE;  /* only the separators differ */
            return;
        }
    }
    if (a->kind == TR_STR && b->kind == TR_STR) {
        size_t la = strlen(a->text), lb = strlen(b->text);
        size_t n = la < lb ? la : lb, i = 0;
        while (i < n && a->text[i] == b->text[i]) i++;
        while (i > 0 && tr_cont(a->text[i])) i--;
        d->kind = TRK_CHARS; d->chars = (int)i;
        return;
    }
    d->kind = TRK_WHOLE;
}

static char *tr_path_text(const tr_diff *d, const tr_node *root) {
    tr_buf b = {0};
    const tr_node *v = root;
    for (int i = 0; i < d->nsteps; i++) {
        char tmp[32];
        if (d->steps[i].is_field) { tr_add(&b, "."); tr_add(&b, d->steps[i].field); }
        else if (v->kind == TR_LIST) { snprintf(tmp, sizeof tmp, "[%d]", d->steps[i].idx); tr_add(&b, tmp); }
        else break;  /* a constructor or tuple argument: the carets show the rest */
        v = v->items[d->steps[i].idx];
    }
    return tr_take(&b);
}

typedef struct {
    tr_buf b; int col; int mcol, mwidth; int elide;
    const tr_diff *d; int longer;
} tr_render;

static void tr_r_add(tr_render *r, const char *s) { tr_add(&r->b, s); r->col += tr_width(s); }
static void tr_r_add_n(tr_render *r, const char *s, size_t n) {
    char *t = tr_dup_n(s, n); tr_r_add(r, t); free(t);
}
static void tr_r_marked(tr_render *r, const char *s) {
    int c = r->col; tr_r_add(r, s);
    int w = tr_width(s);
    r->mcol = c; r->mwidth = w > 1 ? w : 1;
}
static void tr_r_print(tr_render *r, const tr_node *v) {
    char *s = tr_print(v); tr_r_add(r, s); free(s);
}

static void tr_r_str(tr_render *r, const char *s, int i) {
    int n = (int)strlen(s);
    if (!r->elide || tr_width(s) <= TR_ELIDE_OVER) {
        tr_r_add_n(r, s, (size_t)i);
        int j = i + 1;
        while (j < n && tr_cont(s[j])) j++;
        char *m = tr_dup_n(s + i, (size_t)(j - i)); tr_r_marked(r, m); free(m);
        tr_r_add_n(r, s + j, (size_t)(n - j));
        return;
    }
    int back = i, cols = 0;
    while (back > 1 && cols < 20) { back--; if (!tr_cont(s[back])) cols++; }
    int fwd = i, fcols = 0;
    while (fwd < n - 1 && fcols < 30) { fwd++; if (fwd < n && !tr_cont(s[fwd])) fcols++; }
    while (fwd < n && tr_cont(s[fwd])) fwd++;
    /* Only the closing quote left: show it rather than an ellipsis. */
    if (fwd >= n - 1) fwd = n;
    tr_r_add(r, back > 1 ? "\"" TR_ELLIPSIS : "\"");
    tr_r_add_n(r, s + back, (size_t)(i - back));
    int j = i + 1;
    while (j < n && tr_cont(s[j])) j++;
    if (j > n) j = n;
    char *m = tr_dup_n(s + i, (size_t)(j - i)); tr_r_marked(r, m); free(m);
    int stop = j > fwd ? j : fwd;
    tr_r_add_n(r, s + j, (size_t)(stop - j));
    if (stop < n) tr_r_add(r, TR_ELLIPSIS "\"");
}

static void tr_r_target(tr_render *r, const tr_node *v) {
    const tr_diff *d = r->d;
    if (d->kind == TRK_CHARS && v->kind == TR_STR) { tr_r_str(r, v->text, d->chars); return; }
    if (d->kind == TRK_LENGTH && v->kind == TR_LIST) {
        int common = d->nl < d->nr ? d->nl : d->nr;
        tr_r_add(r, "[");
        if (!r->longer) {
            if (r->elide && v->n > 0) tr_r_add(r, TR_ELLIPSIS);
            else for (int j = 0; j < v->n; j++) { if (j > 0) tr_r_add(r, ", "); tr_r_print(r, v->items[j]); }
            tr_r_marked(r, "]");
            return;
        }
        if (common > 0) {
            if (r->elide) tr_r_add(r, TR_ELLIPSIS ", ");
            else for (int j = 0; j < common && j < v->n; j++) { tr_r_print(r, v->items[j]); tr_r_add(r, ", "); }
        }
        tr_buf e = {0};
        if (r->elide) {
            if (v->n > common) {
                char *p = tr_print(v->items[common]);
                char *c = tr_clip(p, TR_ELIDE_OVER);
                tr_add(&e, c); free(c); free(p);
                if (v->n > common + 1) tr_add(&e, ", " TR_ELLIPSIS);
            }
        } else {
            for (int j = common; j < v->n; j++) {
                if (j > common) tr_add(&e, ", ");
                tr_print_to(&e, v->items[j]);
            }
        }
        char *et = tr_take(&e);
        tr_r_marked(r, et); free(et);
        tr_r_add(r, "]");
        return;
    }
    char *p = tr_print(v);
    if (r->elide) { char *c = tr_clip(p, TR_ELIDE_OVER); free(p); p = c; }
    tr_r_marked(r, p); free(p);
}

static void tr_r_go(tr_render *r, const tr_node *v, int step) {
    const tr_diff *d = r->d;
    if (step >= d->nsteps) { tr_r_target(r, v); return; }
    const tr_step *s = &d->steps[step];
    int i = s->idx;
    if (i < 0 || i >= v->n) { tr_r_target(r, v); return; }
    if (v->kind == TR_RECORD && s->is_field) {
        if (v->text[0]) { tr_r_add(r, v->text); tr_r_add(r, " "); }
        tr_r_add(r, "{ ");
        if (r->elide) {
            if (i > 0) tr_r_add(r, TR_ELLIPSIS ", ");
            tr_r_add(r, v->keys[i]); tr_r_add(r, v->sep);
            tr_r_go(r, v->items[i], step + 1);
            if (i < v->n - 1) tr_r_add(r, ", " TR_ELLIPSIS);
        } else {
            for (int j = 0; j < v->n; j++) {
                if (j > 0) tr_r_add(r, ", ");
                tr_r_add(r, v->keys[j]); tr_r_add(r, v->sep);
                if (j == i) tr_r_go(r, v->items[j], step + 1);
                else tr_r_print(r, v->items[j]);
            }
        }
        tr_r_add(r, " }");
        return;
    }
    if (!s->is_field && (v->kind == TR_LIST || v->kind == TR_TUPLE || v->kind == TR_CTOR)) {
        if (v->kind == TR_CTOR) { tr_r_add(r, v->text); tr_r_add(r, "("); }
        else tr_r_add(r, v->kind == TR_LIST ? "[" : "(");
        if (r->elide) {
            if (i > 0) tr_r_add(r, TR_ELLIPSIS ", ");
            tr_r_go(r, v->items[i], step + 1);
            if (i < v->n - 1) tr_r_add(r, ", " TR_ELLIPSIS);
        } else {
            for (int j = 0; j < v->n; j++) {
                if (j > 0) tr_r_add(r, ", ");
                if (j == i) tr_r_go(r, v->items[j], step + 1);
                else tr_r_print(r, v->items[j]);
            }
        }
        tr_r_add(r, v->kind == TR_LIST ? "]" : ")");
        return;
    }
    tr_r_target(r, v);
}

static void tr_line(tr_buf *b, const char *s) { tr_add(b, s); tr_add(b, "\n"); }

static void tr_label(tr_buf *b, const char *side, const char *src, const char *printed) {
    /* squash: drop spaces, compare */
    tr_buf x = {0}, y = {0};
    for (const char *p = src; *p; p++) if (*p != ' ') tr_add_n(&x, p, 1);
    for (const char *p = printed; *p; p++) if (*p != ' ') tr_add_n(&y, p, 1);
    char *xs = tr_take(&x), *ys = tr_take(&y);
    tr_add(b, "    ");
    tr_add(b, side);
    if (src[0] && strcmp(xs, ys) != 0) { tr_add(b, " `"); tr_add(b, src); tr_add(b, "`"); }
    tr_add(b, "\n");
    free(xs); free(ys);
}

static void tr_value_line(tr_buf *b, const char *v, int max) {
    char *c = tr_clip(v, max);
    tr_add(b, "        "); tr_add(b, c); tr_add(b, "\n");
    free(c);
}

/* test_report.ml's [compare_body]. */
static char *tr_compare_body(const char *op, const char *lsrc, const char *rsrc,
                             const char *l, const char *r) {
    tr_buf b = {0};
    if (strcmp(op, "!=") == 0) {
        tr_line(&b, "    Both sides are:");
        tr_value_line(&b, l, 200);
    } else if (strcmp(op, "==") == 0 && strcmp(l, r) != 0) {
        tr_node *lt = tr_parse(l), *rt = tr_parse(r);
        if (tr_eq(lt, rt)) {
            tr_label(&b, "left", lsrc, l);  tr_value_line(&b, l, 200);
            tr_label(&b, "right", rsrc, r); tr_value_line(&b, r, 200);
        } else {
            tr_diff d; memset(&d, 0, sizeof d);
            tr_first_diff(lt, rt, &d);
            int elide = tr_width(l) > TR_ELIDE_OVER || tr_width(r) > TR_ELIDE_OVER;
            int nl = d.kind == TRK_LENGTH ? d.nl : 0, nr = d.kind == TRK_LENGTH ? d.nr : 0;
            for (int side = 0; side < 2; side++) {
                tr_render rr; memset(&rr, 0, sizeof rr);
                rr.elide = elide; rr.d = &d;
                rr.longer = side == 0 ? nl > nr : nr > nl;
                rr.mwidth = 1;
                tr_r_go(&rr, side == 0 ? lt : rt, 0);
                char *text = tr_take(&rr.b);
                tr_label(&b, side == 0 ? "left" : "right", side == 0 ? lsrc : rsrc,
                         side == 0 ? l : r);
                tr_add(&b, "        "); tr_add(&b, text); tr_add(&b, "\n");
                tr_add(&b, "        ");
                for (int k = 0; k < rr.mcol; k++) tr_add(&b, " ");
                for (int k = 0; k < rr.mwidth; k++) tr_add(&b, "^");
                tr_add(&b, "\n");
                free(text);
            }
            char *where = tr_path_text(&d, lt);
            char tmp[512];
            if (d.kind == TRK_LENGTH) {
                tr_buf what = {0};
                if (!where[0]) tr_add(&what, "The left list");
                else { tr_add(&what, "`"); tr_add(&what, where); tr_add(&what, "` on the left"); }
                char *w = tr_take(&what);
                tr_line(&b, "");
                tr_add(&b, "    "); tr_add(&b, w);
                snprintf(tmp, sizeof tmp, " has %d element%s; on the right it has %d.",
                         d.nl, d.nl == 1 ? "" : "s", d.nr);
                tr_line(&b, tmp);
                free(w);
            } else if (where[0]) {
                tr_line(&b, "");
                tr_add(&b, "    They first differ at `"); tr_add(&b, where); tr_line(&b, "`.");
            }
            free(where);
        }
        tr_free(lt); tr_free(rt);
    } else {
        tr_label(&b, "left", lsrc, l);  tr_value_line(&b, l, 200);
        tr_label(&b, "right", rsrc, r); tr_value_line(&b, r, 200);
        if (strcmp(op, "==") == 0) {
            tr_line(&b, "");
            tr_line(&b, "    They print the same, so they differ in something printing");
            tr_line(&b, "    does not show: a custom `Eq` impl, or a Float NaN.");
        }
    }
    if (b.len > 0 && b.p[b.len - 1] == '\n') b.p[--b.len] = '\0';
    return tr_take(&b);
}

/* Split [s] at the \x1f separators into at most [max] NUL-terminated copies. */
static int tr_split(const char *s, size_t n, char **out, int max) {
    int k = 0;
    size_t start = 0;
    for (size_t i = 0; i <= n && k < max; i++) {
        if (i == n || s[i] == '\x1f') {
            out[k++] = tr_dup_n(s + start, i - start);
            start = i + 1;
        }
    }
    return k;
}

void march_assert_fail(void *meta, void *left, void *right) {
    march_string *ms = (march_string *)meta;
    char *parts[5] = { NULL, NULL, NULL, NULL, NULL };
    int k = tr_split(ms->data, (size_t)ms->len, parts, 5);
    for (int i = k; i < 5; i++) parts[i] = tr_dup_n("", 0);
    const char *header = parts[0], *op = parts[1], *lsrc = parts[2],
               *rsrc = parts[3], *flags = parts[4];
    tr_buf b = {0};
    tr_add(&b, header);
    if (op[0]) {
        march_string *ls = (march_string *)left, *rs = (march_string *)right;
        char *l = (flags[0] == 'q') ? tr_quote(ls->data, (size_t)ls->len)
                                    : tr_dup_n(ls->data, (size_t)ls->len);
        char *r = (flags[0] && flags[1] == 'q') ? tr_quote(rs->data, (size_t)rs->len)
                                                : tr_dup_n(rs->data, (size_t)rs->len);
        char *body = tr_compare_body(op, lsrc, rsrc, l, r);
        tr_add(&b, "\n\n");
        tr_add(&b, body);
        free(body); free(l); free(r);
    }
    for (int i = 0; i < 5; i++) free(parts[i]);
    char *msg = tr_take(&b);
    void *s = march_string_lit(msg, (int64_t)strlen(msg));
    free(msg);
    march_panic_owned(s);
}

/* ── __try_call (C: march_try_call) ─────────────────────────────────────── */
/*
 * __try_call : (Bool -> Bool) -> Result(Bool, String)
 *
 * The C symbol is march_try_call, reached through an explicit row in
 * lib/tir/llvm_builtins.ml.  Until 2026-09-26 it was the unprefixed C
 * function `__try_call`, which linked only through mangle_extern's identity
 * fallthrough with a declare synthesized from the call site's types
 * (specs/progress/2026-09-26-same-named-builtin-abi-audit.md).
 *
 * Invokes the compiled March closure [thunk] with a dummy Bool argument and
 * returns Ok(result) on success or Err(msg) if the call panics (march_panic,
 * a failing assert, division by zero, match failure, etc.).
 *
 * The thunk returns a Bool in the closure ABI's uniform representation:
 * an apply function returns `ptr`, and a Bool comes back already tagged
 * ((b << 1) | 1, so false = 1 and true = 3).  It is stored in the Ok field
 * verbatim, exactly as __try_call_val stores its value.
 *
 * The closure is a "fn _ -> body" workaround for (Unit -> a): the argument
 * is ignored by the lambda body, so we pass 1 (true).
 *
 * Used by Check.try_prop in stdlib/check.march so the property runner can
 * shrink a failing input instead of aborting the whole binary on the first
 * panic.  Supports nesting by save/restoring the global longjmp state used
 * by the test harness.
 *
 * Closure layout (see march_thunk_trampoline):
 *   offset  0: int64_t  rc         — reference count
 *   offset  8: int32_t  tag        — 0 for closures
 *   offset 12: int32_t  pad
 *   offset 16: void    *apply_fn   — int64_t apply(void *clo, int64_t arg)
 *   offset 24+: captured environment fields
 *
 * Result(a, String) layout (24 bytes):
 *   offset  0..15: march_hdr         — tag=0 → Ok, tag=1 → Err
 *   offset 16..23: value field       — (intptr_t)a for Ok, march_string* for Err
 *
 * RC contract: consumes one reference to [thunk] (march_decrc after use).
 * Matches Perceus's ownership-transfer convention for last-use args.  If
 * the apply panics we still decref the thunk via the cleanup path.
 */
void *march_try_call(void *thunk) {
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    typedef int64_t (*apply_fn_t)(void *, int64_t);
    apply_fn_t apply = *(apply_fn_t *)((char *)thunk + 16);

    /* A catcher of its own on this thread's chain, so nesting works (a
       property runner inside another property) and concurrent catchers on
       other threads never meet (see "Catching a panic"). */
    march_catch k;
    catch_push(&k, 1);   /* the Err is the handling: not a crash */

    int64_t ok_result = 0;
    int     panicked  = 0;

    if (_setjmp(k.jb) == 0) {
        ok_result = apply(thunk, 1);   /* 1 = dummy Bool argument */
    } else {
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        panicked = 1;
    }
    catch_pop(&k);

    /* "panic: <msg>" for panic(msg), as the interpreter reports it (until
     * 2026-09-28 the compiled Err carried the bare message). */
    void *err_str = NULL;
    if (panicked) err_str = march_caught_panic_message(&k, "property panicked");

    /* No march_decrc(thunk) here. Like the task_spawn trampoline (see its
     * comment), a CAPTURING thunk's own apply function now releases its one
     * reference to $clo internally — and it does so as the FIRST thing the
     * function does, immediately after extracting its captures and before
     * any of the actual body runs (lib/tir/perceus.ml's
     * insert_apply_fn_clo_drop splices right after the fv-extraction
     * prefix). That means the drop has already fired by the time apply()
     * either returns normally OR longjmps out via a panic — both paths are
     * covered by the same unconditional removal, no panicked/!panicked
     * split needed. Decrementing again here double-consumed that reference;
     * confirmed flaky (heap-layout-dependent) with a single-capture thunk:
     * "RC underflow" on 6/30 runs before this fix, 0/30 after. A
     * CAPTURE-FREE thunk's apply function does not drop $clo at all (see
     * the fv-extraction guard in insert_apply_fn_clo_drop), so removing
     * this decrc is inert for that case exactly as for task_spawn. */

    /* Build Result(a, String): 16-byte header + 8-byte field. */
    char      *result = (char *)march_alloc(24);
    march_hdr *hdr    = (march_hdr *)result;
    void     **field  = (void **)(result + 16);
    if (!panicked) {
        hdr->tag = 0;                              /* Ok */
        /* The Ok field is a polymorphic ADT slot holding the uniform
           low-bit tag representation ((n << 1) | 1).  The apply function
           already returns the Bool in that form (closures return `ptr`), so
           it is stored verbatim.  Tagging it a second time (as this did
           until 2026-11-05) turned `false` (1) into 3, which reads back as
           `true`: every compiled property that returned `false` without
           panicking passed. */
        *field   = (void *)ok_result;
    } else {
        hdr->tag = 1;                              /* Err */
        *field   = err_str;
    }
    return result;
}

/* ── march_call_catching: a runtime call site's own panic catcher ──────────
 *
 * Runs fn(clo, arg) under a catcher, as __try_call_val runs a thunk.  Returns
 * fn's result, or NULL if it panicked, with *msg set to the panic message (a
 * String the caller owns; NULL when it returned).  The catch is the handling:
 * the panic is not reported as a crash and the process goes on.
 *
 * For the HTTP servers (march_http_call_pipeline): a handler that panics gets
 * a 500 and its connection closed, instead of the panic exiting the process
 * and dropping every other connection with it.
 *
 * What a panic leaves behind is what __try_call_val leaves: whatever the
 * callee had allocated and not yet released leaks (the panic skips the drops
 * that would have released it).  fn consumes clo's reference as usual, at its
 * entry, so neither path releases it here.  A stack overflow is a signal, not
 * a panic, and is not caught. */
void *march_call_catching(void *(*fn)(void *, void *), void *clo, void *arg,
                          void **msg) {
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    march_catch k;
    catch_push(&k, 1);
    void *result = NULL;
    int panicked = 0;
    if (_setjmp(k.jb) == 0) {
        result = fn(clo, arg);
    } else {
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        panicked = 1;
    }
    catch_pop(&k);
    *msg = panicked ? march_caught_panic_message(&k, "panicked") : NULL;
    return panicked ? NULL : result;
}

/* Strong counterpart to dispatch-only harnesses' weak cleanup hook. */
void march_frame_drop_closure(void *closure) { march_clo_release(closure); }

/* ── REPL/JIT: run one fragment entry with its panic caught ─────────────
 *
 * The native REPL (lib/jit/repl_jit.ml) calls each compiled input's entry
 * point directly.  A panic there used to reach march_panic's unhandled path,
 * which prints the report and exit(1)s: the whole session ended, where the
 * interpreter REPL prints "runtime error: panic: ..." and reads the next
 * input.  These run the entry under the same longjmp channel march_try_call
 * uses (saved and restored, so they nest), and answer 1 if it panicked.
 *
 * Three entry ABIs, one per runner: a word (i64 / ptr) result, a double
 * result, no result.  The result word (a double's bits) is read back with
 * march_repl_guard_result, the "panic: <msg>" string with
 * march_repl_guard_message (a fresh march_string the caller owns).
 * Whatever the fragment allocated before it panicked is not released, as
 * with any caught panic.  The authority in force is put back
 * (march_cap_unwind), as at every catch site. */
static int64_t march_repl_guard_word = 0;
static void   *march_repl_guard_msg  = NULL;

static int64_t march_repl_guarded(void *fptr, int kind) {
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    march_catch k;
    catch_push(&k, 1);   /* the REPL's message is the handling */

    volatile int panicked = 0;
    march_repl_guard_word = 0;
    if (_setjmp(k.jb) == 0) {
        if (kind == 1) {
            double d = ((double (*)(void))fptr)();
            int64_t bits;
            memcpy(&bits, &d, sizeof bits);
            march_repl_guard_word = bits;
        } else if (kind == 2) {
            ((void (*)(void))fptr)();
        } else {
            march_repl_guard_word = ((int64_t (*)(void))fptr)();
        }
    } else {
        march_frame_unwind(frame_mark);
        /* The next input must not run under the needs of a function the
         * panic was raised in (every other catcher does the same). */
        march_cap_unwind(auth_mark);
        panicked = 1;
    }
    catch_pop(&k);
    if (panicked) {
        if (march_repl_guard_msg) march_decrc(march_repl_guard_msg);
        march_repl_guard_msg = march_caught_panic_message(&k, "panic");
    }
    return panicked;
}

int64_t march_repl_guarded_word(void *fptr)  { return march_repl_guarded(fptr, 0); }
int64_t march_repl_guarded_float(void *fptr) { return march_repl_guarded(fptr, 1); }
int64_t march_repl_guarded_void(void *fptr)  { return march_repl_guarded(fptr, 2); }
int64_t march_repl_guard_result(void) { return march_repl_guard_word; }
void *march_repl_guard_message(void) {
    void *m = march_repl_guard_msg;
    march_repl_guard_msg = NULL;
    return m;
}

/* ── __try_call_val (C: march_try_call_val) ─────────────────────────────── */
/*
 * __try_call_val : (Bool -> a) -> Result(a, String)
 * C symbol march_try_call_val; unprefixed `__try_call_val` until 2026-09-26.
 *
 * Value-carrying sibling of __try_call.  The thunk's March return type is the
 * type variable `a`, so the compiled thunk returns its result in the *uniform*
 * representation (heap pointers raw, immediates low-bit-tagged).  We therefore
 * store ok_result into the Ok field VERBATIM — no `<<1 | 1` retag — exactly as
 * the Err path below stores the heap march_string raw.  This lets a heap result
 * (e.g. a nested Result(v, String)) round-trip without the pointer corruption
 * that the Bool-only __try_call guards against.
 *
 * Ownership: the thunk transfers ownership of its result to us (Perceus return
 * convention); storing it raw into the Ok field forwards that ownership to the
 * returned Result, which the caller then owns.  No extra incrc/decrc is needed.
 * On the panic path the thunk did not return, so there is no value to manage
 * (any heap captured before the panic may leak — acceptable, as for __try_call).
 *
 * RC contract, closure layout, and Result layout are identical to __try_call.
 */
void *march_try_call_val(void *thunk) {
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    typedef int64_t (*apply_fn_t)(void *, int64_t);
    apply_fn_t apply = *(apply_fn_t *)((char *)thunk + 16);

    march_catch k;
    catch_push(&k, 1);   /* the Err is the handling: not a crash */

    int64_t ok_result = 0;
    int     panicked  = 0;

    if (_setjmp(k.jb) == 0) {
        ok_result = apply(thunk, 1);   /* 1 = dummy Bool argument */
    } else {
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        panicked = 1;
    }
    catch_pop(&k);

    void *err_str = NULL;
    if (panicked) err_str = march_caught_panic_message(&k, "call panicked");

    /* No march_decrc(thunk) — see the identical comment in __try_call above. */

    char      *result = (char *)march_alloc(24);
    march_hdr *hdr    = (march_hdr *)result;
    void     **field  = (void **)(result + 16);
    if (!panicked) {
        hdr->tag = 0;                              /* Ok */
        /* Uniform-repr value stored verbatim — see header comment. */
        *field   = (void *)ok_result;
    } else {
        hdr->tag = 1;                              /* Err */
        *field   = err_str;
    }
    return result;
}

/* ── march_try_finally ───────────────────────────────────────────────────── */
/*
 * try_finally : (() -> a) -> (() -> b) -> a   (typecheck_builtins.ml)
 *
 * Runs action(), then cleanup(), and returns action's result.  If action
 * panics, cleanup STILL runs, and the panic is then re-raised (so it
 * reaches whatever handler is outermost — test harness, supervised actor,
 * or the default print-and-exit).  A panic raised by cleanup itself is
 * swallowed, matching the interpreter builtin (lib/eval/eval.ml's
 * "try_finally": `try ignore (cleanup ()) with _ -> ()`).
 *
 * This is the primitive behind stdlib resource wrappers (File.with_lines /
 * File.with_chunks close their fd here; Logger pops its context stack), so
 * the panic path is the whole point: without it a panicking callback leaks
 * the resource.
 *
 * Panic capture is a march_catch, exactly like __try_call / __try_call_val
 * above (see "Catching a panic"); see their header comments for the closure layout and for why there is NO
 * march_decrc of either closure here (a capturing closure's apply function
 * releases its own $clo reference as its first action, on both the
 * normal-return and the longjmp path).
 *
 * The March return type is the type variable `a`, so like __try_call_val
 * the action's result is returned in the *uniform* representation, verbatim
 * (heap pointers raw, immediates low-bit-tagged) — the compiled call site
 * declares `ptr @march_try_finally` and the consumer coerces.  Ownership of
 * the result transfers straight through (Perceus return convention).
 * cleanup's result is discarded WITHOUT a decrc: for a Unit-returning
 * cleanup (the overwhelmingly common case) the apply's return slot is not
 * a meaningful uniform value, so blindly decrc'ing it could corrupt a
 * stranger's heap object.  A heap-returning cleanup therefore leaks one
 * reference — same accepted trade-off as __try_call's panic path.
 */
void *march_try_finally(void *action, void *cleanup) {
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    typedef int64_t (*apply_fn_t)(void *, int64_t);
    apply_fn_t apply_action  = *(apply_fn_t *)((char *)action + 16);
    apply_fn_t apply_cleanup = *(apply_fn_t *)((char *)cleanup + 16);

    /* Not marked handled: the panic is re-raised after cleanup, and is
       reported (or not) where it was raised. */
    march_catch k;
    catch_push(&k, 0);

    int64_t result   = 0;
    int     panicked = 0;

    if (_setjmp(k.jb) == 0) {
        result = apply_action(action, 1);   /* 1 = dummy Bool argument */
    } else {
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        panicked = 1;
    }
    catch_pop(&k);

    /* The bare message; the prefix goes back in place for the re-raise
       below, so an outer __try_call reports it as it would have. */
    void *err_str = NULL;
    const char *err_prefix = k.prefix;
    if (panicked) {
        k.prefix = NULL;
        err_str = march_caught_panic_message(&k, "panic");
    }

    /* Run cleanup under its own guard: its panic must neither mask action's
       panic nor escape a successful action.  Marked handled: a panic in
       cleanup is swallowed, not a crash. */
    march_catch kc;
    catch_push(&kc, 1);
    if (_setjmp(kc.jb) == 0) {
        (void)apply_cleanup(cleanup, 1);
    }
    catch_pop(&kc);
    if (kc.msg) march_decrc(kc.msg);   /* cleanup panicked — swallowed */
    march_frame_unwind(frame_mark);
    march_cap_unwind(auth_mark);

    /* Both catchers are popped BEFORE re-raising, so the re-raise lands in
       the caller's catcher, not back in our own (stale) setjmp. */

    if (panicked) {
        /* The same panic, already reported to any crash observer at the
         * point it was raised (with its context and stack still there). */
        march_panic_reraise = 1;
        PANIC_PREFIX_SET(err_prefix);
        march_panic_owned(err_str);   /* does not return; a fresh copy */
    }
    return (void *)result;
}

/* ── Actor runtime — green thread based ──────────────────────────────────── */
/*
 * Design overview
 * ───────────────
 * Each actor runs as a green thread (march_proc) on the cooperative scheduler
 * in march_scheduler.c.  The green thread loop (actor_green_thread) calls
 * march_sched_recv_user() to block until a user message arrives, dispatches it
 * via the actor's $dispatch closure, then calls march_sched_tick() for
 * cooperative preemption. Runtime control values remain queued for explicit
 * language-level receive().
 *
 * Actor struct layout (as int64_t[]):
 *   [0] rc         (reference count)
 *   [1] tag+pad
 *   [2] dispatch   ($dispatch field — closure struct ptr, see llvm_emit.ml)
 *   [3] alive      ($alive field   — 1 = alive, 0 = dead)
 *   [4+] state fields (alphabetical order)
 *
 * This word order is not incidental: it is guaranteed by lower_actor's
 * $d_dispatch/$e_alive/$f_state field-name sort-prefix contract — the
 * TIR-side struct fields are named so that an alphabetical sort ($d < $e
 * < $f < any user field name) reproduces exactly this word order. See
 * lib/tir/tir_names.ml (actor_dispatch_field/actor_alive_field/
 * actor_state_field) for the producer contract these hardcoded a[2]/a[3]/
 * a[4] reads on the C side mirror; changing that sort prefix without
 * updating these indices (or vice versa) desyncs the two sides silently.
 *
 * RC / FBIP contract
 * ──────────────────
 * march_send does NOT call march_incrc on the message.  Perceus at the call
 * site either transfers ownership (no extra incrc) or has already incremented
 * (if msg is used after the send).  Either way we receive exactly one
 * reference.  The dispatch function's own Perceus instrumentation decrements
 * after unpacking.
 *
 * Scheduling
 * ──────────
 * march_send delegates to march_sched_send which enqueues the message into
 * the green thread's mailbox and wakes the thread if it was blocked on recv.
 * march_run_scheduler delegates to march_sched_run which runs all green
 * threads until they complete.  A re-entrancy guard (g_in_scheduler) prevents
 * nested scheduler invocations.
 */

#define MARCH_SCHED_BUCKETS  256  /* Power-of-2 hash table size              */

/* Cleanup node: stores a (value, drop_fn closure) pair for register_resource. */
typedef struct march_cleanup_node {
    void                      *cleanup_fn;  /* March closure: Unit -> Unit */
    struct march_cleanup_node *next;
} march_cleanup_node;

/* Monitor node: one (watcher, ref) entry registered on a target actor. */
typedef struct march_monitor_node {
    void                       *watcher;   /* watcher actor ptr: an OWNED reference
                                            * (march_monitor's caller hands it over),
                                            * released wherever the node is freed */
    int64_t                     mon_ref;   /* monitor reference ID */
    struct march_monitor_node  *next;
} march_monitor_node;

/* One entry per child declared in a `supervise do ... end` block. Set once
 * at initial spawn time (march_actor_register_child) and read by every
 * restart (compiled actor supervision, Task 4/5). */
typedef struct {
    /* <ActorName>_spawn, referenced as a first-class value from
     * lower_actor.ml — the compiler ALWAYS represents a bare top-level
     * function reference this way (a heap-allocated March closure cell
     * whose offset-16 word holds a $clo_wrap function pointer; see how
     * $d_dispatch is stored/consumed for actors, and how do_actor_death's
     * cleanup callbacks are invoked), never a raw C function pointer.
     * march_respawn_child unwraps it the same way. Called fresh on every
     * restart.  For a child declared with `init` arguments (`Worker w(e)`,
     * D24) the compiler passes a CAPTURING closure instead of the static
     * reference: its environment holds the evaluated arguments, so every
     * restart re-supplies the values the first spawn got.  Ownership of the
     * cell transfers to this slot at registration (see
     * march_actor_register_child); nothing here ever frees it. */
    void *spawn_clo;
    int64_t word_idx;         /* position among this supervisor's alphabetically-sorted
                                  state fields, possibly tagged with
                                  MARCH_SUP_SLOT_IN_STATE; this child's Int-encoded
                                  pid lives at *sup_child_slot(supervisor, word_idx) */
    /* This slot's current child, as a pid index: the RUNTIME's copy, and the
     * one every C reader uses (restarts, the batch strategies' sweeps, a
     * stop's teardown).  Set at registration and by each respawn, with
     * __atomic stores, before the replacement is activated.  The state word
     * at sup_child_slot is only the March-visible mirror of it: the
     * supervisor's own compiled handlers load and write back that word, so
     * the runtime may write it only while the supervisor is between messages
     * (sup_slot_publish).  See
     * specs/progress/2026-10-12-supervisor-child-slot-race.md. */
    int64_t cur_pid;
    /* Task 16: exponential restart backoff. Zeroed at registration
     * (march_actor_register_child — sup_children grows via realloc, which
     * does NOT zero new memory, so these two fields are set explicitly
     * there). Both are only ever touched from march_supervisor_notify,
     * which Task 16 serializes with g_supervise_mu — see that function's
     * comment for the concurrent-crash race this closes. */
    /* Restart policy for this child: 0 permanent, 1 transient, 2 temporary.
     * Set once at registration and never mutated, so unlike the two backoff
     * fields below it needs no g_supervise_mu protection to read. Like them,
     * it MUST be assigned explicitly at registration — sup_children grows via
     * realloc, which does not zero the new memory. */
    int32_t restart_type;
    /* How long march_actor_stop waits for this child to drain when the tree
     * is stopped: -1 infinity, 0 brutal (kill at once), otherwise a
     * millisecond budget after which the child is killed outright. Set once at
     * registration, alongside restart_type and for the same realloc reason. */
    int64_t shutdown_ms;
    int32_t crash_streak;     /* consecutive crashes without surviving a full
                                  supervisor_window_secs window */
    int64_t last_crash_ms;    /* march_now_ms() at the most recent crash; 0
                                  means "never crashed yet" */
    /* What a dead incarnation of this slot hands to its replacement: the
     * names it had registered and its spawn-site capability.  Stashed when
     * the child dies on the way to a restart (stash_child_for_restart), and
     * taken by march_respawn_child.  They live on the restart's slot, not on
     * the dead child's meta, because that meta is freed once its death is
     * processed, and a delayed restart runs up to the backoff cap later.
     * Guarded by g_supervise_mu; zeroed explicitly at registration (realloc). */
    char  **pending_names;
    int     pending_name_count;
    /* ocap phase 4: the run-time authority of this slot's FIRST spawn (the
     * child's meta->auth at registration), an owned reference released with
     * the supervisor's meta (meta_free).  Every restart of the slot runs its
     * spawn thunk, and so the replacement, under it (design §7: a restart
     * restores the authority of the child's first spawn), never under
     * whatever happens to be in force where the restart runs: a crash
     * longjmp leaves the dying handler's innermost frame in its proc's slot,
     * a kill runs the restart on the killer's thread, and a delayed restart
     * on a timer.  NULL is the launch authority. */
    void   *first_auth;
} march_sup_child;

/* A supervisor compiled with --hot-reload keeps its state in a separate
 * record whose pointer sits in the actor's first state word (a[4]), not
 * inline, so its supervised fields are words of THAT record.  The compiler
 * (lower_actor.ml, mk_reg_child_calls) flags such a slot by OR-ing this bit
 * into the word_idx it passes to march_actor_register_child. */
#define MARCH_SUP_SLOT_IN_STATE ((int64_t)1 << 32)

static inline int64_t *sup_child_slot(void *supervisor, int64_t word_idx) {
    if (word_idx & MARCH_SUP_SLOT_IN_STATE) {
        int64_t *state = ((int64_t **)supervisor)[4];
        return &state[2 + (word_idx & ~MARCH_SUP_SLOT_IN_STATE)];
    }
    return &((int64_t *)supervisor)[4 + word_idx];
}

/* march_actor_meta.drain_deadline_ms while a stop is claimed but not yet
 * armed. Distinct from every real deadline (which is a march_now_ms() value,
 * or -1 for `shutdown infinity`) so the receiving loop can tell "a stop is in
 * progress, keep working" from "your deadline has passed, stop now". */
#define MARCH_DRAIN_NOT_ARMED INT64_MIN

/* What a pid still names after its actor is dead: the TOMBSTONE, ~56 B,
 * allocated with the meta and never freed (specs/progress/2026-09-23-proc-
 * struct-reclamation-metas.md, "Chosen mechanism" step 3).  A dead pid is an Int that can
 * be asked for its terminal reason, printed, or checked as a capability at
 * any later time, so this part outlives the meta.  Reached by pid index
 * through g_pid_chunks (dense, grow-only) and, for a dead actor, by record
 * address through g_tomb (a cold table only lookup misses consult).
 *
 * [addr] is a KEY only and is never dereferenced: the record it names may be
 * freed and its memory reused.  That is what closes the `m->actor`
 * use-after-free sites the survey found (a meta found by pid index handing
 * out a pointer to a freed record). */
struct march_actor_meta;
typedef struct march_pid_entry {
    void                              *addr;
    /* The meta while it is linked in g_actor_tbl (from its creation, which
     * for a supervisor is before its own spawn: the supervise glue links its
     * children to it first); NULL from the death claim on.  Written under
     * g_tbl_mu (release), read lock-free (acquire) inside a critical section. */
    _Atomic(struct march_actor_meta *) live;
    /* -1 until march_spawn_common assigns it; read through pe_pid(). */
    _Atomic int64_t                    pid_index;
    /* Capability epoch: incremented across a supervised respawn (the
     * replacement's entry starts at the dead incarnation's + 1). */
    _Atomic int64_t                    epoch;
    /* Claimed once, under g_tbl_mu, by do_actor_death; the reason and message
     * are written before the release store of terminal_set, so a reader that
     * acquire-loads it set sees them. */
    _Atomic int                        terminal_set;
    march_death_reason                 terminal_reason;
    char                              *terminal_message; /* Crash bytes + NUL */
    size_t                             terminal_message_len;
} march_pid_entry;

/* Per-actor scheduler metadata.  Stored in a side table keyed by actor
 * pointer so the actor object layout (and codegen) are unaffected.
 *
 * LIFETIME (specs/progress/2026-09-23-proc-struct-reclamation-metas.md, metas PR).
 * A meta is reclaimed, and it is counted:
 *   - g_actor_tbl holds one reference while the meta is linked.  The death
 *     claim (do_actor_death, under g_tbl_mu) unlinks it, and the claimant
 *     inherits that reference and drops it when the death is processed.
 *   - The actor's green thread holds one from activation to its last access.
 *   - A cold holder that must keep the meta across a context switch or a
 *     wait (supervision, stop, hot-reload markers) pins one with meta_tryget
 *     inside a critical section, and drops it with meta_put.
 * The last meta_put retires it to march_reclaim, which frees it after its
 * grace period.  So THE RULE for every other reader:
 *
 *   A meta found by lookup (find_meta, march_pid_entry.live) is valid ONLY
 *   inside the reader's critical section (march_reclaim_enter/exit), never
 *   across a context switch, unless the reader pinned it.
 *
 * And its [actor] may be dereferenced only by a caller that holds its own
 * counted reference to that record, or under g_tbl_mu while the meta is
 * linked (then the live actor's own reference is still held: it is dropped
 * only after the death claim).  Nothing a dead pid still needs lives here;
 * that is the march_pid_entry above. */
typedef struct march_actor_meta {
    void                      *actor;
    /* Green thread running this actor's loop.  Published by
     * activate_actor_green_thread (compare-exchange from NULL) and set to
     * MARCH_GT_EXITED by that thread itself before its proc can die, never
     * back to NULL, so a late activation store cannot republish a dead proc.
     * Read through meta_gt(), which maps MARCH_GT_EXITED to NULL.  A proc
     * loaded from here is valid ONLY inside the reader's critical section,
     * never across a context switch: the proc is freed after its grace
     * period (march_proc's LIFETIME comment). */
    _Atomic(march_proc *)      green_thread;
    /* Hash-table chain (by actor ptr).  _Atomic: an unlink rewrites a
     * predecessor's link while lock-free readers walk it. */
    _Atomic(struct march_actor_meta *) tbl_next;
    /* References (see LIFETIME above); the last meta_put retires the meta. */
    _Atomic int64_t              refs;
    /* 1 while linked in g_actor_tbl.  Read and written under g_tbl_mu. */
    int                          linked;
    /* This incarnation's tombstone, allocated with the meta (meta_new_locked;
     * compiled code creates the meta before the spawn, to set
     * dispatch_name_id and call_tags), given its pid index by
     * march_spawn_common.  Never NULL, never freed. */
    march_pid_entry             *pe;
    /* Graceful shutdown (march_actor_stop). [draining] is set by whichever
     * thread called stop; the actor's own green thread reads it at the top of
     * every receive iteration and exits once the mailbox is empty or the
     * deadline has passed. Both are _Atomic because writer and reader are
     * always different threads; the deadline is published BEFORE draining so
     * an acquire-load of draining implies a visible deadline. A negative
     * deadline means `shutdown infinity`: drain to empty however long it
     * takes. See specs/todos/2026-08-12-graceful-shutdown-and-drain.md. */
    _Atomic int                  draining;
    /* MARCH_DRAIN_NOT_ARMED until march_actor_stop has finished tearing down
     * this actor's children and computed its own deadline. The receive loop
     * must NOT exit while it reads that value — see the gate there. */
    _Atomic int64_t              drain_deadline_ms;
    march_cleanup_node         *cleanup_head; /* Cleanup callbacks (most recent first) */
    march_monitor_node         *monitor_head; /* Monitors watching this actor   */
    /* Supervision metadata (set by march_register_supervisor): */
    int                         supervisor_strategy;    /* 0=one_for_one, 1=one_for_all, 2=rest_for_one */
    int64_t                     supervisor_max_restarts;
    int64_t                     supervisor_window_secs;
    /* Restart-backoff curve, from the supervise block's optional
     * `backoff base N cap N jitter N%` clause. Defaulted by the parser to
     * 25 / 5000 / 25 — the constants march_supervisor_notify used to spell
     * inline — so an absent clause reproduces the previous delays exactly.
     * Written once at registration, read only by march_supervisor_notify. */
    int64_t                     backoff_base_ms;
    int64_t                     backoff_cap_ms;
    int64_t                     backoff_jitter_pct;
    /* ocap phase 4: the run-time authority this actor was spawned under (the
     * spawner's slot at march_spawn_common, or a restart's first-spawn
     * authority), an owned reference released by meta_free.  Installed on
     * the actor's own green thread before its first handler
     * (actor_install_auth) and again before its on_stop runs after a stop
     * trap, so every handler runs under it (design §7: a worker spawned
     * under a limit is limited for life).  NULL is the launch authority.
     * Written before the actor is activated, read only on its own thread and
     * by its supervisor's registration (both after the activation's
     * publication), so it needs no atomics. */
    void                       *auth;
    /* Phase 5: non-zero for actors compiled with --hot-reload.
     * Holds the dispatch-table NAME_ID of the actor's _dispatch function.
     * Used by actor_green_thread for dispatch-table lookup (enabling function
     * hot-swap) and by march_actor_broadcast_migrate to target only the right actors. */
    uint32_t                    dispatch_name_id;
    /* The epoch of the code that built the actor's `init` state (set with
     * dispatch_name_id, at the record's alloc): MARCH_EPOCH_BASE for the
     * base image, a patch's own epoch for code in a patch .so.  The spawn
     * site is inlined into its caller, so it is the caller's version that
     * picks the layout, while the proc's epoch comes from the spawner's proc
     * or active frame. A reused old body can still build an older layout
     * under a newer caller's routing context.  actor_green_thread runs the
     * migrations between the two before the first message
     * (hcr_catch_up_init_state).  0 = not recorded. */
    uint32_t                    build_epoch;
    /* The epoch model (plan II.4.4-II.4.6).  The actor's code epoch is its
     * proc's (march_proc.code_epoch); these fields are the actor loop's
     * bookkeeping around it, touched only by the actor's own green thread
     * except hcr_lost_epoch (written by an activation).
     *
     * hcr_pending_epoch: a marker consumed while the proc held an epoch
     *   (epoch_holds > 0); it keeps that marker's pin and fires when the last
     *   hold is released.  0 = none.
     * hcr_lost_epoch: the newest epoch whose marker could not be enqueued
     *   (out of memory).  The #564 fallback, kept as belt and braces: the
     *   actor advances to it at its next message boundary.  Unreachable
     *   unless malloc fails.
     * hcr_def_*: the deferred queue -- newer-format messages a held actor
     *   could neither advance for nor dispatch, replayed in order when it
     *   advances.
     * hcr_dropped: old messages this actor dropped since it last advanced
     *   (reported on stderr at the advance). */
    uint32_t                    hcr_pending_epoch;
    _Atomic(uint32_t)           hcr_lost_epoch;
    struct hcr_deferred        *hcr_def_head;
    struct hcr_deferred        *hcr_def_tail;
    int64_t                     hcr_def_n;
    int64_t                     hcr_dropped;
    /* This actor type's message-constructor tags in HANDLER ORDER: entry i
     * is the tag of its i-th handler's constructor (the F19 memory-safety
     * fix gives actor _Msg ctors globally-unique tags, a stable hash of the
     * qualified constructor name — see lib/tir/llvm_toplevel.ml
     * actor_msg_tag_table — so they are NOT contiguous).  march_actor_call
     * maps the caller's sentinel ctor INDEX through it to address the handler
     * positionally; NULL = unregistered (fall back to the sentinel's raw
     * tag).  Stamped at actor-record alloc via march_actor_set_call_tags, so
     * supervisor respawns (which re-run the March-level spawn closure)
     * re-stamp it on the fresh record.  Interned by the runtime (never
     * freed, see call_tags_intern): the codegen's copy may live in a hot
     * patch that is dlclosed while this actor still runs. */
    const struct march_call_tags *call_tags;
    /* Set on a CHILD when it is spawned by a supervisor: the SUPERVISOR's
     * tombstone, so the supervisor is found by incarnation (sup_pin), never
     * by a record address that may since have been freed and reused.  NULL
     * for every other actor, including a supervisor's own meta, and for a
     * child being torn down by its supervisor (a batch restart's sweep, a
     * stop).  Read and written under g_tbl_mu. */
    march_pid_entry             *sup_pe;
    int                          sup_child_index;
    /* Set on a SUPERVISOR (an actor that itself declares `supervise do ... end`);
     * NULL/0 for every other actor, including its own children. */
    march_sup_child             *sup_children;
    int                          sup_num_children;
    /* Restart-history timestamps (seconds), for max_restarts-within-window
     * throttling; valid only when this actor IS a supervisor. */
    double                      *sup_restart_ts;
    int                          sup_restart_len;
    /* Task 16 fix-up (Important 2): set (under g_supervise_mu) when a
     * one_for_all/rest_for_one delayed batch restart has been scheduled but
     * not yet run, cleared by delayed_restart_thread immediately before it
     * runs the strategy. While set, a DIFFERENT child of this supervisor
     * crashing (whether its own first crash or a repeat) must not schedule
     * or run another batch restart — the pending one is widened (see
     * pending_min_child_idx below) to cover every child that crashed during
     * the pending window, including this newly-crashed one, once it fires.
     * Never touched for one_for_one (a dead slot can't re-crash, so there's
     * nothing to double-restart). Zeroed by calloc at meta creation. */
    int                          delayed_batch_pending;
    /* Set for the entire in-flight duration of a SYNCHRONOUS batch restart
     * (one_for_all / rest_for_one, streak == 1, delay == 0), so a second
     * first-time crash of a DIFFERENT child cannot call a strategy function
     * concurrently against the same sup_children array. delayed_batch_pending
     * does not cover this: a streak==1 crash never claims it (by design —
     * round 1 kept every first crash on the original synchronous path), so
     * two first crashes both observed "not pending" and both ran a strategy.
     * Mutated only under g_supervise_mu; zeroed by calloc. */
    int                          batch_restart_in_flight;
    /* Task 16 fix-up (review round 2): the lowest sup_children index among
     * all crashes that occurred while a batch restart was pending —
     * initialized to the index that CLAIMED delayed_batch_pending, then
     * lowered (never raised) by every crash that arrives while it's set.
     * one_for_all ignores this (it always restarts every child regardless
     * of index); rest_for_one's restart window is [child_idx, n), so a
     * lower-index intervening crash MUST widen the eventual restart down to
     * its own index or that child is silently skipped by the batch
     * restart's index range and, since a dead slot never crashes again on
     * its own, stays dead forever. Read (and reset) by delayed_restart_
     * thread under the same leaf-lock section that clears
     * delayed_batch_pending, immediately before running the strategy.
     * Meaningless while both delayed_batch_pending and
     * batch_restart_in_flight are 0; zeroed by calloc. The synchronous
     * in-flight path (batch_restart_in_flight) seeds, widens and absorbs
     * through this exact same field pair. */
    int                          pending_min_child_idx;
    /* Task 16 fix-up (review round 3): incremented under g_supervise_mu on
     * EVERY crash dropped via skip_due_to_pending while a batch restart is
     * pending — not just ones that lower pending_min_child_idx. A crash of
     * a slot at an index >= the index the in-flight strategy pass is
     * about to use (e.g. a freshly-respawned sibling from an EARLIER pass
     * of the SAME in-flight restart, crashing again before the flag is
     * cleared) is a real drop that needs its own follow-up pass, but it
     * does NOT lower pending_min_child_idx — the min-idx-only absorb check
     * missed exactly this case (that incarnation stayed dead forever,
     * uncovered by any restart window, the same symptom class the
     * min-idx widening fixed, just at same/higher indexes). delayed_
     * restart_thread snapshots this counter before each strategy pass and
     * compares it after; any advance means loop again. The synchronous
     * batch_restart_in_flight path runs the identical absorb loop inline
     * in march_supervisor_notify. Meaningless while both
     * delayed_batch_pending and batch_restart_in_flight are 0; zeroed by
     * calloc. */
    int64_t                      pending_drop_count;
    /* A supervisor's child-pid state words (sup_child_slot) and when the
     * runtime may write them.  A compiled handler loads every state field on
     * entry and stores them all back on exit, so a restart that wrote a word
     * in between (from the crashed child's thread, or from this supervisor's
     * own thread when a handler kills a child) was overwritten with the dead
     * child's pid.  sup_slot_busy is 1 from the moment the supervisor's loop
     * takes a message until it next waits for one (sup_slots_go_busy /
     * sup_slots_go_idle), which covers every handler, inspect request and
     * hot-reload state migration.  A restart that finds it 1 sets
     * sup_slot_dirty instead of writing, and the loop copies every child's
     * cur_pid into the state before it next waits.  At any other time
     * (including before the supervisor's thread first runs, which touches no
     * state word) a restart writes the word directly, so a supervisor that is
     * not handling a message shows the replacement as soon as the restart
     * returns (`kill(child)` then Actor.get_field, at any scheduler count),
     * as before.  Zeroed by calloc.  All three, and the sup_children array itself
     * (registration reallocs it), are guarded by sup_slot_lock: a spin lock
     * held only for a few plain stores, never across a switch or a call into
     * March code. */
    int                          sup_slot_lock;
    int                          sup_slot_busy;
    int                          sup_slot_dirty;
    /* Named-registry reverse index (Task 3): every name currently registered
     * to THIS actor, as plain strdup'd C strings — NOT a March List(String),
     * see the design comment above registry_init_once for why. Grown one at
     * a time via realloc (a handful of names per actor, not a hot path).
     * Walked by registry_retire_actor (Task 5) so a dying actor's names are
     * dropped from the forward table in O(names held) rather than a full
     * table scan. Zeroed by calloc at meta creation. */
    char                       **reg_names;
    int                          reg_name_count;
    /* The pid index of the actor whose green thread spawned this one, or -1
     * (main, a task, a foreign thread).  Set once in march_spawn_common,
     * never updated; read by the observe walk (observe plan R2.6). */
    int64_t                      spawned_by;
} march_actor_meta;

/* ── Supervisor child-pid state words (see sup_slot_lock above) ─────── */

static inline void sup_slot_lock(march_actor_meta *m) {
    while (__atomic_exchange_n(&m->sup_slot_lock, 1, __ATOMIC_ACQUIRE)) {
        while (__atomic_load_n(&m->sup_slot_lock, __ATOMIC_RELAXED)) {
#if defined(__aarch64__)
            __asm__ __volatile__("yield");
#elif defined(__x86_64__)
            __asm__ __volatile__("pause");
#endif
        }
    }
}

static inline void sup_slot_unlock(march_actor_meta *m) {
    __atomic_store_n(&m->sup_slot_lock, 0, __ATOMIC_RELEASE);
}

/* The current child of [m]'s slot [idx], as a pid index (0 = none). */
static inline int64_t sup_child_pid(march_actor_meta *m, int idx) {
    return __atomic_load_n(&m->sup_children[idx].cur_pid, __ATOMIC_ACQUIRE);
}

/* Mirror every child's cur_pid into the supervisor's state.  Caller holds
 * sup_slot_lock and the supervisor is not running a handler.  The stores are
 * relaxed atomics because Actor.get_field reads these words from other
 * threads (march_get_actor_field). */
static void sup_slots_store_all_locked(void *supervisor, march_actor_meta *m) {
    for (int i = 0; i < m->sup_num_children; i++)
        __atomic_store_n(sup_child_slot(supervisor, m->sup_children[i].word_idx),
                         sup_child_pid(m, i), __ATOMIC_RELAXED);
}

/* Make slot [idx]'s state word name its current child: now, if the
 * supervisor is waiting for a message, or else when its handler returns.
 * Writes cur_pid as read under the lock, not a value the caller computed,
 * so two restarts of one slot publishing out of order still leave the
 * newest child in place. */
static void sup_slot_publish(void *supervisor, march_actor_meta *m, int idx) {
    sup_slot_lock(m);
    if (!m->sup_slot_busy)
        __atomic_store_n(sup_child_slot(supervisor, m->sup_children[idx].word_idx),
                         sup_child_pid(m, idx), __ATOMIC_RELAXED);
    else
        m->sup_slot_dirty = 1;
    sup_slot_unlock(m);
}

/* The supervisor's own loop, about to wait for its next message: apply any
 * write a restart held back, and let later restarts write directly. */
static inline void sup_slots_go_idle(void *supervisor, march_actor_meta *m) {
    if (__atomic_load_n(&m->sup_num_children, __ATOMIC_RELAXED) == 0) return;
    sup_slot_lock(m);
    if (m->sup_slot_dirty) {
        sup_slots_store_all_locked(supervisor, m);
        m->sup_slot_dirty = 0;
    }
    m->sup_slot_busy = 0;
    sup_slot_unlock(m);
}

/* ...and holding a message it is about to handle. */
static inline void sup_slots_go_busy(march_actor_meta *m) {
    if (__atomic_load_n(&m->sup_num_children, __ATOMIC_RELAXED) == 0) return;
    sup_slot_lock(m);
    m->sup_slot_busy = 1;
    sup_slot_unlock(m);
}

static void activate_actor_green_thread(march_actor_meta *meta);

/* The public alive word is shared by kill/monitor/registry/send paths on
 * different scheduler threads. Keep every runtime access atomic; generated
 * code initializes it before the actor is published and thereafter only the
 * runtime mutates it. */
static inline int64_t actor_alive_load(void *actor) {
    return __atomic_load_n(&((int64_t *)actor)[3], __ATOMIC_ACQUIRE);
}

static inline void actor_alive_store(void *actor, int64_t alive) {
    __atomic_store_n(&((int64_t *)actor)[3], alive, __ATOMIC_RELEASE);
}

/* Global side table: actor ptr → march_actor_meta, LIVE metas only.
 * A meta is linked here from its creation until its actor's death claim
 * (do_actor_death, under g_tbl_mu), which unlinks it.  So a chain is
 * O(live actors / MARCH_SCHED_BUCKETS) long, not O(actors ever spawned):
 * before the metas PR every meta stayed linked forever, and march_send's
 * find_meta walked 60x slower after 200k churned actors (the todo's
 * "Analysis, 2026-09-22").
 *
 * Readers walk lock-free, inside a critical section: acquire-load the head,
 * then each tbl_next.  Insertion writes a node's tbl_next before the release
 * store that publishes it.  An unlink (under g_tbl_mu) swings the
 * predecessor's link past the node with a release store and leaves the
 * node's own tbl_next intact, so a reader standing on it walks on; the node
 * is freed only after its grace period.  Every walker that also touches
 * mutable per-meta fields (find_or_create_meta, the hot-reload snapshot,
 * demonitor) holds g_tbl_mu. */
static _Atomic(march_actor_meta *) g_actor_tbl[MARCH_SCHED_BUCKETS];
static pthread_mutex_t    g_tbl_mu = PTHREAD_MUTEX_INITIALIZER;

/* Sequential Pid index counter: each spawned actor gets a unique integer. */
static _Atomic int64_t g_next_pid_index = 0;

/* pid_index -> march_pid_entry: dense and grow-only, the same shape and
 * accepted cost as the scheduler's g_registry (pid_index is a dense
 * counter).  Two levels so it never moves: a fixed top array of chunk
 * pointers (zero pages until touched) and 4096-entry chunks allocated on
 * first use.  Chunks and entries are never freed; a slot is written once,
 * by march_spawn_common under g_tbl_mu, with a release store, and read
 * lock-free with acquire loads. */
#define MARCH_PID_CHUNK_BITS 12
#define MARCH_PID_CHUNK      ((int64_t)1 << MARCH_PID_CHUNK_BITS)
#define MARCH_PID_CHUNKS     ((int64_t)1 << 18)       /* 2^30 pids */
static _Atomic(_Atomic(march_pid_entry *) *) g_pid_chunks[MARCH_PID_CHUNKS];

static inline int64_t pe_pid(march_pid_entry *pe) {
    return atomic_load_explicit(&pe->pid_index, memory_order_relaxed);
}

/* A pid index for display and for the Int a program stores: 0 for a record
 * not spawned yet, as before tombstones existed. */
static inline int64_t pe_pid_or_0(march_pid_entry *pe) {
    int64_t p = pe ? pe_pid(pe) : 0;
    return p < 0 ? 0 : p;
}

/* The tombstone for [pid_index], or NULL if no actor was ever given it. */
static march_pid_entry *pid_entry(int64_t pid_index) {
    if (pid_index < 0 || pid_index >= MARCH_PID_CHUNK * MARCH_PID_CHUNKS)
        return NULL;
    _Atomic(march_pid_entry *) *chunk = atomic_load_explicit(
        &g_pid_chunks[pid_index >> MARCH_PID_CHUNK_BITS], memory_order_acquire);
    if (!chunk) return NULL;
    return atomic_load_explicit(&chunk[pid_index & (MARCH_PID_CHUNK - 1)],
                                memory_order_acquire);
}

/* Caller holds g_tbl_mu (the only writer). */
static void pid_entry_publish_locked(march_pid_entry *pe) {
    int64_t pid_index = pe_pid(pe);
    int64_t ci = pid_index >> MARCH_PID_CHUNK_BITS;
    if (ci >= MARCH_PID_CHUNKS) {
        fputs("march: pid index space exhausted\n", stderr);
        exit(1);
    }
    _Atomic(march_pid_entry *) *chunk =
        atomic_load_explicit(&g_pid_chunks[ci], memory_order_relaxed);
    if (!chunk) {
        chunk = (_Atomic(march_pid_entry *) *)calloc((size_t)MARCH_PID_CHUNK,
                                                     sizeof *chunk);
        if (!chunk) { fputs("march: out of memory (pid table)\n", stderr); exit(1); }
        atomic_store_explicit(&g_pid_chunks[ci], chunk, memory_order_release);
    }
    atomic_store_explicit(&chunk[pid_index & (MARCH_PID_CHUNK - 1)], pe,
                          memory_order_release);
}

/* Dead actor, by record address -> its tombstone.  The cold path: consulted
 * only after a g_actor_tbl miss, by the readers that need a DEAD actor's
 * identity from a record the caller still holds (Pid(n) display, a monitor
 * on an already-dead target, pid_index_of).  One link per distinct address,
 * repointed at the newest tombstone when a later incarnation at the same
 * address dies: a caller holding a counted reference to a dead record is
 * always asking about the newest incarnation there, because the address
 * cannot be reused while the record is held.  So the table is bounded by
 * the distinct addresses dead actors have occupied (roughly peak heap), not
 * by churn.
 *
 * Written under g_tbl_mu.  Grows by rebuilding into a new table with new
 * links, publishing it, and retiring the old one to march_reclaim; readers
 * walk it inside a critical section. */
typedef struct march_tomb_link {
    void                               *addr;
    _Atomic(march_pid_entry *)          pe;
    _Atomic(struct march_tomb_link *)   next;
} march_tomb_link;

typedef struct {
    size_t                               nb;      /* power of two */
    size_t                               count;
    _Atomic(march_tomb_link *)           b[];
} march_tomb_tbl;

static _Atomic(march_tomb_tbl *) g_tomb = NULL;

/* Sequential monitor ref counter. */
static _Atomic int64_t g_next_monitor_ref = 0;

/* Re-entrancy guard: handlers that call march_send must not recurse into
 * the scheduler; the outer loop will pick up newly-queued actors. */
static _Thread_local int g_in_scheduler = 0;

/* Process-wide: an inline march_sched_run() is executing on some thread.
 * (g_in_scheduler is _Thread_local — a re-entrancy guard only — so foreign
 * threads cannot see it; without this flag they would start a second,
 * concurrent scheduler set over the same g_scheds globals.) */
static _Atomic int g_sched_inline_running = 0;

/* Lazy initialization flag for the green thread scheduler.
 * _Atomic so concurrent first-spawns don't double-init via a plain read-write
 * race on a non-atomic int. */
static _Atomic int g_sched_initialized = 0;

/* Background scheduler thread — started automatically by march_spawn() so
 * that actor green threads run even when the main thread is blocked in the
 * HTTP event loop (which never calls march_run_scheduler()).
 *
 * Invariant: g_sched_bg_started transitions 0→1 exactly once per program
 * execution, guarded by a CAS.  march_run_scheduler() joins the thread if
 * it was started, ensuring orderly shutdown for non-HTTP programs. */
static pthread_t       g_sched_bg_thread;
static _Atomic int     g_sched_bg_started = 0;

static void *sched_bg_entry(void *arg) {
    (void)arg;
    march_sched_run();
    return NULL;
}

/* Start the scheduler in a background OS thread if not already running.
 * Idempotent: the CAS ensures at most one background thread is created.
 * No-op when called from within the scheduler (tl_sched != NULL) — the
 * inline scheduler loop is already handling all green threads. */
static void march_ensure_sched_started(void) {
    if (march_sched_in_scheduler()) return;  /* already inside the scheduler — no background thread needed */
    if (atomic_load_explicit(&g_sched_inline_running, memory_order_acquire))
        return;  /* inline scheduler already running — it runs all green threads */
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(
            &g_sched_bg_started, &expected, 1,
            memory_order_acq_rel, memory_order_relaxed))
        return;  /* already started */
    if (pthread_create(&g_sched_bg_thread, NULL, sched_bg_entry, NULL) != 0) {
        /* Fall back: reset flag so march_run_scheduler() runs inline. */
        atomic_store_explicit(&g_sched_bg_started, 0, memory_order_relaxed);
    }
}

/* Green-thread trampoline for the main() entrypoint.
 * arg is a no-arg void function pointer cast to void *. */
static void main_fn_green_thread(void *arg) {
    typedef void (*main_fn_t)(void);
    main_fn_t fn = (main_fn_t)(uintptr_t)arg;
    fn();
}

/* Spawn the March main() function as a green thread so it runs inside the
 * scheduler and can use actor_call / task_await without blocking the OS thread.
 * Call this before march_run_scheduler(); the scheduler loop picks it up. */

/* ── Self-imposed capability sandbox (opt-in via `march --cap-sandbox`) ──
 *
 * Lives HERE rather than in its own translation unit on purpose: march_spawn_main
 * calls it unconditionally, and every harness that links the runtime keeps its
 * own source list (bin/main.ml, test/dune x4, test/test_helpers.ml, the REPL's
 * JIT .so builder). A separate file has to be added to all of them or the link
 * breaks — which it did, taking out `march repl` and 33 tests.
 *
 * The compiler embeds MARCH_CAP_PROFILE, an SBPL profile derived from the
 * module's own capabilities. Defense in depth, not a new guarantee: whoever
 * builds the binary chooses whether to compile it in, and the profile grants
 * exactly what the program does, so it constrains escalation beyond the
 * program's behaviour rather than the behaviour itself. Externally imposed
 * enforcement (`forge cap run --allow-only`) is the stronger mechanism. */
#ifdef MARCH_CAP_PROFILE
#if defined(__APPLE__)
extern int sandbox_init(const char *profile, uint64_t flags, char **errorbuf);
extern void sandbox_free_error(char *errorbuf);

#ifdef MARCH_CAP_WRITE_SCOPES
#include <limits.h>
/* Scoped IO.FileWrite grants as the compiler normalized them: LEXICALLY,
 * because the build machine's filesystem is not the deployment machine's.
 * Seatbelt matches a subpath against the path AFTER symlink resolution, so a
 * lexical "/tmp/x" would match nothing on macOS (/tmp -> /private/tmp) and
 * deny every in-scope write.  The scopes are therefore resolved HERE, on the
 * machine that runs the program, and their subpath clauses appended to the
 * compile-time profile before sandbox_init. */
static const char *const march_cap_write_scopes[] = { MARCH_CAP_WRITE_SCOPES, NULL };

/* Append one path component to the absolute path in out (capacity outsz),
 * resolving "." and ".." lexically.  Returns 0 on overflow. */
static int march_scope_push(char *out, size_t outsz, const char *comp, size_t n) {
    if (n == 0 || (n == 1 && comp[0] == '.')) return 1;
    if (n == 2 && comp[0] == '.' && comp[1] == '.') {
        char *slash = strrchr(out, '/');
        if (slash == out) out[1] = '\0';        /* never above "/" */
        else if (slash) *slash = '\0';
        return 1;
    }
    size_t len = strlen(out);
    int need_sep = !(len > 0 && out[len - 1] == '/');
    if (len + (size_t)need_sep + n + 1 > outsz) return 0;
    if (need_sep) out[len++] = '/';
    memcpy(out + len, comp, n);
    out[len + n] = '\0';
    return 1;
}

/* Resolve a scope against THIS filesystem.  The scope itself may not exist
 * yet -- writing a new file or directory under a scope is the common case --
 * so realpath() the LONGEST EXISTING PREFIX and re-append the remaining
 * components lexically.  A scope that is itself a symlink resolves to its
 * target.  Falls back to the lexical text if nothing resolves (cannot happen
 * for an absolute path: "/" always exists) or the result would not fit. */
static void march_scope_resolve(const char *scope, char *out, size_t outsz) {
    char prefix[PATH_MAX];
    char resolved[PATH_MAX];
    size_t len = strlen(scope);
    size_t cut;
    const char *p;
    if (len == 0 || scope[0] != '/' || len >= sizeof prefix) goto lexical;
    memcpy(prefix, scope, len + 1);
    cut = len;                                  /* prefix = scope[0, cut) */
    for (;;) {
        prefix[cut] = '\0';
        if (realpath(cut == 0 ? "/" : prefix, resolved)) break;
        if (cut == 0) goto lexical;
        while (cut > 0 && prefix[cut - 1] != '/') cut--;
        if (cut > 0) cut--;                     /* drop the separator too */
    }
    if (strlen(resolved) + 1 > outsz) goto lexical;
    strcpy(out, resolved);
    p = scope + cut;
    while (*p) {
        const char *e;
        while (*p == '/') p++;
        e = p;
        while (*e && *e != '/') e++;
        if (!march_scope_push(out, outsz, p, (size_t)(e - p))) goto lexical;
        p = e;
    }
    return;
lexical:
    snprintf(out, outsz, "%s", scope);
}
#endif

void march_sandbox_install(void) {
    char *err = NULL;
    const char *profile = MARCH_CAP_PROFILE;
#ifdef MARCH_CAP_WRITE_SCOPES
    /* Worst case per scope: the clause text plus every path byte escaped. */
    size_t nscopes = 0, cap, n;
    char *built;
    for (const char *const *sp = march_cap_write_scopes; *sp; sp++) nscopes++;
    cap = strlen(MARCH_CAP_PROFILE) + 1 + nscopes * (64 + 2 * PATH_MAX);
    built = malloc(cap);
    if (!built) {
        fprintf(stderr, "march: capability sandbox: out of memory; refusing to "
                        "run uncontained\n");
        exit(70);
    }
    n = (size_t)snprintf(built, cap, "%s", MARCH_CAP_PROFILE);
    for (const char *const *sp = march_cap_write_scopes; *sp; sp++) {
        char res[PATH_MAX];
        march_scope_resolve(*sp, res, sizeof res);
        n += (size_t)snprintf(built + n, cap - n, "(allow file-write* (subpath \"");
        for (const char *c = res; *c; c++) {    /* SBPL string escapes */
            if (*c == '"' || *c == '\\') built[n++] = '\\';
            built[n++] = *c;
        }
        n += (size_t)snprintf(built + n, cap - n, "\"))");
    }
    profile = built;   /* installed for the life of the process; never freed */
#endif
    if (sandbox_init(profile, 0, &err) != 0) {
        /* Fail CLOSED: a sandbox that silently fails to install is worse than
         * none, because the operator believes the process is contained. */
        fprintf(stderr,
                "march: capability sandbox failed to install (%s); refusing to "
                "run uncontained\n", err ? err : "unknown error");
        if (err) sandbox_free_error(err);
        exit(70);
    }
}
#elif defined(__linux__)

/* Linux: an in-process seccomp-bpf filter, installed unprivileged via
 * PR_SET_NO_NEW_PRIVS.  Denied syscalls return EPERM rather than killing the
 * process, matching the macOS behaviour where a withheld capability surfaces
 * as a March `Err` the program can handle instead of a crash.
 *
 * The compiler passes one -D per WITHHELD capability class (MARCH_CAP_DENY_*),
 * derived from the same own-capability set as the macOS profile.
 *
 * What is enforced here, and what is not:
 *   IO.Network    -> socket/socketpair denied            ENFORCED
 *   IO.NetListen  -> bind/listen denied                  ENFORCED
 *                    (separate from IO.Network: holding only IO.NetConnect
 *                    allows socket() for connect(), which is also the first
 *                    step of a listener, so bind/listen need their own deny)
 *   IO.Process    -> execve/execveat denied              ENFORCED
 *                    (NOT clone/fork: the scheduler needs threads)
 *   IO.FileWrite  -> openat with write flags, plus the
 *                    unambiguous mutators, denied        ENFORCED
 *   IO.FileRead   -> NOT enforced: seccomp filters syscall numbers and
 *                    scalar args, never pointer contents, so it cannot tell
 *                    which PATH is being opened.  Path scoping needs
 *                    Landlock; until then read stays advisory here, exactly
 *                    as it is on macOS (where dyld forces it).  Do not claim
 *                    otherwise.
 */
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <sys/prctl.h>
#include <sys/syscall.h>

#if defined(__x86_64__)
#define MARCH_AUDIT_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define MARCH_AUDIT_ARCH AUDIT_ARCH_AARCH64
#else
#define MARCH_AUDIT_ARCH 0
#endif

/* seccomp_data: nr@0, arch@4, ip@8, args[6]@16 (8 bytes each, LE). */
#define SD_NR   offsetof(struct seccomp_data, nr)
#define SD_ARCH offsetof(struct seccomp_data, arch)
#define SD_ARG2 (offsetof(struct seccomp_data, args) + 2 * 8)

/* O_WRONLY|O_RDWR|O_CREAT|O_TRUNC|O_APPEND — any of these makes an open a
 * write.  Spelled numerically: the values are identical on x86_64 and
 * aarch64, and pulling in fcntl.h here would fight the runtime's own
 * _GNU_SOURCE ordering. */
#define MARCH_O_WRITE_MASK (01 | 02 | 0100 | 01000 | 02000)

#define MAX_FILTER 96

void march_sandbox_install(void) {
    struct sock_filter f[MAX_FILTER];
    size_t n = 0;

    /* Refuse to run on a foreign arch rather than installing a filter whose
     * syscall numbers mean something else. */
    if (MARCH_AUDIT_ARCH == 0) {
        fprintf(stderr,
                "march: --cap-sandbox: unsupported architecture; refusing to "
                "run uncontained\n");
        exit(70);
    }

    /* arch guard: a mismatch (e.g. a 32-bit compat call) is denied, not
     * allowed — allowing it would let a caller re-enter through the other
     * syscall table. */
    f[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, SD_ARCH);
    f[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
                                          MARCH_AUDIT_ARCH, 1, 0);
    f[n++] = (struct sock_filter)BPF_STMT(
        BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (EPERM & SECCOMP_RET_DATA));
    f[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, SD_NR);

/* Two instructions per denied syscall: "if nr == X fall through to the
 * ERRNO return, else skip it". Fixed offsets, so no second pass. */
#define DENY_NR(nr_)                                                          \
    do {                                                                      \
        f[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,       \
                                              (nr_), 0, 1);                    \
        f[n++] = (struct sock_filter)BPF_STMT(                                 \
            BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (EPERM & SECCOMP_RET_DATA));  \
    } while (0)

#ifdef MARCH_CAP_DENY_NET
    DENY_NR(__NR_socket);
    DENY_NR(__NR_socketpair);
#endif

#ifdef MARCH_CAP_DENY_LISTEN
    /* A NetConnect-only program (an HTTP client) needs socket() + connect();
     * without these two it could also accept connections.  bind() covers
     * AF_UNIX as well, which is correct: a Unix-domain listener is still a
     * listener.  The filter is installed with SECCOMP_FILTER_FLAG_TSYNC
     * (below), so this also covers threads that were already running at
     * install time, the hot-reload server's included. */
    DENY_NR(__NR_bind);
    DENY_NR(__NR_listen);
#endif

#ifdef MARCH_CAP_DENY_EXEC
    DENY_NR(__NR_execve);
#ifdef __NR_execveat
    DENY_NR(__NR_execveat);
#endif
#endif

#ifdef MARCH_CAP_DENY_WRITE
    /* Unambiguous mutators.  Legacy numbers exist only on some arches
     * (aarch64 has no open/unlink/rename/mkdir/rmdir/chmod), hence the
     * per-syscall guards. */
#ifdef __NR_unlink
    DENY_NR(__NR_unlink);
#endif
    DENY_NR(__NR_unlinkat);
#ifdef __NR_rename
    DENY_NR(__NR_rename);
#endif
#ifdef __NR_renameat
    DENY_NR(__NR_renameat);
#endif
    DENY_NR(__NR_renameat2);
#ifdef __NR_mkdir
    DENY_NR(__NR_mkdir);
#endif
    DENY_NR(__NR_mkdirat);
#ifdef __NR_rmdir
    DENY_NR(__NR_rmdir);
#endif
#ifdef __NR_truncate
    DENY_NR(__NR_truncate);
#endif
    DENY_NR(__NR_ftruncate);
#ifdef __NR_chmod
    DENY_NR(__NR_chmod);
#endif
    DENY_NR(__NR_fchmodat);
#endif /* MARCH_CAP_DENY_WRITE */

#undef DENY_NR

#ifdef MARCH_CAP_DENY_WRITE
    /* openat is both the read and the write path, so it is filtered on its
     * flags argument rather than its number.  Placed LAST so the accumulator
     * can be clobbered without reloading nr for later checks. */
    f[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K,
                                          __NR_openat, 0, 3);
    f[n++] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, SD_ARG2);
    f[n++] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K,
                                          MARCH_O_WRITE_MASK, 0, 1);
    f[n++] = (struct sock_filter)BPF_STMT(
        BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (EPERM & SECCOMP_RET_DATA));
#endif

    f[n++] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);

    struct sock_fprog prog = { .len = (unsigned short)n, .filter = f };

    /* Install for EVERY thread of the process, not just the caller.
     * prctl(PR_SET_SECCOMP) filters only the calling thread and the threads
     * it creates afterwards, and threads already exist here: @main starts
     * the hot-reload server (march_reload_server_start, from the hr_setup
     * block llvm_toplevel.ml emits ahead of march_spawn_main), and a linked
     * C library's constructor can start its own.  Those ran unfiltered.
     * SECCOMP_FILTER_FLAG_TSYNC attaches the filter to every thread
     * atomically (and propagates no_new_privs to them), which is what the
     * macOS backend already does: sandbox_init is process-wide.
     *
     * TSYNC was chosen over moving the install ahead of hr_setup because
     * that would cover only threads created later by @main itself, never a
     * constructor-started one, and would put the HCR boot (dispatch publish,
     * replay_state) under the filter; @main's order stays as it was.
     *
     * The raw syscall rather than libc's seccomp() wrapper: glibc only grew
     * one in 2.38 (musl has none).  A positive return is the TID of a
     * thread that could not be synchronised (it already carries an
     * unrelated filter); that is a failure too. */
    long rc = -1;
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0)
        rc = syscall(__NR_seccomp, SECCOMP_SET_MODE_FILTER,
                     SECCOMP_FILTER_FLAG_TSYNC, &prog);
    if (rc != 0) {
        /* Fail CLOSED.  Installation genuinely can fail — seccomp is
         * unavailable under qemu user emulation, a pre-3.17 kernel has no
         * seccomp(2), and a restrictive outer profile can reject the call —
         * and running uncontained after the operator asked for containment
         * is the worst outcome. */
        if (rc > 0)
            fprintf(stderr,
                    "march: capability sandbox failed to install (thread %ld "
                    "could not be synchronised); refusing to run "
                    "uncontained\n",
                    rc);
        else
            fprintf(stderr,
                    "march: capability sandbox failed to install (%s); "
                    "refusing to run uncontained\n",
                    strerror(errno));
        exit(70);
    }
}

#else
void march_sandbox_install(void) {
    fprintf(stderr,
            "march: --cap-sandbox is not implemented on this platform; use "
            "`forge cap run --allow-only ...` for external enforcement\n");
    exit(70);
}
#endif
#else
void march_sandbox_install(void) { /* not built with --cap-sandbox */ }
#endif

/* Forward declaration: defined below (near march_actor_msg_dispose /
 * march_timer_token_is_cancelled / march_timer_token_release), called from
 * BOTH scheduler-lazy-init sites below that guard on g_sched_initialized's
 * 0->1 CAS (this function itself, and march_spawn_common's) — see this
 * function's own definition for why a single call site is not enough. */
static void march_register_sched_callbacks(void);

static void spawn_main_impl(void (*fn)(void), int force_pin) {
    /* The observe socket reads its environment (getenv) when it starts.
     * Start it here, before `main` is runnable: march_run_scheduler starts it
     * too, but when a scheduler is already running in the background
     * (march_ensure_sched_started) `main` is executing by then, and its
     * Process.set_env (setenv frees the old environ) racing that getenv on
     * this thread is a SIGSEGV in getenv.  Both calls are once-only.
     * And before the sandbox install: the listener is the runtime's, not the
     * program's, and a --cap-sandbox program that withholds IO.NetListen
     * (Linux: IO.Network too) would have its bind refused, as the reload
     * server's was (march_reload.c, reload_listen). */
    march_observe_snapshot_install();
    march_observe_maybe_start();
    /* Drop privileges before the scheduler starts and before any user code
     * runs.  No-op unless built with --cap-sandbox. */
    march_sandbox_install();
    /* Resolve the GC trace state before user code runs: the inline refcount
     * fast path takes its out-of-line branch until it is resolved. */
    (void)gc_trace_on();
    gc_trace_install_flush_signal();
    int expected = 0;
    if (atomic_compare_exchange_strong_explicit(
            &g_sched_initialized, &expected, 1,
            memory_order_acq_rel, memory_order_acquire)) {
        march_sched_init();
        /* march_spawn_main is the FIRST lazy-init site to actually run in a
         * normal compiled program: the emitted @main calls it (via
         * march_spawn_main(@march_main), llvm_toplevel.ml) unconditionally,
         * strictly before user code -- including the first actor spawn --
         * ever executes. That means it, not march_spawn_common's block
         * below, wins the g_sched_initialized 0->1 CAS in practice, so the
         * scheduler callback registrations MUST also happen here or they
         * never run in a compiled program at all: march_spawn_common's own
         * registration call is dead code once this branch has already
         * flipped the flag. Discovered while wiring send_after/cancel_timer
         * (specs/progress/2026-08-12-language-level-timers.md) -- cancel_timer
         * silently never took effect because march_sched_set_timer_token_ops
         * was never called, which on inspection turned out to be true of
         * march_sched_set_msg_dtor too (Task 14's DROP_NEW/DROP_OLD/dead-
         * proc-reap message disposal), pre-existing and unrelated to this
         * feature. Both are registered from the same helper so neither can
         * drift out of sync with the other again. */
        march_register_sched_callbacks();
    }
    /* MARCH_PIN_MAIN=1: run `main` only on scheduler 0, which lives on this
     * OS thread (the process main thread).  Needed by libraries that demand
     * the main thread (Cocoa/GLFW window creation) while the other scheduler
     * workers keep running Tasks/pmap.  Opt-in: an unpinned main can be
     * dispatched by any worker, which is the better default for servers and
     * lets the yielded-main / steal-from-others fairness logic stay as is.
     * Tasks spawned by main are not pinned (see march_sched_spawn_pinned). */
    const char *pin = getenv("MARCH_PIN_MAIN");
    int want_pin = force_pin
                   || (pin && *pin && strcmp(pin, "0") != 0);
    /* The env var can only turn pinning ON, never off a build that asked for
       it: a program compiled --pin-main needs the main thread to run at all
       (Cocoa/GLFW), so honouring MARCH_PIN_MAIN=0 there would break it in a
       way the user cannot diagnose from the message they would not get. */
    /* The entry frame must retain its initial ABI routing, even if main
     * never returns. Admission reports the retained epoch when it blocks. */
    march_sched_spawn_main(main_fn_green_thread, (void *)(uintptr_t)fn,
                           want_pin);
}

/* The ordinary entry: `main` may be dispatched by any worker, which is the
   right default for servers and keeps the yielded-main / steal-from-others
   fairness logic as is. MARCH_PIN_MAIN=1 still opts in at run time. */
void march_spawn_main(void (*fn)(void)) { spawn_main_impl(fn, 0); }

/* The --pin-main entry: the compiled program itself carries the requirement,
   so a GUI binary that must own the process main thread no longer depends on
   being launched with an environment variable set -- which a double-clickable
   app cannot rely on. The runtime is compiled once into a cached .so, so a
   per-program -D define does not work; the choice has to live in the emitted
   entry point, which is why this is a second symbol rather than a flag.
   specs/progress/2026-09-17-pin-main-compiler-switch.md */
void march_spawn_main_pinned(void (*fn)(void)) { spawn_main_impl(fn, 1); }

/* Forward declarations */
int64_t march_monitor(void *watcher, void *target);

/* ── Side-table helpers ──────────────────────────────────────────── */

static unsigned int actor_bucket(void *actor) {
    return (unsigned int)(((uintptr_t)actor >> 4) % MARCH_SCHED_BUCKETS);
}

/* green_thread once the actor's own thread has finished with its proc.
 * Never a dereferenceable pointer; meta_gt() maps it to NULL. */
#define MARCH_GT_EXITED ((march_proc *)(uintptr_t)1)

/* The proc running [m]'s loop, or NULL (not activated yet, or exited).
 * Caller is inside a critical section; the proc is valid only inside it. */
static inline march_proc *meta_gt(march_actor_meta *m) {
    march_proc *gt = atomic_load_explicit(&m->green_thread, memory_order_acquire);
    return gt == MARCH_GT_EXITED ? NULL : gt;
}

/* Look up the LIVE meta for an actor (NULL if it was never spawned, or has
 * died).  Lock-free; the CALLER MUST BE INSIDE A CRITICAL SECTION, and the
 * result is valid only inside it unless pinned (meta_tryget).  See
 * g_actor_tbl for why the walk is safe against a concurrent unlink. */
static march_actor_meta *find_meta(void *actor) {
    if (!IS_HEAP_PTR(actor)) return NULL;
    unsigned int b = actor_bucket(actor);
    for (march_actor_meta *m = atomic_load_explicit(&g_actor_tbl[b],
                                                     memory_order_acquire);
         m; m = atomic_load_explicit(&m->tbl_next, memory_order_acquire)) {
        if (m->actor == actor) return m;
    }
    return NULL;
}

static void meta_free(void *p) {
    march_actor_meta *m = (march_actor_meta *)p;
    march_stat_bump(MARCH_STAT_METAS_FREED);
    for (int i = 0; i < m->reg_name_count; i++) free(m->reg_names[i]);
    free(m->reg_names);
    for (int i = 0; i < m->sup_num_children; i++) {
        march_sup_child *c = &m->sup_children[i];
        for (int k = 0; k < c->pending_name_count; k++) free(c->pending_names[k]);
        free(c->pending_names);
        /* The slot's owned reference (march_actor_register_child). */
        march_decrc(c->spawn_clo);
        march_cap_release(c->first_auth);
    }
    free(m->sup_children);
    march_cap_release(m->auth);
    free(m->sup_restart_ts);
    /* Both lists are detached at the death claim; a meta that never died (a
     * C-test stand-in) has nothing here that anything else still owns. */
    for (march_cleanup_node *c = m->cleanup_head, *n; c; c = n) { n = c->next; free(c); }
    for (march_monitor_node *mn = m->monitor_head, *n; mn; mn = n) {
        n = mn->next; march_decrc(mn->watcher); free(mn);
    }
    free(m);
}

/* Drop one reference; the last one retires the meta. */
static void meta_put(march_actor_meta *m) {
    if (!m) return;
    int64_t prev = atomic_fetch_sub_explicit(&m->refs, 1, memory_order_acq_rel);
    if (prev == 1) {
        march_stat_bump(MARCH_STAT_METAS_RETIRED);
        march_reclaim_retire(m, meta_free);
    }
    else if (prev <= 0) {
        fprintf(stderr, "march: actor meta reference underflow (%lld)\n",
                (long long)prev);
        march_abort(__func__);
    }
}

/* Take a reference on a meta found by lookup.  Inside a critical section
 * (so [m] cannot be freed under us); fails once the count has reached zero,
 * i.e. once the meta is retired.  A pinned meta may be kept across context
 * switches and waits until meta_put. */
static int meta_tryget(march_actor_meta *m) {
    int64_t r = atomic_load_explicit(&m->refs, memory_order_relaxed);
    while (r > 0) {
        if (atomic_compare_exchange_weak_explicit(&m->refs, &r, r + 1,
                memory_order_acq_rel, memory_order_relaxed))
            return 1;
    }
    return 0;
}

/* Unlink [m] from g_actor_tbl.  Caller holds g_tbl_mu.  The table's
 * reference passes to the caller.  m's own tbl_next is left intact for any
 * reader standing on it. */
static void meta_unlink_locked(march_actor_meta *m) {
    if (!m->linked) return;
    unsigned int b = actor_bucket(m->actor);
    _Atomic(march_actor_meta *) *pp = &g_actor_tbl[b];
    for (march_actor_meta *cur = atomic_load_explicit(pp, memory_order_relaxed);
         cur; cur = atomic_load_explicit(pp, memory_order_relaxed)) {
        if (cur == m) {
            atomic_store_explicit(pp,
                atomic_load_explicit(&m->tbl_next, memory_order_relaxed),
                memory_order_release);
            break;
        }
        pp = &cur->tbl_next;
    }
    m->linked = 0;
}

static size_t tomb_hash(void *addr, size_t nb) {
    return (size_t)(((uintptr_t)addr >> 4) * UINT64_C(0x9E3779B97F4A7C15) >> 20)
           & (nb - 1);
}

static void tomb_tbl_free(void *p) {
    march_tomb_tbl *t = (march_tomb_tbl *)p;
    for (size_t i = 0; i < t->nb; i++) {
        march_tomb_link *l = atomic_load_explicit(&t->b[i], memory_order_relaxed);
        while (l) {
            march_tomb_link *n = atomic_load_explicit(&l->next, memory_order_relaxed);
            free(l);
            l = n;
        }
    }
    free(t);
}

static march_tomb_tbl *tomb_tbl_new(size_t nb) {
    march_tomb_tbl *t = (march_tomb_tbl *)calloc(1, sizeof *t + nb * sizeof t->b[0]);
    if (!t) { fputs("march: out of memory (tombstone table)\n", stderr); exit(1); }
    t->nb = nb;
    return t;
}

static march_tomb_link *tomb_link_new(void *addr, march_pid_entry *pe,
                                      march_tomb_link *next) {
    march_tomb_link *l = (march_tomb_link *)malloc(sizeof *l);
    if (!l) { fputs("march: out of memory (tombstone link)\n", stderr); exit(1); }
    l->addr = addr;
    atomic_init(&l->pe, pe);
    atomic_init(&l->next, next);
    return l;
}

/* Record [pe] as the tombstone for its address.  Caller holds g_tbl_mu. */
static void tomb_insert_locked(march_pid_entry *pe) {
    march_tomb_tbl *t = atomic_load_explicit(&g_tomb, memory_order_relaxed);
    if (!t) {
        t = tomb_tbl_new(1024);
        atomic_store_explicit(&g_tomb, t, memory_order_release);
    }
    size_t h = tomb_hash(pe->addr, t->nb);
    for (march_tomb_link *l = atomic_load_explicit(&t->b[h], memory_order_relaxed);
         l; l = atomic_load_explicit(&l->next, memory_order_relaxed)) {
        if (l->addr == pe->addr) {
            atomic_store_explicit(&l->pe, pe, memory_order_release);
            return;
        }
    }
    if (t->count + 1 > t->nb * 2) {
        /* Rebuild into a table twice the size with fresh links (readers may
         * be walking the old ones), publish it, retire the old one. */
        march_tomb_tbl *n = tomb_tbl_new(t->nb * 2);
        for (size_t i = 0; i < t->nb; i++) {
            for (march_tomb_link *l = atomic_load_explicit(&t->b[i], memory_order_relaxed);
                 l; l = atomic_load_explicit(&l->next, memory_order_relaxed)) {
                size_t nh = tomb_hash(l->addr, n->nb);
                march_tomb_link *c = tomb_link_new(l->addr,
                    atomic_load_explicit(&l->pe, memory_order_relaxed),
                    atomic_load_explicit(&n->b[nh], memory_order_relaxed));
                atomic_store_explicit(&n->b[nh], c, memory_order_relaxed);
            }
        }
        n->count = t->count;
        atomic_store_explicit(&g_tomb, n, memory_order_release);
        march_reclaim_retire(t, tomb_tbl_free);
        t = n;
        h = tomb_hash(pe->addr, t->nb);
    }
    march_tomb_link *l = tomb_link_new(pe->addr, pe,
        atomic_load_explicit(&t->b[h], memory_order_relaxed));
    atomic_store_explicit(&t->b[h], l, memory_order_release);
    t->count++;
}

/* The tombstone of the newest DEAD actor at [addr], or NULL.  Caller is
 * inside a critical section (the table may be retired under a grower); the
 * entry itself is never freed. */
static march_pid_entry *tomb_lookup(void *addr) {
    march_tomb_tbl *t = atomic_load_explicit(&g_tomb, memory_order_acquire);
    if (!t) return NULL;
    for (march_tomb_link *l = atomic_load_explicit(&t->b[tomb_hash(addr, t->nb)],
                                                   memory_order_acquire);
         l; l = atomic_load_explicit(&l->next, memory_order_acquire)) {
        if (l->addr == addr) return atomic_load_explicit(&l->pe, memory_order_acquire);
    }
    return NULL;
}

/* The tombstone of the actor at [actor], live or dead, or NULL if it never
 * had a meta.  Caller is inside a critical section. */
static march_pid_entry *pid_entry_of_addr(void *actor) {
    march_actor_meta *m = find_meta(actor);
    if (m) return m->pe;
    return IS_HEAP_PTR(actor) ? tomb_lookup(actor) : NULL;
}

/* A new meta for [actor], with its tombstone (pid index -1 until the spawn
 * assigns it), linked at the head of its bucket.  Caller holds g_tbl_mu. */
static march_actor_meta *meta_new_locked(void *actor) {
    unsigned int b = actor_bucket(actor);
    march_actor_meta *m = (march_actor_meta *)calloc(1, sizeof(march_actor_meta));
    march_pid_entry *pe = (march_pid_entry *)calloc(1, sizeof *pe);
    if (!m || !pe) { fputs("march: out of memory (actor meta)\n", stderr); exit(1); }
    pe->addr = actor;
    atomic_init(&pe->pid_index, -1);
    atomic_init(&pe->live, m);
    m->actor = actor;
    m->pe = pe;
    m->spawned_by = -1;                /* until march_spawn_common sets it */
    atomic_init(&m->green_thread, NULL);
    atomic_init(&m->refs, 1);          /* the table's */
    m->linked = 1;
    /* tbl_next is written BEFORE the release store below publishes `m` as
     * the new bucket head, so any lock-free find_meta reader that observes
     * `m` via the acquire load also observes a fully-initialized node. */
    atomic_init(&m->tbl_next, atomic_load_explicit(&g_actor_tbl[b],
                                                   memory_order_relaxed));
    atomic_store_explicit(&g_actor_tbl[b], m, memory_order_release);
    return m;
}

/* Look up, or lazily create, the LIVE meta for an actor record.  Returns
 * NULL for a record that has already died: under g_tbl_mu a spawned record's
 * alive word is 0 only once its death is claimed (and its meta unlinked), and
 * compiled code allocates a record with alive = true, so creating here would
 * link a meta nobody will ever unlink.  Caller is inside a critical section
 * (the result is valid only inside it). */
static march_actor_meta *find_or_create_meta(void *actor) {
    unsigned int b = actor_bucket(actor);
    pthread_mutex_lock(&g_tbl_mu);
    for (march_actor_meta *m = atomic_load_explicit(&g_actor_tbl[b],
                                                     memory_order_relaxed);
         m; m = atomic_load_explicit(&m->tbl_next, memory_order_relaxed)) {
        if (m->actor == actor) { pthread_mutex_unlock(&g_tbl_mu); return m; }
    }
    if (!actor_alive_load(actor)) { pthread_mutex_unlock(&g_tbl_mu); return NULL; }
    march_actor_meta *m = meta_new_locked(actor);
    pthread_mutex_unlock(&g_tbl_mu);
    return m;
}

/* A pinned meta plus a counted reference to its record: what a cold holder
 * needs to keep using an actor across context switches (supervision, stop).
 * Taken under g_tbl_mu while the meta is linked, which is what makes the
 * record reference safe to take (see march_actor_meta's LIFETIME). */
typedef struct { march_actor_meta *m; void *actor; } meta_pin;

static meta_pin meta_pin_locked(march_actor_meta *m) {
    meta_pin p = { NULL, NULL };
    if (!m || !m->linked || !meta_tryget(m)) return p;
    march_incrc(m->actor);
    p.m = m;
    p.actor = m->actor;
    return p;
}

static meta_pin meta_pin_pe(march_pid_entry *pe) {
    meta_pin p = { NULL, NULL };
    if (!pe) return p;
    pthread_mutex_lock(&g_tbl_mu);
    p = meta_pin_locked(atomic_load_explicit(&pe->live, memory_order_relaxed));
    pthread_mutex_unlock(&g_tbl_mu);
    return p;
}

static void meta_unpin(meta_pin p) {
    if (!p.m) return;
    march_decrc(p.actor);
    meta_put(p.m);
}

/* ── Named process registry ───────────────────────────────────────────────
 * Forward mapping (name -> actor) lives in a Vault table the RUNTIME owns, so
 * it inherits Vault's concurrent reads and is inspectable by the same tooling
 * as any other table — and so `Actor.whereis` needs no capability, since no
 * March-level naming call happens.
 *
 * The reverse index (actor -> its names) is the march_actor_meta.reg_names
 * array above, NOT a second Vault table: it exists only so death cleanup is
 * O(names held) instead of a full table walk per death (the churn scenario
 * kills 40k actors), no user inspects it, and building/refcounting a
 * List(String) from C to store as a Vault value is real machinery for no
 * gain.
 *
 * march_vault_get returns a NICHE-encoded Option(ptr): None = NULL,
 * Some(v) = v itself, incrc'd by the callee (see march_vault_get / the
 * march_vault_update comment on the same convention). Every use below that
 * receives a non-NULL result therefore owns exactly one extra reference that
 * must be either handed onward (as a return value) or explicitly decrc'd. */
#define MARCH_REGISTRY_TABLE_NAME "$actor_registry"

static void *g_registry_tbl = NULL;
static pthread_once_t g_registry_once = PTHREAD_ONCE_INIT;

static void registry_init_once(void) {
    g_registry_tbl = march_vault_new(march_string_lit(MARCH_REGISTRY_TABLE_NAME,
                                                        (int64_t)strlen(MARCH_REGISTRY_TABLE_NAME)));
    /* registry table itself is never released for the process lifetime. */
    march_incrc(g_registry_tbl);
}
static void *registry_tbl(void) {
    pthread_once(&g_registry_once, registry_init_once);
    return g_registry_tbl;
}

/* Serializes march_actor_register, march_actor_unregister, and
 * registry_retire_actor — the three operations that mutate a reg_names
 * array (realloc/free) or need register's get-then-set to be atomic
 * (otherwise two threads racing to register the same absent name can both
 * observe "absent" and both return 1, leaving two LIVE actors both
 * believing they hold the name — see the Task 3 review's Critical/
 * Important fix-up). A STRICT LEAF LOCK: everything called while it is
 * held — Vault ops (march_vault_get/set/drop, all pure C per Task 1's
 * invariant), malloc/strdup/free — is plain C that cannot park a green
 * thread, so this never nests under or interleaves with a scheduler
 * yield. Same shape as g_supervise_mu serializing sup_children (another
 * realloc-grown per-meta array). march_actor_whereis and
 * march_actor_registered are reads and stay OUTSIDE this lock on purpose,
 * to keep Vault's own striped-read concurrency (Task 1) intact for the
 * hot lookup path. */
static pthread_mutex_t g_registry_mu = PTHREAD_MUTEX_INITIALIZER;

/* Append a strdup'd copy of [name] to [m]'s reverse index. */
static void meta_add_name(march_actor_meta *m, const char *name) {
    m->reg_names = (char **)realloc(m->reg_names,
                                     sizeof(char *) * (size_t)(m->reg_name_count + 1));
    if (!m->reg_names) { fputs("march: out of memory (registry)\n", stderr); exit(1); }
    m->reg_names[m->reg_name_count] = strdup(name);
    /* Atomic: the observe walk reads the count without the lock. */
    __atomic_store_n(&m->reg_name_count, m->reg_name_count + 1, __ATOMIC_RELAXED);
}

/* Remove [name] from [m]'s reverse index, if present (order not preserved). */
static void meta_remove_name(march_actor_meta *m, const char *name) {
    for (int i = 0; i < m->reg_name_count; i++) {
        if (strcmp(m->reg_names[i], name) == 0) {
            free(m->reg_names[i]);
            m->reg_names[i] = m->reg_names[m->reg_name_count - 1];
            __atomic_store_n(&m->reg_name_count, m->reg_name_count - 1, __ATOMIC_RELAXED);
            return;
        }
    }
}

/* [existing] is the table's current, dead holder of [name_str], about to be
 * overwritten: drop the name from that stale actor's own reverse index, so its
 * eventual retire cannot remove the new holder's entry.  Caller holds
 * g_registry_mu. */
static void registry_unindex_stale_locked(void *existing, void *name_str) {
    march_reclaim_enter();   /* stale_m: resolved and used inside */
    march_actor_meta *stale_m = find_meta(existing);
    if (stale_m) {
        char stale_scratch[MARCH_SSO_MAX + 1];
        meta_remove_name(stale_m, march_str_data(name_str, stale_scratch));
    }
    march_reclaim_exit();
}

/* march_actor_register(name, actor) -> 1 on success, 0 if the name is held
 * by a LIVE actor, or if [actor] itself is dead. A stale entry left behind
 * by a dead actor is silently overwritten (that's what makes the name
 * reusable after the incarnation that held it dies) — and the whole
 * get-then-set-then-reindex sequence runs under g_registry_mu so the
 * overwrite is atomic with respect to a second racing register AND with
 * respect to registry_retire_actor running for the stale actor. Critically,
 * the overwrite path also removes the name from the STALE actor's own
 * reverse index before handing it to the new actor: without that, the
 * stale actor's eventual retire would still find the name in its index and
 * drop it from the table out from under the new (live) actor that now
 * legitimately owns it — see the Task 3 review's Critical fix-up. */
int64_t march_actor_register(void *name_str, void *actor) {
    if (!IS_HEAP_PTR(actor) || !actor_alive_load(actor)) return 0;   /* dead/invalid */

    pthread_mutex_lock(&g_registry_mu);

    void *existing = march_vault_get(registry_tbl(), name_str);
    if (existing != NULL) {
        int taken = IS_HEAP_PTR(existing) && actor_alive_load(existing);
        if (taken) {
            march_decrc(existing);
            pthread_mutex_unlock(&g_registry_mu);
            return 0;
        }
        /* stale entry for a dead actor: retire it from ITS OWN reverse
         * index first (belt), then fall through and overwrite the table
         * entry. registry_retire_actor's compare-and-drop (braces) is the
         * other half of closing this race for any path that isn't this
         * one. */
        registry_unindex_stale_locked(existing, name_str);
        march_decrc(existing);
    }

    /* The meta is resolved (and, for a record not yet spawned -- a C-level
     * stand-in -- created) BEFORE the forward entry is written: NULL means
     * [actor] died since the liveness check above, and a dead actor gets no
     * name.  meta_add_name happens under g_registry_mu, which the dying
     * actor's registry_retire_meta also takes, so either the retire sees
     * this name or this register sees the meta already unlinked. */
    march_reclaim_enter();   /* m: resolved and used inside */
    march_actor_meta *m = find_or_create_meta(actor);
    if (!m) {
        march_reclaim_exit();
        pthread_mutex_unlock(&g_registry_mu);
        return 0;
    }
    march_vault_set(registry_tbl(), name_str, actor);
    /* An overwritten stale entry was buried, not released. */
    march_vault_release_dead(registry_tbl(), name_str);
    char scratch[MARCH_SSO_MAX + 1];
    meta_add_name(m, march_str_data(name_str, scratch));
    march_reclaim_exit();

    pthread_mutex_unlock(&g_registry_mu);
    return 1;
}

/* march_actor_unregister(name) -> 1 if a mapping was removed, 0 otherwise.
 * Removes the forward-table entry regardless of the owning actor's
 * liveness, and drops the name from that actor's reverse index if it still
 * has one. Runs under g_registry_mu: without it, the get-then-drop here
 * could race a concurrent register's get-then-set on the same name (TOCTOU
 * — see the Task 3 review's Important fix-up). */
int64_t march_actor_unregister(void *name_str) {
    pthread_mutex_lock(&g_registry_mu);

    void *existing = march_vault_get(registry_tbl(), name_str);
    if (existing == NULL) {
        pthread_mutex_unlock(&g_registry_mu);
        return 0;
    }

    if (IS_HEAP_PTR(existing)) {
        march_reclaim_enter();   /* m: resolved and used inside */
        march_actor_meta *m = find_meta(existing);
        if (m) {
            char scratch[MARCH_SSO_MAX + 1];
            meta_remove_name(m, march_str_data(name_str, scratch));
        }
        march_reclaim_exit();
    }
    march_decrc(existing);   /* release our extra ref from march_vault_get */

    march_vault_drop(registry_tbl(), name_str);
    march_vault_release_dead(registry_tbl(), name_str);
    pthread_mutex_unlock(&g_registry_mu);
    return 1;
}

/* march_actor_whereis(name) -> Some(actor) if registered AND alive, else
 * None. Liveness is checked here (not just table membership) because
 * cleanup and lookup race by nature — a stale entry for an actor that died
 * without deregistering must resolve to None, not a dangling handle. */
void *march_actor_whereis(void *name_str) {
    void *val = march_vault_get(registry_tbl(), name_str);
    if (val != NULL && IS_HEAP_PTR(val) && actor_alive_load(val)) {
        return val;   /* Some(actor): niche encoding, ref transferred to caller */
    }
    if (val != NULL) march_decrc(val);
    return NULL;   /* None */
}

/* march_actor_registered() -> List(String) of every currently-live
 * registered name. Walks the forward table's keys and filters to entries
 * whose actor is still alive, discarding stale ones (does not clean them
 * up — that's registry_retire_actor's job, driven by actual death). */
void *march_actor_registered(void) {
    void *keys = march_vault_keys(registry_tbl());   /* owned List(String) */
    void *result = march_alloc(16);                  /* Nil */

    void *p = keys;
    while (p && ((march_hdr *)p)->tag == 1) {
        void *next = *(void **)((char *)p + 24);
        void *key  = *(void **)((char *)p + 16);

        void *val = march_vault_get(registry_tbl(), key);
        int live = val != NULL && IS_HEAP_PTR(val) && actor_alive_load(val);
        if (val != NULL) march_decrc(val);

        if (live) {
            /* Reuse this Cons cell as the new head of [result] — we already
             * own both it and [key] from march_vault_keys, so no
             * incrc/decrc needed, just relink the tail. */
            *(void **)((char *)p + 24) = result;
            result = p;
        } else {
            march_decrc(key);
            march_decrc(p);
        }
        p = next;
    }
    return result;
}

/* Walk [m]'s reverse index (m belongs to [actor]), drop each name from the
 * forward table, and free the index.
 *
 * COMPARE-AND-DROP: a name is only dropped if the table's CURRENT value
 * for it is still [actor]. Ownership of a name can move to a different
 * (live) actor between this actor's death and retire actually running —
 * march_actor_register's stale-overwrite path — and blindly dropping by
 * name alone would then delete the NEW live actor's mapping out from under
 * it (see the Task 3 review's Critical fix-up; register's belt-side fix
 * removes the name from the stale actor's index at overwrite time, this is
 * the braces-side fix for every other path, including any future one).
 *
 * do_actor_death calls this with the meta it unlinked and still owns. */
static void registry_retire_meta(march_actor_meta *m, void *actor) {
    pthread_mutex_lock(&g_registry_mu);
    for (int i = 0; i < m->reg_name_count; i++) {
        void *key = march_string_lit(m->reg_names[i], (int64_t)strlen(m->reg_names[i]));
        void *cur = march_vault_get(registry_tbl(), key);
        if (cur == actor) {
            march_vault_drop(registry_tbl(), key);
            march_vault_release_dead(registry_tbl(), key);
        }
        if (cur != NULL) march_decrc(cur);
        march_decrc(key);   /* release our own ref from march_string_lit */
        free(m->reg_names[i]);
    }
    free(m->reg_names);   /* no-op if NULL */
    m->reg_names = NULL;
    __atomic_store_n(&m->reg_name_count, 0, __ATOMIC_RELAXED);
    pthread_mutex_unlock(&g_registry_mu);
}

/* The same, by actor pointer, for a C-level test that has no access to
 * march_actor_meta's layout (test/test_actor_registry.c).  No-op if [actor]
 * has no live meta.  Exported for that reason alone. */
void registry_retire_actor(void *actor) {
    march_reclaim_enter();   /* m: resolved and used inside */
    march_actor_meta *m = find_meta(actor);
    if (m) registry_retire_meta(m, actor);
    march_reclaim_exit();
}

/* A restart carries the crashed incarnation's names onto its replacement in
 * two steps, around the replacement's activation
 * (specs/progress/2026-10-12-respawn-names-before-activation.md):
 *
 *   1. registry_reserve_name, BEFORE the activation: the name goes into the
 *      replacement's reverse index only.  That is what a death reads
 *      (stash_child_for_restart), so a replacement that dies at any point
 *      from here on still hands the name to its own replacement.
 *   2. registry_publish_names, AFTER the activation: the forward entry, the
 *      one whereis reads.  Until then whereis keeps answering None, as it did
 *      since the crash, instead of a pid whose green thread does not exist
 *      yet (march_send would find none, MARCH_SEND_DEAD, and drop the
 *      message to an actor that then lives on).
 *
 * Both take g_registry_mu, like every other mutation of the registry. */

/* Step 1.  Returns 0 (and reserves nothing) if [actor] is dead or a LIVE
 * actor holds [name_str]: the same "first live claim wins" rule as
 * march_actor_register. */
static int registry_reserve_name(void *name_str, void *actor,
                                 march_actor_meta *m) {
    pthread_mutex_lock(&g_registry_mu);
    /* Under the lock: a death clears `alive` before its retire takes this
     * lock, so a retired meta is never given a name it would never free
     * from the table. */
    int ok = actor_alive_load(actor);
    if (ok) {
        void *existing = march_vault_get(registry_tbl(), name_str);
        if (existing != NULL) {
            if (IS_HEAP_PTR(existing) && actor_alive_load(existing)) ok = 0;
            march_decrc(existing);
        }
    }
    if (ok) {
        char scratch[MARCH_SSO_MAX + 1];
        meta_add_name(m, march_str_data(name_str, scratch));
    }
    pthread_mutex_unlock(&g_registry_mu);
    return ok;
}

/* Step 2, for every name step 1 reserved.  [m] is [actor]'s meta, held by
 * the caller's critical section.  A name is published only while [actor] is
 * alive and still holds it in its reverse index (a death retires the whole
 * index; the replacement's own unregister removes it).  If a live actor
 * claimed the name in between (march_actor_register saw no live holder),
 * the claim stands and the reservation is dropped. */
static void registry_publish_names(void *actor, march_actor_meta *m,
                                   char **names, int n_names) {
    pthread_mutex_lock(&g_registry_mu);
    for (int i = 0; i < n_names && actor_alive_load(actor); i++) {
        if (!names[i]) continue;
        int held = 0;
        for (int k = 0; k < m->reg_name_count; k++)
            if (strcmp(m->reg_names[k], names[i]) == 0) { held = 1; break; }
        if (!held) continue;
        void *key = march_string_lit(names[i], (int64_t)strlen(names[i]));
        void *existing = march_vault_get(registry_tbl(), key);
        int publish = 1;
        if (existing != NULL && existing != actor) {
            if (IS_HEAP_PTR(existing) && actor_alive_load(existing)) {
                meta_remove_name(m, names[i]);
                publish = 0;
            } else {
                registry_unindex_stale_locked(existing, key);
            }
        }
        if (existing != NULL) march_decrc(existing);
        if (publish) march_vault_set(registry_tbl(), key, actor);
        march_decrc(key);   /* release our own ref from march_string_lit */
    }
    pthread_mutex_unlock(&g_registry_mu);
}

/* Task 6: carry a supervised child's registered names, and its spawn-site
 * capability, across its restart.  Snapshots [m]'s reg_names (under
 * g_registry_mu: register/unregister/retire realloc or free the array on
 * other threads) and installs the copy on the restart's slot,
 * [sup]->sup_children[idx], under g_supervise_mu, replacing (and freeing)
 * any earlier stash.  march_respawn_child takes it.
 *
 * Two callers, each while it still knows for certain the child is about to
 * be restarted, and each strictly BEFORE registry_retire_meta frees the
 * original:
 *   - do_actor_death, for an actor dying with sup_pe still set (a
 *     directly-crashed/killed supervised actor, including the
 *     originally-crashed child of a one_for_all/rest_for_one batch).
 *   - march_one_for_all_restart / march_rest_for_one_restart, for each LIVE
 *     SIBLING they are about to kill and respawn.  They clear the sibling's
 *     sup_pe right after, purely to suppress the recursive
 *     march_supervisor_notify its death would otherwise fire, so
 *     do_actor_death's own gate is false for it (round-1 review finding:
 *     without this, a non-crashed sibling's name was lost on every
 *     one_for_all restart).
 *
 * The stash lives on the slot, not on the dead child's meta, because that
 * meta is freed once its death is processed and a delayed restart runs up
 * to the backoff cap later.  A stash that is never taken (restart budget
 * exhausted, the supervisor dies first) is freed with the supervisor's meta. */
static pthread_mutex_t g_supervise_mu;   /* defined with its contract below */

static void stash_child_for_restart(march_actor_meta *m,
                                    march_actor_meta *sup, int idx) {
    if (idx < 0 || idx >= sup->sup_num_children) return;
    char **names = NULL;
    int n = 0;
    pthread_mutex_lock(&g_registry_mu);
    if (m->reg_name_count > 0) {
        names = (char **)malloc(sizeof(char *) * (size_t)m->reg_name_count);
        if (!names) {
            fputs("march: out of memory (registry carry-forward)\n", stderr);
            exit(1);
        }
        for (int i = 0; i < m->reg_name_count; i++)
            names[i] = strdup(m->reg_names[i]);
        n = m->reg_name_count;
    }
    pthread_mutex_unlock(&g_registry_mu);

    pthread_mutex_lock(&g_supervise_mu);
    march_sup_child *c = &sup->sup_children[idx];
    char **old = c->pending_names;
    int old_n = c->pending_name_count;
    c->pending_names = names;
    c->pending_name_count = n;
    pthread_mutex_unlock(&g_supervise_mu);
    for (int i = 0; i < old_n; i++) free(old[i]);
    free(old);
}

/* ── Actor green thread loop ─────────────────────────────────────── */

/* Each actor runs as a green thread that loops on recv→dispatch.
 * The thread parks (PROC_WAITING) when no messages are available and
 * is woken by march_sched_send when a message arrives. */
/* ── The epoch model in the actor loop (plan II.4.4-II.4.7) ────────────
 *
 * An actor runs at its proc's code epoch (march_proc.code_epoch): its own
 * dispatch function and every boundary call it makes resolve to the newest
 * version at or before that epoch (march_dispatch_enter_unit).  A deploy puts
 * an epoch MARKER (a flagged mailbox node, march_mbox_node.marker) behind
 * whatever the actor already has queued; the actor ADVANCES when it reaches
 * it: it applies the state migration of every deploy it passes (from the
 * activation log below, in epoch order), moves its epoch pin, and carries on
 * on the new code.  Messages ahead of the marker run on the old code against
 * the old state (D10).
 *
 * Per dequeued node (II.4.6), in the loop further down:
 *   - marker: advance, or, with epoch holds, remember it as pending;
 *   - a message stamped newer than the actor, whose message type changed in
 *     between (D30): advance now, then dispatch (a held actor defers it);
 *   - a message stamped older than the actor's last message-type change:
 *     migrate_msg, else drop and count;
 *   - otherwise dispatch at the actor's own epoch. */

static void march_actor_msg_dispose(void *msg);
/* "Open calls", near march_actor_call: a queued call message is dropped
 * unread (fails its call), or reaches a handler (its reply-ref now answers
 * for it). */
static void call_msg_lost(void *msg, int code);
static void call_msg_received(void *msg);
/* The proc pid of the actor whose state is being released (its loop's
 * `stopped:` teardown) on this thread, else -1.  A reply-ref that actor
 * held, freed now, is freed because the actor died: "actor died", not
 * "abandoned". */

typedef struct hcr_deferred {
    void                *msg;
    uint32_t             epoch;
    int64_t              conn, seq;   /* delivery origin (follow-up 1) */
    struct hcr_deferred *next;
} hcr_deferred;

/* ── DELIVERY_FAILED for a remote delivery the actor loop drops ──────────
 * (DD step-6 follow-up 1).  A remote delivery reaches an actor as a plain
 * local send from the cluster node's route closure, so the loop had no
 * handle on the connection.  Now the node stamps the delivery's origin on
 * the mailbox node (march_sched_delivery_origin_set, around the route), and
 * a drop with a non-zero origin calls the hook the node installed:
 * hook(conn, seq, reason), a March closure taking two Ints and a String,
 * which sends DELIVERY_FAILED on that connection's control writer (a
 * negative conn: the node's own loopback, answered to its local handler).
 * RC contract as for a Signal.watch watcher: one long-lived reference held
 * here, balanced per call against the apply function's own $clo drop. */
static _Atomic(void *) g_delivery_failed_hook = NULL;
static _Atomic int64_t g_delivery_failed_reported = 0;

void march_delivery_failed_watch(void *clo) {
    void *old = atomic_exchange_explicit(&g_delivery_failed_hook, clo, memory_order_acq_rel);
    if (old) march_decrc(old);
}

int64_t march_delivery_failed_reported(void) {
    return atomic_load_explicit(&g_delivery_failed_reported, memory_order_relaxed);
}

__attribute__((noinline))
static void hcr_report_drop(int64_t conn, int64_t seq, const char *reason) {
    if (!conn) return;
    void *clo = atomic_load_explicit(&g_delivery_failed_hook, memory_order_acquire);
    if (!clo) return;
    atomic_fetch_add_explicit(&g_delivery_failed_reported, 1, memory_order_relaxed);
    typedef void *(*hook_fn_t)(void *, int64_t, int64_t, void *);
    hook_fn_t apply = *(hook_fn_t *)((char *)clo + 16);
    march_incrc(clo);
    apply(clo, conn, seq, march_string_lit(reason, (int64_t)strlen(reason)));
}

static _Atomic int64_t g_hcr_drain_dropped = 0;
static _Atomic int64_t g_hcr_deferred_n    = 0;
static _Atomic int64_t g_hcr_converted     = 0;
static _Atomic int64_t g_hcr_killed        = 0;
static _Atomic int64_t g_hcr_stopped       = 0;
static _Atomic int64_t g_hcr_advances      = 0;
static _Atomic int64_t g_hcr_early         = 0;
static _Atomic int64_t g_hcr_forced        = 0;
static _Atomic int64_t g_hcr_markers_lost  = 0;
static _Atomic int64_t g_hcr_markers_live  = 0;

int64_t march_hcr_drain_dropped(void) {
    return atomic_load_explicit(&g_hcr_drain_dropped, memory_order_relaxed);
}

int64_t march_hcr_markers_live(void) {
    return atomic_load_explicit(&g_hcr_markers_live, memory_order_acquire);
}

void march_hcr_counters_get(march_hcr_counters *o) {
    o->deferred     = atomic_load(&g_hcr_deferred_n);
    o->converted    = atomic_load(&g_hcr_converted);
    o->dropped      = atomic_load(&g_hcr_drain_dropped);
    o->killed       = atomic_load(&g_hcr_killed);
    o->stopped      = atomic_load(&g_hcr_stopped);
    o->advances     = atomic_load(&g_hcr_advances);
    o->early        = atomic_load(&g_hcr_early);
    o->forced       = atomic_load(&g_hcr_forced);
    o->markers_lost = atomic_load(&g_hcr_markers_lost);
}

/* A marker left the mailbox by some path other than being consumed as one
 * (its proc died with it queued): give back the pin it held.  Registered
 * with the scheduler as the marker dtor. */
void march_hcr_prune_migration_pins(void);
static void hcr_marker_dtor(void *msg, uint32_t epoch) {
    (void)msg;   /* markers carry no payload */
    march_epoch_unpin(epoch);
    atomic_fetch_sub_explicit(&g_hcr_markers_live, 1, memory_order_relaxed);
    march_hcr_prune_migration_pins();
}

/* ── The activation log ───────────────────────────────────────────────────
 * One record per deploy: for each activated slot, which ring version holds
 * it and what the deploy's schema diff changed.  An actor advancing across
 * several deploys applies each one's state migration, in order; the message
 * path chains the migrate_msg of every deploy that changed the message type.
 * The function pointers live in the deploy's .so: callers pin that ring
 * version (march_dispatch_enter_version) and check its epoch before calling,
 * and a version that carries a migration is kept while any older epoch is
 * pinned (march_dispatch_set_keep_for_older).  Records are a few dozen bytes
 * per deploy and are never freed: an old-stamped message can outlive every
 * unit of its epoch, and the message path must still see the type change. */
typedef struct {
    uint32_t slot;
    int      ring_idx;
    void  *(*migrate_fn)(void *);
    void  *(*migrate_msg_fn)(void *, void *);
    uint8_t  state_changed, msgs_changed;
} hcr_log_entry;

typedef struct hcr_log_rec {
    uint32_t            epoch;
    int                 routing_pin;
    int                 n;
    hcr_log_entry      *e;
    struct hcr_log_rec *next;
} hcr_log_rec;

static hcr_log_rec    *g_hcr_log_head = NULL, *g_hcr_log_tail = NULL;
static pthread_mutex_t g_hcr_log_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int     g_hcr_routing_pins = 0;   /* records with routing_pin set */

/* A migration is executable code too: until all older work is gone it
 * can still be invoked, including by an old spawn site. Retain its nested
 * dependencies, not just the migration's own mapped image/ring version.
 * Walk oldest first so retired migration-role pins do not keep later ones. */
void march_hcr_prune_migration_pins(void) {
    /* Every proc's reap comes here, and usually there is nothing to prune.
     * seq_cst: the caller's unpin, then this load; hcr_log_append counts the
     * pin, then a later check reads the pins.  One of the two sees the other. */
    if (atomic_load_explicit(&g_hcr_routing_pins, memory_order_seq_cst) == 0) return;
    pthread_mutex_lock(&g_hcr_log_mu);
    for (hcr_log_rec *r = g_hcr_log_head; r; r = r->next) {
        if (r->routing_pin && !march_epoch_pinned_in(1, r->epoch)) {
            r->routing_pin = 0;
            atomic_fetch_sub_explicit(&g_hcr_routing_pins, 1, memory_order_seq_cst);
            march_epoch_unpin(r->epoch);
        }
    }
    pthread_mutex_unlock(&g_hcr_log_mu);
}

static void hcr_log_append(uint32_t epoch, const march_hcr_unit *u, int n) {
    hcr_log_rec *r = (hcr_log_rec *)calloc(1, sizeof(*r));
    hcr_log_entry *e = (hcr_log_entry *)calloc((size_t)(n ? n : 1), sizeof(*e));
    if (!r || !e) { fputs("march: out of memory (hot-reload log)\n", stderr); exit(1); }
    for (int i = 0; i < n; i++) {
        if ((u[i].state_changed && u[i].migrate_fn)
                || (u[i].msgs_changed && u[i].migrate_msg_fn))
            r->routing_pin = 1;
        e[i].slot           = u[i].slot;
        e[i].ring_idx       = u[i].ring_idx;
        e[i].migrate_fn     = u[i].migrate_fn;
        e[i].migrate_msg_fn = u[i].migrate_msg_fn;
        e[i].state_changed  = (uint8_t)(u[i].state_changed != 0);
        e[i].msgs_changed   = (uint8_t)(u[i].msgs_changed != 0);
    }
    r->epoch = epoch; r->n = n; r->e = e;
    if (r->routing_pin && march_epoch_pin(epoch) != 0) abort();
    if (r->routing_pin)
        atomic_fetch_add_explicit(&g_hcr_routing_pins, 1, memory_order_seq_cst);
    pthread_mutex_lock(&g_hcr_log_mu);
    if (g_hcr_log_tail) g_hcr_log_tail->next = r; else g_hcr_log_head = r;
    g_hcr_log_tail = r;
    pthread_mutex_unlock(&g_hcr_log_mu);
}

typedef struct {
    uint32_t epoch;
    int      ring_idx;
    void  *(*state_fn)(void *);
    void  *(*msg_fn)(void *, void *);
} hcr_mig;

/* The state migrations for [slot] of every deploy in (from, to], in epoch
 * order.  Returns the count; *out is malloc'd (caller frees) or NULL. */
static int hcr_log_state_migrations(uint32_t slot, uint32_t from, uint32_t to,
                                    hcr_mig **out) {
    int n = 0, cap = 0;
    hcr_mig *m = NULL;
    pthread_mutex_lock(&g_hcr_log_mu);
    for (hcr_log_rec *r = g_hcr_log_head; r; r = r->next) {
        if (r->epoch <= from || r->epoch > to) continue;
        for (int i = 0; i < r->n; i++) {
            if (r->e[i].slot != slot || !r->e[i].state_changed
                    || !r->e[i].migrate_fn) continue;
            if (n == cap) {
                cap = cap ? cap * 2 : 4;
                hcr_mig *g = (hcr_mig *)realloc(m, (size_t)cap * sizeof(*m));
                if (!g) { fputs("march: out of memory (hot-reload log)\n", stderr); exit(1); }
                m = g;
            }
            m[n].epoch = r->epoch; m[n].ring_idx = r->e[i].ring_idx;
            m[n].state_fn = r->e[i].migrate_fn; m[n].msg_fn = NULL;
            n++;
        }
    }
    pthread_mutex_unlock(&g_hcr_log_mu);
    *out = m;
    return n;
}

/* How many deploys in (from, to] changed [slot]'s message type (the D30
 * early-advance test; the conversion path walks hcr_log_msg_chain). */
static int hcr_log_msg_changes(uint32_t slot, uint32_t from, uint32_t to) {
    int n = 0;
    pthread_mutex_lock(&g_hcr_log_mu);
    for (hcr_log_rec *r = g_hcr_log_head; r; r = r->next) {
        if (r->epoch <= from || r->epoch > to) continue;
        for (int i = 0; i < r->n; i++)
            if (r->e[i].slot == slot && r->e[i].msgs_changed) n++;
    }
    pthread_mutex_unlock(&g_hcr_log_mu);
    return n;
}

/* Every deploy in (from, to] that changed [slot]'s message type, in epoch
 * order (oldest first), each with its migrate_msg (msg_fn NULL when that
 * deploy has none).  Chaining them converts a message several message-type
 * changes old (H6): each deploy's migrate_msg reads the previous build's
 * format.  Fills [buf] (room for [cap]); with more, *out is malloc'd and the
 * caller frees it when *out != buf.  Returns the count. */
static int hcr_log_msg_chain(uint32_t slot, uint32_t from, uint32_t to,
                             hcr_mig *buf, int cap, hcr_mig **out) {
    int n = 0;
    hcr_mig *m = buf;
    pthread_mutex_lock(&g_hcr_log_mu);
    for (hcr_log_rec *r = g_hcr_log_head; r; r = r->next) {
        if (r->epoch <= from || r->epoch > to) continue;
        for (int i = 0; i < r->n; i++) {
            if (r->e[i].slot != slot || !r->e[i].msgs_changed) continue;
            if (n == cap) {
                cap *= 2;
                hcr_mig *g = (hcr_mig *)malloc((size_t)cap * sizeof(*m));
                if (!g) { fputs("march: out of memory (hot-reload log)\n", stderr); exit(1); }
                memcpy(g, m, (size_t)n * sizeof(*m));
                if (m != buf) free(m);
                m = g;
            }
            m[n].epoch = r->epoch; m[n].ring_idx = r->e[i].ring_idx;
            m[n].state_fn = NULL; m[n].msg_fn = r->e[i].migrate_msg_fn;
            n++;
        }
    }
    pthread_mutex_unlock(&g_hcr_log_mu);
    *out = m;
    return n;
}

/* ── Drains (II.4.7) ─────────────────────────────────────────────────────── */

typedef struct {
    uint32_t upto;
    int64_t  soft_at, hard_at;   /* march_now_ms() deadlines; 0 = not armed */
    uint64_t gen;
    int      hard_fired;
} hcr_drain_ent;

#define HCR_MAX_DRAINS 8
static hcr_drain_ent   g_hcr_drains[HCR_MAX_DRAINS];
static int             g_hcr_ndrains = 0;
static uint64_t        g_hcr_drain_gen = 0;
static pthread_mutex_t g_hcr_drain_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int     g_hcr_drain_active = 0;

/* Drop drains with nothing left to drain (no epoch at or below them is
 * pinned).  Under g_hcr_drain_mu. */
static void hcr_drains_prune_locked(void) {
    int k = 0;
    for (int i = 0; i < g_hcr_ndrains; i++)
        if (march_epoch_pinned_in(1, g_hcr_drains[i].upto + 1))
            g_hcr_drains[k++] = g_hcr_drains[i];
    g_hcr_ndrains = k;
    atomic_store_explicit(&g_hcr_drain_active, k > 0, memory_order_release);
}

/* 1 iff a soft deadline covering [epoch] has passed. */
static int hcr_soft_due(uint32_t epoch) {
    int due = 0;
    int64_t now = march_now_ms();
    pthread_mutex_lock(&g_hcr_drain_mu);
    for (int i = 0; i < g_hcr_ndrains && !due; i++)
        due = epoch <= g_hcr_drains[i].upto && g_hcr_drains[i].soft_at
              && now >= g_hcr_drains[i].soft_at;
    pthread_mutex_unlock(&g_hcr_drain_mu);
    return due;
}

int march_hcr_epoch_draining(uint32_t epoch) {
    if (!epoch || !atomic_load_explicit(&g_hcr_drain_active, memory_order_acquire))
        return 0;
    int yes = 0;
    pthread_mutex_lock(&g_hcr_drain_mu);
    for (int i = 0; i < g_hcr_ndrains && !yes; i++)
        yes = epoch <= g_hcr_drains[i].upto;
    pthread_mutex_unlock(&g_hcr_drain_mu);
    return yes;
}

/* The hard deadline covering [epoch], in ms from now; -1 = none. */
static int64_t hcr_hard_deadline_in(uint32_t epoch) {
    int64_t best = -1, now = march_now_ms();
    pthread_mutex_lock(&g_hcr_drain_mu);
    for (int i = 0; i < g_hcr_ndrains; i++) {
        if (epoch > g_hcr_drains[i].upto || !g_hcr_drains[i].hard_at) continue;
        int64_t in = g_hcr_drains[i].hard_at - now;
        if (in < 0) in = 0;
        if (best < 0 || in < best) best = in;
    }
    pthread_mutex_unlock(&g_hcr_drain_mu);
    return best;
}

static void hcr_hard_kill(uint32_t upto);

typedef struct { uint64_t gen; int64_t at; } hcr_hard_arg;

/* The hard deadline's timer: a green proc parked until the deadline (the
 * delayed_restart_thread pattern), not an OS thread -- march_hcr_drain can be
 * called from a green thread, and an ASAN build of the actor harness died
 * whenever a pthread was created from one (the thread itself did nothing).
 * A daemon and unpinned: it neither keeps the process alive nor holds an
 * epoch, and a drain never stops it. */
static void hcr_hard_proc(void *arg) {
    hcr_hard_arg h = *(hcr_hard_arg *)arg;
    free(arg);
    while (march_now_ms() < h.at)
        march_sched_park_self_until(h.at);
    uint32_t upto = 0;
    pthread_mutex_lock(&g_hcr_drain_mu);
    for (int i = 0; i < g_hcr_ndrains; i++)
        if (g_hcr_drains[i].gen == h.gen && !g_hcr_drains[i].hard_fired) {
            g_hcr_drains[i].hard_fired = 1;
            upto = g_hcr_drains[i].upto;
        }
    pthread_mutex_unlock(&g_hcr_drain_mu);
    if (upto) hcr_hard_kill(upto);
}

void march_hcr_drain(uint32_t upto, int64_t soft_ms, int64_t hard_ms) {
    if (!upto) return;
    int64_t now = march_now_ms();
    uint64_t gen;
    pthread_mutex_lock(&g_hcr_drain_mu);
    hcr_drains_prune_locked();
    int slot = -1;
    for (int i = 0; i < g_hcr_ndrains; i++)
        if (g_hcr_drains[i].upto == upto) slot = i;
    if (slot < 0) {
        if (g_hcr_ndrains == HCR_MAX_DRAINS) {
            /* Full: the oldest-covering drain is subsumed by this one's
             * range only if it is lower, so replace the lowest. */
            slot = 0;
            for (int i = 1; i < g_hcr_ndrains; i++)
                if (g_hcr_drains[i].upto < g_hcr_drains[slot].upto) slot = i;
        } else {
            slot = g_hcr_ndrains++;
        }
    }
    gen = ++g_hcr_drain_gen;
    g_hcr_drains[slot].upto       = upto;
    g_hcr_drains[slot].soft_at    = soft_ms > 0 ? now + soft_ms : 0;
    g_hcr_drains[slot].hard_at    = hard_ms > 0 ? now + hard_ms : 0;
    g_hcr_drains[slot].gen        = gen;
    g_hcr_drains[slot].hard_fired = 0;
    atomic_store_explicit(&g_hcr_drain_active, 1, memory_order_release);
    pthread_mutex_unlock(&g_hcr_drain_mu);
    if (hard_ms > 0) {
        hcr_hard_arg *h = (hcr_hard_arg *)malloc(sizeof(*h));
        if (!h) return;
        h->gen = gen; h->at = now + hard_ms;
        if (!march_sched_spawn_daemon_unpinned(hcr_hard_proc, h)) free(h);
    }
}

/* The stdlib-only builtin epoch_drain(soft_ms, hard_ms): drain every code
 * epoch this process runs (DRAIN epoch:<current>), for SIGTERM on a node
 * (Topology.drain) and SessionNode.drain_epochs.  Sessions then end at their
 * next loop boundary (D27) and actors take the epoch drain's deadlines.
 * hard_ms <= 0 arms no hard deadline. */
void march_epoch_drain(int64_t soft_ms, int64_t hard_ms) {
    march_hcr_drain(march_epoch_current(), soft_ms, hard_ms);
}

/* ── Holds (D28, II.4.4) ─────────────────────────────────────────────────── */

void march_epoch_hold(void) {
    march_proc *p = march_sched_current();
    if (p) atomic_fetch_add_explicit(&p->epoch_holds, 1, memory_order_relaxed);
}

void march_epoch_release(void) {
    march_proc *p = march_sched_current();
    if (!p) return;
    uint32_t h = atomic_load_explicit(&p->epoch_holds, memory_order_relaxed);
    while (h > 0 && !atomic_compare_exchange_weak_explicit(
                        &p->epoch_holds, &h, h - 1,
                        memory_order_relaxed, memory_order_relaxed)) { }
    /* A pending marker fires at the actor loop's next message boundary,
     * which is right after the handler that made this call returns. */
}

uint32_t march_epoch_holds(void) {
    march_proc *p = march_sched_current();
    return p ? atomic_load_explicit(&p->epoch_holds, memory_order_relaxed) : 0;
}

/* The stdlib-only builtin epoch_holds(): the running proc's hold count, as an
 * i64 (the uint32 accessor above would leave x0's upper half unspecified). */
int64_t march_epoch_holds_i64(void) {
    return (int64_t)march_epoch_holds();
}

/* D27: is the running proc's code epoch draining?  The stdlib-only builtin
 * epoch_draining(): SessionNode asks it in its Endpoint actor's turn, and the
 * Endpoint holds the epoch its session formed in (march_epoch_hold), so this
 * is the PARTY's epoch. Runtime maintenance daemons remain unpinned. */
int64_t march_epoch_draining(void) {
    uint32_t e = march_sched_current_epoch();
    return march_hcr_epoch_draining(e) ? 1 : 0;
}

/* ── Advancing ───────────────────────────────────────────────────────────── */

/* Run, on the actor's state, every state migration slot [slot]'s deploys
 * after epoch [from] up to [to] made, in epoch order. */
static void hcr_migrate_state(uint32_t slot, int64_t *a, uint32_t from, uint32_t to) {
    hcr_mig *m = NULL;
    int k = hcr_log_state_migrations(slot, from, to, &m);
    for (int i = 0; i < k; i++) {
        uint32_t v;
        void *held = march_dispatch_enter_version_frame(
            slot, (uint32_t)m[i].ring_idx, &v);
        if (held && march_dispatch_epoch(slot, (uint32_t)m[i].ring_idx)
                    == m[i].epoch) {
            /* a[4] is the state record (state indirection layout). */
            a[4] = (int64_t)(uintptr_t)m[i].state_fn((void *)(uintptr_t)a[4]);
            march_dispatch_leave_unit(slot, v);
        } else {
            if (held) march_dispatch_leave_unit(slot, v);
            fprintf(stderr, "[hcr] migrate: slot %u lost the epoch-%u "
                    "version before its migration ran\n", slot, m[i].epoch);
        }
    }
    free(m);
}

/* A new actor whose `init` state was built by code OLDER than the epoch its
 * proc runs at (march_actor_meta.build_epoch): bring the state up to the
 * proc's epoch before the first message, or the new handlers read the old
 * layout. An unchanged body reached under a newer caller's routing epoch
 * can still embed the earlier init layout. An older proc epoch than the build is the
 * other way round and cannot happen: code of epoch E only runs in a unit at
 * E or later.  specs/progress/2026-09-21-hcr-spawn-site-state-layout.md */
static void hcr_catch_up_init_state(march_actor_meta *meta, int64_t *a,
                                    march_proc *self) {
    uint32_t slot = meta->dispatch_name_id;
    uint32_t built = __atomic_load_n(&meta->build_epoch, __ATOMIC_RELAXED);
    uint32_t ce = self ? atomic_load_explicit(&self->code_epoch, memory_order_relaxed) : 0;
    if (!slot || !built || !ce || built >= ce) return;
    hcr_migrate_state(slot, a, built, ce);
}

/* Move this actor from its epoch to [target] (> current): apply the state
 * migration of every deploy in between, then move the pin.  [have_pin]: the
 * caller already holds a pin on [target] (a marker's), which the actor takes
 * over; otherwise one is taken here, and a target that has lost every holder
 * is replaced by the current epoch. */
__attribute__((noinline))
static void hcr_advance(march_actor_meta *meta, int64_t *a, march_proc *self,
                        uint32_t target, int have_pin, int alive) {
    uint32_t cur = atomic_load_explicit(&self->code_epoch, memory_order_relaxed);
    if (target <= cur) {
        if (have_pin) march_epoch_unpin(target);
        return;
    }
    if (!have_pin && march_epoch_pin(target) != 0) {
        for (;;) {
            target = march_epoch_current();
            if (target <= cur) return;
            if (march_epoch_pin(target) == 0) break;
        }
    }
    /* Transfer the marker/temporary target pin to an unwindable frame
     * while migration runs. A panicking migrator must not leak that pin. */
    march_frame_enter(target);
    march_epoch_unpin(target);
    uint32_t slot = meta->dispatch_name_id;
    if (alive && slot) hcr_migrate_state(slot, a, cur, target);
    if (march_epoch_pin(target) != 0) abort(); /* frame still holds it */
    atomic_store_explicit(&self->code_epoch, target, memory_order_release);
    march_frame_leave();
    march_epoch_unpin(cur);
    march_hcr_prune_migration_pins();
    if (meta->hcr_pending_epoch && meta->hcr_pending_epoch <= target) {
        march_epoch_unpin(meta->hcr_pending_epoch);
        meta->hcr_pending_epoch = 0;
    }
    atomic_fetch_add_explicit(&g_hcr_advances, 1, memory_order_relaxed);
    if (meta->hcr_dropped) {
        fprintf(stderr, "[hcr] migrate: actor on dispatch slot %u dropped %lld "
                "old message(s) before reaching epoch %u\n",
                slot, (long long)meta->hcr_dropped, target);
        meta->hcr_dropped = 0;
    }
}

/* The actor dequeued a marker for [epoch]. */
__attribute__((noinline))
static void hcr_on_marker(march_actor_meta *meta, int64_t *a, march_proc *self,
                          uint32_t epoch, int alive) {
    atomic_fetch_sub_explicit(&g_hcr_markers_live, 1, memory_order_relaxed);
    if (atomic_load_explicit(&self->epoch_holds, memory_order_relaxed) > 0) {
        /* Held: remember the newest marker (and keep its pin). */
        if (epoch > meta->hcr_pending_epoch) {
            if (meta->hcr_pending_epoch) march_epoch_unpin(meta->hcr_pending_epoch);
            meta->hcr_pending_epoch = epoch;
        } else {
            march_epoch_unpin(epoch);
        }
        return;
    }
    hcr_advance(meta, a, self, epoch, 1, alive);
}

/* A forced marker (the soft drain deadline): take every marker still queued,
 * in order, as if it were at the front, then catch up to current. */
__attribute__((noinline))
static void hcr_force_advance(march_actor_meta *meta, int64_t *a,
                              march_proc *self, int alive) {
    void *msgs[64]; uint32_t eps[64];
    int n;
    do {
        n = march_sched_take_markers(UINT32_MAX, msgs, eps, 64);
        for (int i = 0; i < n; i++) {
            atomic_fetch_sub_explicit(&g_hcr_markers_live, 1, memory_order_relaxed);
            hcr_advance(meta, a, self, eps[i], 1, alive);
        }
    } while (n == 64);
    if (meta->hcr_pending_epoch) {
        uint32_t p = meta->hcr_pending_epoch;
        meta->hcr_pending_epoch = 0;
        hcr_advance(meta, a, self, p, 1, alive);
    }
    uint32_t cur = march_epoch_current();
    if (atomic_load_explicit(&self->code_epoch, memory_order_relaxed) < cur)
        hcr_advance(meta, a, self, cur, 0, alive);
    atomic_fetch_add_explicit(&g_hcr_forced, 1, memory_order_relaxed);
}

/* At every message boundary, before the next receive.  Cheap when the actor
 * is at the current epoch (the steady state). */
static void hcr_boundary_slow(march_actor_meta *meta, int64_t *a,
                              march_proc *self, int alive);

static inline void hcr_boundary(march_actor_meta *meta, int64_t *a,
                                march_proc *self, int alive) {
    uint32_t cur = atomic_load_explicit(&self->code_epoch, memory_order_relaxed);
    if (!cur) return;
    if (cur >= march_epoch_current() && !meta->hcr_pending_epoch) return;
    hcr_boundary_slow(meta, a, self, alive);
}

__attribute__((noinline))
static void hcr_boundary_slow(march_actor_meta *meta, int64_t *a,
                              march_proc *self, int alive) {
    uint32_t cur;
    if (atomic_load_explicit(&self->epoch_holds, memory_order_relaxed) > 0) return;
    if (meta->hcr_pending_epoch) {
        uint32_t p = meta->hcr_pending_epoch;
        meta->hcr_pending_epoch = 0;
        hcr_advance(meta, a, self, p, 1, alive);
    }
    uint32_t lost = atomic_exchange_explicit(&meta->hcr_lost_epoch, 0,
                                             memory_order_acq_rel);
    if (lost) hcr_advance(meta, a, self, lost, 0, alive);
    cur = atomic_load_explicit(&self->code_epoch, memory_order_relaxed);
    if (cur < march_epoch_current()
            && atomic_load_explicit(&g_hcr_drain_active, memory_order_acquire)
            && hcr_soft_due(cur))
        hcr_force_advance(meta, a, self, alive);
}

__attribute__((noinline))
static void hcr_defer(march_actor_meta *meta, void *msg, uint32_t epoch,
                      int64_t conn, int64_t seq) {
    hcr_deferred *d = (hcr_deferred *)malloc(sizeof(*d));
    if (!d) { fputs("march: out of memory (hot-reload defer)\n", stderr); exit(1); }
    d->msg = msg; d->epoch = epoch; d->conn = conn; d->seq = seq; d->next = NULL;
    if (meta->hcr_def_tail) meta->hcr_def_tail->next = d; else meta->hcr_def_head = d;
    meta->hcr_def_tail = d;
    meta->hcr_def_n++;
    atomic_fetch_add_explicit(&g_hcr_deferred_n, 1, memory_order_relaxed);
}

/* The next deferred message, once the actor may run it (no holds). */
static int hcr_take_deferred(march_actor_meta *meta, march_proc *self,
                             void **msg, uint32_t *epoch,
                             int64_t *conn, int64_t *seq) {
    hcr_deferred *d = meta->hcr_def_head;
    if (!d || atomic_load_explicit(&self->epoch_holds, memory_order_relaxed) > 0)
        return 0;
    meta->hcr_def_head = d->next;
    if (!meta->hcr_def_head) meta->hcr_def_tail = NULL;
    meta->hcr_def_n--;
    *msg = d->msg; *epoch = d->epoch; *conn = d->conn; *seq = d->seq;
    free(d);
    return 1;
}

/* Returned as migrate_msg's None: an immortal cell no real message can be. */
static int64_t g_hcr_none_cell[3] __attribute__((aligned(16))) = {
    MARCH_RC_IMMORTAL, 0, 0 };

#define HCR_DISPATCH 0
#define HCR_CONSUMED 1

#define HCR_LINK_OK   0   /* *msgp is the converted message (ours) */
#define HCR_LINK_NONE 1   /* migrate_msg returned None; it consumed the input */
#define HCR_LINK_GONE 2   /* the link's version is not loaded; *msgp untouched */

/* Run one deploy's migrate_msg on *msgp inside that deploy's version frame,
 * after checking the ring slot still holds that deploy's version. */
static int hcr_msg_link(uint32_t slot, const hcr_mig *l, void **msgp) {
    uint32_t v;
    if (!march_dispatch_enter_version_frame(slot, (uint32_t)l->ring_idx, &v))
        return HCR_LINK_GONE;
    if (march_dispatch_epoch(slot, (uint32_t)l->ring_idx) != l->epoch) {
        march_dispatch_leave_unit(slot, v);
        return HCR_LINK_GONE;
    }
    void *out = l->msg_fn(*msgp, (void *)g_hcr_none_cell);
    march_dispatch_leave_unit(slot, v);
    if (out == (void *)g_hcr_none_cell) return HCR_LINK_NONE;
    *msgp = out;
    return HCR_LINK_OK;
}

/* Apply II.4.6's message rules to a dequeued user message stamped
 * [mepoch].  HCR_DISPATCH: dispatch *msgp (possibly converted) at the
 * actor's epoch; HCR_CONSUMED: deferred, or dropped. */
static int hcr_route_slow(march_actor_meta *meta, int64_t *a, march_proc *self,
                          void **msgp, uint32_t mepoch, int alive,
                          uint32_t slot, uint32_t cur, int64_t conn, int64_t seq);

/* The cold helpers above and hcr_route_slow are noinline on purpose: inlined
 * into actor_green_thread (an ASAN -O1 build does it) their locals -- the
 * forced marker's two 64-entry arrays among them -- grew the actor loop's
 * frame past a green thread's initial stack, so every actor paid a stack
 * growth for a path that runs once per deploy. */
static inline int hcr_route(march_actor_meta *meta, int64_t *a, march_proc *self,
                            void **msgp, uint32_t mepoch, int alive,
                            int64_t conn, int64_t seq) {
    uint32_t slot = meta->dispatch_name_id;
    uint32_t cur = atomic_load_explicit(&self->code_epoch, memory_order_relaxed);
    if (!slot || !cur || mepoch == cur) return HCR_DISPATCH;
    return hcr_route_slow(meta, a, self, msgp, mepoch, alive, slot, cur, conn, seq);
}

__attribute__((noinline))
static int hcr_route_slow(march_actor_meta *meta, int64_t *a, march_proc *self,
                          void **msgp, uint32_t mepoch, int alive,
                          uint32_t slot, uint32_t cur, int64_t conn, int64_t seq) {
    uint32_t mse = march_dispatch_msg_schema_epoch(slot);
    if (mepoch > cur) {
        /* D30: a sender that has already advanced, and a message type that
         * changed in between: this message is in a format the actor's code
         * cannot read.  Move now (the marker, when it comes, is a no-op). */
        if (mse <= cur || !hcr_log_msg_changes(slot, cur, mepoch))
            return HCR_DISPATCH;
        if (atomic_load_explicit(&self->epoch_holds, memory_order_relaxed) > 0) {
            hcr_defer(meta, *msgp, mepoch, conn, seq);
            return HCR_CONSUMED;
        }
        hcr_advance(meta, a, self, mepoch, 0, alive);
        atomic_fetch_add_explicit(&g_hcr_early, 1, memory_order_relaxed);
        cur = atomic_load_explicit(&self->code_epoch, memory_order_relaxed);
        if (mepoch >= cur) return HCR_DISPATCH;
    }
    /* An old-format message after the actor moved past one or more
     * message-type changes (D10, H6): convert it with each of those deploys'
     * migrate_msg in turn, oldest first, or drop it. */
    if (mse <= mepoch) return HCR_DISPATCH;
    hcr_mig mbuf[4], *m;
    int n = hcr_log_msg_chain(slot, mepoch, cur, mbuf, 4, &m);
    if (n == 0) return HCR_DISPATCH;
    char why[160];
    why[0] = 0;
    /* Every link must exist before any runs: a chain with a gap drops the
     * message without running conversions it could not finish. */
    for (int i = 0; i < n && !why[0]; i++)
        if (!m[i].msg_fn) {
            if (n == 1) snprintf(why, sizeof why, "old message format: no migrate_msg for it");
            else snprintf(why, sizeof why,
                          "old message format: no migrate_msg for it (message-type change %d of %d has none)",
                          i + 1, n);
        }
    /* Ownership: [msg] is always the one message we own.  A link consumes
     * its input and returns either a new message (now ours) or the None
     * cell (nothing left to own); a link we could not enter leaves [msg]
     * ours, to dispose below. */
    void *msg = *msgp;
    for (int i = 0; i < n && !why[0]; i++) {
        int r = hcr_msg_link(slot, &m[i], &msg);
        if (r == HCR_LINK_NONE) {
            if (m != mbuf) free(m);
            meta->hcr_dropped++;
            atomic_fetch_add_explicit(&g_hcr_drain_dropped, 1, memory_order_relaxed);
            if (n == 1) hcr_report_drop(conn, seq, "old message format: migrate_msg returned None");
            else {
                snprintf(why, sizeof why,
                         "old message format: migrate_msg returned None (link %d of %d)", i + 1, n);
                hcr_report_drop(conn, seq, why);
            }
            return HCR_CONSUMED;
        }
        if (r == HCR_LINK_GONE) {
            if (n == 1) snprintf(why, sizeof why, "old message format: no migrate_msg for it");
            else snprintf(why, sizeof why,
                          "old message format: no migrate_msg for it (link %d of %d is no longer loaded)",
                          i + 1, n);
        }
    }
    if (m != mbuf) free(m);
    if (!why[0]) {
        *msgp = msg;
        /* One converted message, however many links it took. */
        atomic_fetch_add_explicit(&g_hcr_converted, 1, memory_order_relaxed);
        return HCR_DISPATCH;
    }
    /* A missing or unloaded link: drop what we still own (the original, or
     * the last link's output) and count it. */
    march_actor_msg_dispose(msg);
    meta->hcr_dropped++;
    atomic_fetch_add_explicit(&g_hcr_drain_dropped, 1, memory_order_relaxed);
    hcr_report_drop(conn, seq, why);
    return HCR_CONSUMED;
}

/* The actor is dying: give back the pending marker's pin and dispose of the
 * deferred queue.  (The proc's own epoch pin is dropped at the reap.) */
__attribute__((noinline))
static void hcr_actor_exit(march_actor_meta *meta) {
    if (meta->hcr_pending_epoch) {
        march_epoch_unpin(meta->hcr_pending_epoch);
        meta->hcr_pending_epoch = 0;
    }
    atomic_store_explicit(&meta->hcr_lost_epoch, 0, memory_order_relaxed);
    hcr_deferred *d = meta->hcr_def_head;
    meta->hcr_def_head = meta->hcr_def_tail = NULL;
    meta->hcr_def_n = 0;
    while (d) {
        hcr_deferred *next = d->next;
        march_actor_msg_dispose(d->msg);
        free(d);
        d = next;
    }
    meta->hcr_dropped = 0;
}

/* ── on_stop (terminate) callbacks ─────────────────────────────────────
 * specs/lang/actors.md, "on_stop". One entry per actor TYPE that declares
 * `on_stop do ... end`, keyed by that type's dispatch closure — the value
 * lower_actor's spawn glue stores in word 2 of every record it allocates, so
 * a record identifies its type without any layout change. Registered from
 * the spawn glue (which a supervisor restart re-runs), before march_spawn
 * creates the record's metadata; looked up once, at a graceful death. A
 * handful of actor types per program at most, so a locked linear table. */
typedef struct { void *dispatch; void *on_stop; } march_on_stop_entry;
static march_on_stop_entry *g_on_stop_tbl = NULL;
static int g_on_stop_len = 0, g_on_stop_cap = 0;
static pthread_mutex_t g_on_stop_mu = PTHREAD_MUTEX_INITIALIZER;

void march_register_actor_on_stop(void *dispatch_clo, void *on_stop_clo) {
    pthread_mutex_lock(&g_on_stop_mu);
    for (int i = 0; i < g_on_stop_len; i++) {
        if (g_on_stop_tbl[i].dispatch == dispatch_clo) {
            pthread_mutex_unlock(&g_on_stop_mu);
            return;
        }
    }
    if (g_on_stop_len == g_on_stop_cap) {
        int ncap = g_on_stop_cap ? g_on_stop_cap * 2 : 8;
        march_on_stop_entry *n = realloc(g_on_stop_tbl, (size_t)ncap * sizeof *n);
        if (!n) {
            pthread_mutex_unlock(&g_on_stop_mu);
            fputs("march: out of memory registering an on_stop callback\n", stderr);
            exit(1);
        }
        g_on_stop_tbl = n;
        g_on_stop_cap = ncap;
    }
    g_on_stop_tbl[g_on_stop_len].dispatch = dispatch_clo;
    g_on_stop_tbl[g_on_stop_len].on_stop = on_stop_clo;
    g_on_stop_len++;
    pthread_mutex_unlock(&g_on_stop_mu);
}

static void *on_stop_lookup(void *dispatch_clo) {
    void *cb = NULL;
    pthread_mutex_lock(&g_on_stop_mu);
    for (int i = 0; i < g_on_stop_len; i++) {
        if (g_on_stop_tbl[i].dispatch == dispatch_clo) {
            cb = g_on_stop_tbl[i].on_stop;
            break;
        }
    }
    pthread_mutex_unlock(&g_on_stop_mu);
    return cb;
}

static int hcr_on_stop_slot(uint32_t dispatch_slot, uint32_t *out) {
    const char *name = march_dispatch_id_to_name(dispatch_slot);
    if (!name) return 0;
    size_t n = strlen(name);
    if (n <= 9 || strcmp(name + n - 9, "_dispatch") != 0) return 0;
    char *callback = malloc(n + 1);
    if (!callback) abort();
    memcpy(callback, name, n - 9);
    strcpy(callback + n - 9, "_on_stop");
    int found = march_dispatch_name_to_id(callback, out);
    free(callback);
    return found;
}

/* Run [actor]'s on_stop callback [clo] on its own green thread [self].
 *
 * A panic inside it is LOGGED and the death proceeds as if it had returned
 * (decided 2026-09-22, on OTP's terminate/2): the actor is dying anyway, and
 * a broken terminate must neither wedge a shutdown nor turn a NORMAL death
 * into a crash a supervisor would restart. So the callback gets its own crash
 * trap for its duration — for EVERY actor, not only supervised ones, whose
 * handler panics are otherwise process-fatal.
 *
 * The stop deadline is enforced from outside: march_actor_stop's waiter kills
 * the actor when it passes. A callback parked in `receive()` then leaves
 * through the actor loop's stop_jmp (march_actor_recv), which lands at
 * actor_green_thread's `stopped:` — still live below this frame — and that
 * path restores crash_jmp. */
/* Returns 1 when the callback panicked: it had moved the state fields out of
 * the record and never wrote them back, so they are no longer the record's
 * to release (actor_green_thread's state drop is skipped). */
static int actor_run_on_stop(march_proc *self, void *actor, void *clo,
                             void (*bare)(void *)) {
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    volatile int panicked = 0;
    jmp_buf on_stop_jmp;
    jmp_buf *saved_crash = self->crash_jmp;
    self->crash_jmp = &on_stop_jmp;
    if (_setjmp(on_stop_jmp) == 0) {
        /* Same closure convention (and the same immortal static closure) as
         * the dispatch call in actor_green_thread: fn(closure, actor). */
        typedef void (*on_stop_fn_t)(void *, void *);
        on_stop_fn_t fn = clo ? *(on_stop_fn_t *)((char *)clo + 16) : NULL;
        if (bare) bare(actor);
        else { march_incrc(clo); fn(clo, actor); }
    } else {
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        panicked = 1;
        const char *m = self->crash_message ? self->crash_message : "panic";
        size_t mlen = self->crash_message ? self->crash_message_len
                                          : sizeof("panic") - 1;
        fprintf(stderr, "march: actor on_stop callback failed (the actor still"
                " stops): panic: %.*s\n", (int)mlen, m);
        free(self->crash_message);
        self->crash_message = NULL;
        self->crash_message_len = 0;
    }
    self->crash_jmp = saved_crash;
    return panicked;
}

static void actor_answer_inspect(march_actor_meta *meta, march_proc *self,
                                 void *actor, void *request);

/* ocap phase 4: put the authority [meta] was spawned under in the running
 * green thread's slot (the actor's own proc), releasing whatever was there.
 * The proc inherits its activator's slot (sched_spawn_common), which is the
 * spawner's for an ordinary spawn but not for a supervised child, activated
 * by its supervisor's registration or by a restart on another thread; and a
 * stop trap's longjmp out of a handler skips the frames' restores. */
static void actor_install_auth(march_actor_meta *meta) {
    void **slot = march_sched_auth_slot();
    void *old = *slot;
    if (old == meta->auth) return;
    /* A non-NULL authority was made by a frame push, so the fast path's
     * "frames ever" flag is already set. */
    march_incrc(meta->auth);
    *slot = meta->auth;
    march_cap_release(old);
}

static void actor_green_thread(void *arg) {
    march_actor_meta *meta = (march_actor_meta *)arg;
    void *actor = meta->actor;
    int64_t *a = (int64_t *)actor;

    /* self is THIS green thread's own proc — march_sched_current() reads
     * tl_sched->current, which correctly names "whatever proc this OS
     * thread's scheduler is running right now" regardless of which OS
     * thread that happens to be (see march_proc.crash_jmp's doc comment
     * in march_scheduler.h for why the trap pointer lives on the proc,
     * not a _Thread_local — this scheduler steals procs across OS
     * threads, so a raw thread-local would go stale after a migration). */
    march_proc *self = march_sched_current();
    /* Publish the actor this proc is running, so `self` in a handler body can
     * find it (march_self, in march_scheduler.c). */
    if (self) self->actor = actor;
    actor_install_auth(meta);
    /* [meta] is this thread's own: activate_actor_green_thread took the
     * reference it holds, released by the meta_put on each exit below. */
    jmp_buf crash_jmp;
    jmp_buf *saved_jmp = self ? self->crash_jmp : NULL;
    /* Supervise-block children reach this function only after deferred spawn
     * registration has published meta->sup_pe and its restart slot.
     * Keep the locked snapshot so the trap decision is race-free and fixed
     * for this proc's lifetime. Ordinary march_spawn actors retain NULL and
     * therefore preserve process-fatal unsupervised panic semantics. */
    pthread_mutex_lock(&g_tbl_mu);
    int has_supervisor = meta->sup_pe != NULL;
    pthread_mutex_unlock(&g_tbl_mu);

    /* Every nested code frame is owned by the proc; a catcher restores this
     * immutable watermark, including refs that nested calls never released. */
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();

    /* The stop trap, for every actor: a nested `receive()` told to stop
     * lands here (march_actor_recv) and the actor dies the normal way.  The
     * setjmp is placed before the crash trap's so a longjmp from either
     * frame finds its own buffer; both restore their saved pointer on exit. */
    jmp_buf stop_jmp;
    jmp_buf *saved_stop = self ? self->stop_jmp : NULL;
    /* Set when the stop trap fires (the longjmp left a handler or on_stop
     * mid-flight) or when on_stop panicked: either way the state fields were
     * moved into that frame's locals, so they are not the record's to
     * release at `stopped`. Volatile because longjmp must preserve writes
     * made after setjmp (C17 7.13.2.1p3). */
    volatile int stopped_in_handler = 0;
    if (self) self->stop_jmp = &stop_jmp;
    if (self && _setjmp(stop_jmp) != 0) {
        stopped_in_handler = 1;
        tl_dying_actor_pid = -1;   /* set for the unwind by march_actor_recv */
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        goto stopped;
    }
    if (has_supervisor && self) {
        /* Only a supervised child gets crash-isolated — an unsupervised
         * actor's panic keeps today's exit(1) behavior (see march_panic). */
        self->crash_jmp = &crash_jmp;
        self->death_jmp = &crash_jmp;
    }
    if (has_supervisor && self && _setjmp(crash_jmp) != 0) {
        /* march_panic longjmp'd here instead of exit(1)-ing the process.
         * do_actor_death mirrors what march_kill would have done, and
         * (since this actor has a supervisor) triggers a restart — kill/
         * crash-notify parity with the interpreter's kill = crash_actor. */
        self->crash_jmp = saved_jmp;
        self->death_jmp = NULL;
        self->stop_jmp = saved_stop;
        tl_dying_actor_pid = -1;   /* set for the unwind by march_panic */
        /* A reply channel this actor held, released by the unwind, its death
         * or the restart it triggers, reports "actor died" (Open calls). */
        int64_t saved_dying = tl_dying_actor_pid;
        tl_dying_actor_pid = self->pid;

        /* Release the code-version pin the longjmp jumped over, BEFORE
         * do_actor_death and the restart it triggers run.  A hot-reload
         * actor's dispatch is bracketed by march_dispatch_enter /
         * march_dispatch_leave, which hold a refs count on one ring slot so
         * a concurrent publish cannot dlclose the code being executed.  A
         * panic out of the middle of that handler skips the leave, leaving
         * refs permanently above zero: that version's slot can never be
         * reclaimed, and a crash-looping hot-reload actor burns one slot per
         * crash until the ring is exhausted.  Unlike an ordinary leak this
         * one is not reachable-and-forgotten memory — it is a live counter
         * that blocks a runtime mechanism, so it is repaired here rather
         * than accepted.
         *
         * dispatch_pinned is the "the leave never ran" flag: a panic can
         * also longjmp here from OUTSIDE the dispatch call (e.g. out of a
         * migrate_fn), and a non-hot-reload actor never pins at all.
         *
         * Not repaired here: the message itself.  The dispatch function
         * owns and consumes msg, and a longjmp out of its middle leaves no
         * way to know whether it already did — so msg is leaked on this
         * path rather than risking a double free.
         *
         * Nothing else needs undoing: this loop deliberately no longer
         * clobbers the actor's refcount around a dispatch (see the "NO RC
         * CLOBBER HERE" comment below for why that is load-bearing), so a
         * crash cannot leave a[0] lying about its owner count.  Before that
         * clobber was removed, this longjmp also skipped its `a[0] =
         * saved_rc` restore, which left a live multiply-owned record
         * claiming a single owner — the next drop by any other owner freed
         * it, and the damage surfaced as an EXC_BAD_ACCESS inside an
         * unrelated malloc.  test/native/actor_crash_rc_restore.march pins
         * that a crash leaves the refcount untouched, so reintroducing a
         * clobber here fails a test instead of corrupting a heap. */
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);

        char *crash_message = self->crash_message;
        size_t crash_message_len = self->crash_message_len;
        self->crash_message = NULL;
        self->crash_message_len = 0;
        do_actor_death(actor, MARCH_DEATH_CRASH,
                       crash_message ? crash_message : "panic",
                       crash_message ? crash_message_len : sizeof("panic") - 1);
        tl_dying_actor_pid = saved_dying;
        free(crash_message);
        /* Unpublish this proc (release, paired with the acquire loads in
         * march_send / march_actor_call / do_actor_death / mailbox_size /
         * set_mbox_limit).  EXITED, not NULL: see green_thread's comment. */
        atomic_store_explicit(&meta->green_thread, MARCH_GT_EXITED,
                              memory_order_release);
        /* A dead actor keeps no pending marker or deferred message. */
        hcr_actor_exit(meta);
        /* The live actor's own reference (taken in march_spawn_common):
         * nothing on this thread touches the record after this. */
        march_decrc(actor);
        meta_put(meta);   /* this thread's; nothing here touches it after */
        return;
    }

    /* `init`'s state may be older than this proc's epoch (see
     * hcr_catch_up_init_state): migrate it before anything reads it. */
    if (self && actor_alive_load(actor)) hcr_catch_up_init_state(meta, a, self);

    while (actor_alive_load(actor)) {  /* while alive */
        /* Graceful shutdown (march_actor_stop): keep serving the queue, but
         * stop taking new work and leave once the queue is empty or the
         * deadline passes. Checked HERE, at the top of the iteration, rather
         * than in the recv path, so an actor that was mid-handler when stop
         * arrived finishes that handler and then drains the rest.
         *
         * An actor parked in recv with an empty mailbox never reaches this
         * check at all -- march_actor_stop's request_stop wakes it, recv
         * returns MARCH_RECV_NO_MSG, and the loop breaks below into the same
         * normal death. Same outcome, one iteration earlier. */
        if (self && atomic_load_explicit(&meta->draining, memory_order_acquire)) {
            int64_t deadline = atomic_load_explicit(&meta->drain_deadline_ms,
                                                    memory_order_relaxed);
            /* A claimed-but-not-yet-armed stop means march_actor_stop is still
             * stopping this actor's CHILDREN, and it yields while doing so, so
             * this loop really does get to run in that window. Exiting here
             * would be wrong twice over: the queue this stop exists to drain
             * would be discarded on an empty-mailbox check that has not been
             * asked for yet, and do_actor_death could free the actor struct
             * that the teardown loop is still reading child pids out of.
             * Keep serving until the deadline is armed. */
            if (deadline == MARCH_DRAIN_NOT_ARMED) {
                /* fall through to the normal receive below */
            } else if (march_sched_mbox_count(self) == 0) {
                break;
            } else if (deadline >= 0 && march_now_ms() >= deadline) {
                if (getenv("MARCH_SUP_TRACE"))
                    fprintf(stderr, "march: drain deadline reached, %lld message(s)"
                            " discarded\n", (long long)march_sched_mbox_count(self));
                break;
            }
        }
        /* The epoch model's per-boundary work: a pending marker whose holds
         * are gone, a lost marker, a soft drain deadline (see hcr_boundary).
         * Only for procs that pin an epoch (actor procs always do). */
        if (self) {
            hcr_boundary(meta, a, self, (int)actor_alive_load(actor));
            /* A hold-next-spawn flag (march_sched_hold_next_spawn) is bound
             * to the spawn that follows it in the same handler; one that
             * outlived its handler (a panic between the two) is dropped
             * here rather than seeding a later, unrelated spawn. */
            atomic_store_explicit(&self->hold_next_spawn, 0, memory_order_relaxed);
        }

        /* Deferred newer-format messages replay first, in order, once the
         * actor has advanced and holds nothing (hcr_route). */
        void *msg;
        uint32_t msg_epoch = 0;
        int is_marker = 0;
        int64_t msg_conn = 0, msg_seq = 0;   /* delivery origin (follow-up 1) */
        if (!(self && hcr_take_deferred(meta, self, &msg, &msg_epoch, &msg_conn, &msg_seq))) {
            /* A supervisor's child-pid words may be written by a restart on
             * another thread only while it waits here (sup_slot_busy). */
            sup_slots_go_idle(actor, meta);
            msg = march_sched_recv_actor_ex(&msg_epoch, &is_marker, &msg_conn, &msg_seq);
            sup_slots_go_busy(meta);
            if (msg == MARCH_RECV_NO_MSG) break;  /* woken without message (killed) */
        }

        /* An epoch marker (II.4.6): everything ahead of it ran at this
         * actor's old epoch; advance (or, held, remember it). */
        if (is_marker) {
            if (self)
                hcr_on_marker(meta, a, self, msg_epoch,
                              (int)actor_alive_load(actor));
            else
                hcr_marker_dtor(msg, msg_epoch);
            march_sched_tick();
            continue;
        }

        /* ── Phase 5 legacy: a MARCH_MIGRATE_TAG user message ──────────────
         * (march_actor_broadcast_migrate / march_actor_inject_migrate_msg;
         * deploys use epoch markers instead).  Checked BEFORE the alive gate
         * so the message is always freed.  Gated on dispatch_name_id (only
         * hot-reload actors are targeted, and a regular actor's user message
         * whose word 1 happens to equal the tag is never misread) and on
         * IS_HEAP_PTR (zero-arg constructors arrive as NULL, unary scalar
         * ones as odd tagged values; a real migrate message is malloc'd). */
        if (meta->dispatch_name_id
                && IS_HEAP_PTR(msg)
                && ((int64_t *)msg)[1] == MARCH_MIGRATE_TAG) {
            march_migrate_msg_t *mm = (march_migrate_msg_t *)msg;
            if (mm->migrate_fn && actor_alive_load(actor))
                a[4] = (int64_t)(uintptr_t)mm->migrate_fn((void *)(uintptr_t)a[4]);
            migrate_msg_free(mm);
            march_sched_tick();
            continue;
        }

        if (!actor_alive_load(actor)) {
            call_msg_lost(msg, CALLERR_ACTOR_DIED);
            march_decrc(msg);
            break;
        }

        /* An inspect request (Actor.inspect_state): answered here, between
         * handlers, on the actor's own thread; never dispatched.  One header
         * load and a compare per message (receive side only). */
        if (IS_HEAP_PTR(msg) && ((march_hdr *)msg)->tag == MARCH_SYS_INSPECT_TAG) {
            actor_answer_inspect(meta, self, actor, msg);
            march_sched_tick();
            continue;
        }

        /* The epoch model's message rules (early advance, deferral,
         * migrate_msg, drop). */
        if (self && hcr_route(meta, a, self, &msg, msg_epoch, 1, msg_conn, msg_seq) == HCR_CONSUMED) {
            march_sched_tick();
            continue;
        }

        /* Actor-event tracing (march_trace.h): this actor's own proc, one
         * relaxed load per message, a never-taken branch while no session
         * names it.  Before the dispatch, which consumes the message. */
        if (__builtin_expect(self && atomic_load_explicit(&self->trace_mask,
                                                          memory_order_relaxed) != 0, 0))
            march_trace_ev_received(self, msg);

        /* A call message reaches its handler: from here the reply-ref it
         * carries answers for the call (reply, abandon, or its free). */
        call_msg_received(msg);

        uint32_t tbl_version = 0;

        /* NO RC CLOBBER HERE — deliberately, and load-bearing.
         *
         * This loop used to bracket the dispatch call with
         *     int64_t saved_rc = a[0];
         *     a[0] = 1;              // "FBIP: force RC=1 for in-place reuse"
         *     ...dispatch...
         *     a[0] = saved_rc;
         * to defeat the RC==1 uniqueness check that llvm_emit's generic
         * EReuse path used to apply to the handler's state write-back.
         *
         * That is a use-after-free generator, and the codegen no longer needs
         * it. Two independent reasons it must stay gone:
         *
         * 1. It is not needed. llvm_emit.ml's EReuse arm special-cases actor
         *    structs ([Repr.is_actor_struct_type], gated structurally on field
         *    0 being "$d_dispatch") and ALWAYS mutates the actor in place — no
         *    RC load, no branch, no fresh alloc. Nothing in the emitted
         *    handler reads a[0] at all.
         *
         * 2. It is unsafe. a[0] is the actor record's refcount, shared with
         *    every other thread via the atomic march_incrc/march_decrc. The
         *    plain stores above are not atomic with those, and worse, they
         *    LIE: while the window is open every other thread sees rc == 1.
         *    A concurrent march_incrc is then silently lost by the blind
         *    `a[0] = saved_rc` restore, and — the fatal one — a concurrent
         *    march_decrc observes prev == 1 and FREES an actor record that
         *    still has other live owners.
         *
         *    Observed, not theorized (bench/actors/spawn_churn.march, which
         *    registers each churned actor under a name before killing it):
         *    an actor opened this window with a true rc of 4 on one scheduler
         *    thread while another thread's decrc saw the forced 1 and freed
         *    the record. The registry's forward table (march_vault_set incrc's
         *    the stored actor, so a registered actor's rc is > 1 by
         *    construction) was left pointing at freed memory, and the
         *    subsequent registry_retire_actor read a garbage refcount out of
         *    the reallocated block: "RC underflow (rc was
         *    -6899412650951359789)", SIGBUS, or SIGTRAP, on ~20% of runs.
         *    Single-scheduler runs never failed, because main and the actor's
         *    green thread cannot then overlap.
         *
         * If a future actor lowering ever reintroduces an RC-conditional
         * reuse of the actor record, fix it in llvm_emit by keeping the
         * unconditional in-place store — do NOT reintroduce a refcount lie
         * here. There is no way to make it safe: the window has to publish a
         * false rc to a word other threads are concurrently RMW'ing. */

        if (meta->dispatch_name_id) {
            /* Hot-reload actor: the dispatch fn is a bare 2-arg function
             * Counter_dispatch(actor, msg) — NOT a closure wrapper.
             * Call it directly without a closure env arg. */
            typedef void (*dispatch_fn_t)(void *, void *);
            /* D33: this actor's own epoch selects the version, the same rule
             * every compiled boundary call uses. */
            void *fn_raw = march_dispatch_enter_unit(meta->dispatch_name_id,
                                                     &tbl_version);
            dispatch_fn_t dispatch_fn;
            memcpy(&dispatch_fn, &fn_raw, sizeof(dispatch_fn));
            dispatch_fn(actor, msg);
        } else {
            /* Regular actor: indirect via closure wrapper (3-arg: closure, actor, msg).
             *
             * RC contract: a[2] is a LONG-LIVED reference held by the actor's
             * own fields, called once per inbound message for the actor's
             * entire lifetime — never transferred per-call, matching
             * march_signal_drain's watcher contract (see its comment) rather
             * than the map/fold builtins' transfer-once-consume-once one.
             * If this closure wrapper ever captured a free variable,
             * insert_apply_fn_clo_drop (lib/tir/perceus.ml) would make it
             * release its $clo reference on the FIRST message and every
             * later message would dispatch through freed memory.
             * march_incrc(closure) would balance that per-call drop the same
             * way march_signal_drain's incrc does.
             *
             * CONFIRMED UNREACHABLE today, not just defensive: a[2] is always
             * populated by lower_actor.ml's spawn function via
             * EAlloc(Name_Actor, [AVar dispatch_fn_ptr_var, ...]), where
             * dispatch_fn_ptr_var references dispatch_fn — a fn_def declared
             * at the SAME top level as the spawn function, never nested
             * inside another function's scope. A top-level function
             * referenced as a value can have no free variables to capture by
             * construction (it isn't a lift_lambda-produced closure at all),
             * so insert_apply_fn_clo_drop's fv-extraction guard can never
             * fire for it — there is no drop for this incrc to balance.
             * Natively it doesn't even reach this incrc as a real
             * allocation: a top-level function materialized as a value is
             * exactly llvm_emit.ml's [intern_static_closure] shape, so a[2]
             * is the immortal `@Name_dispatch$static_clo` global, on which
             * march_incrc is unconditionally a no-op by design (see
             * MARCH_RC_IMMORTAL).
             *
             * Left in place as cheap (IS_HEAP_PTR-guarded, one branch)
             * defense-in-depth against a FUTURE actor-lowering change that
             * introduces genuine closures over local scope (e.g. a
             * parameterized/nested actor definition) — if that ever happens,
             * this comment is the pointer back to why it matters, rather
             * than requiring the bug to be rediscovered from a crash. */
            typedef void (*closure_fn_t)(void *, void *, void *);
            char *closure = (char *)(uintptr_t)a[2];
            closure_fn_t fn = *(closure_fn_t *)(closure + 16);
            march_incrc(closure);
            fn((void *)(uintptr_t)a[2], actor, msg);
        }

        if (meta->dispatch_name_id) {
            march_dispatch_leave_unit(meta->dispatch_name_id, tbl_version);
        }

        march_sched_tick();
    }

    /* on_stop: the loop left because a graceful stop finished its drain —
     * still alive, draining, with the deadline armed and not yet passed. Not
     * after a kill (the actor is no longer alive), not at scheduler shutdown
     * (not draining), and not once the deadline has gone: the stopper is
     * about to kill it, so the callback would only race that. */
    if (self && actor_alive_load(actor)
            && atomic_load_explicit(&meta->draining, memory_order_acquire)) {
        int64_t deadline = atomic_load_explicit(&meta->drain_deadline_ms,
                                                memory_order_relaxed);
        if (deadline != MARCH_DRAIN_NOT_ARMED
                && (deadline < 0 || march_now_ms() < deadline)) {
            void *cb = on_stop_lookup((void *)(uintptr_t)a[2]);
            void (*bare_stop)(void *) = NULL;
            uint32_t stop_version = 0;
            void *stop_pin = meta->dispatch_name_id
                ? march_dispatch_enter_unit(meta->dispatch_name_id, &stop_version) : NULL;
            if (stop_pin)
                bare_stop = march_dispatch_on_stop(meta->dispatch_name_id, stop_version);
            uint32_t callback_slot = 0, callback_version = 0;
            void *callback_pin = hcr_on_stop_slot(meta->dispatch_name_id, &callback_slot)
                ? march_dispatch_enter_unit(callback_slot, &callback_version) : NULL;
            if (callback_pin) memcpy(&bare_stop, &callback_pin, sizeof(bare_stop));
            if (cb || bare_stop) {
                /* Consume the stop request that woke this loop. It is a
                 * sticky flag on the proc, so left set it would make the
                 * callback's first blocking receive — a `receive()`, or the
                 * reply wait inside an Actor.call used to flush somewhere —
                 * return "stop" at once instead of blocking until the
                 * deadline. Cleared FIRST and liveness re-checked AFTER: a
                 * kill (the deadline, or anyone's kill) that lands in
                 * between re-sets the flag and is seen here or by the
                 * callback's next receive, never lost. */
                atomic_store_explicit(&self->stop_requested, 0,
                                      memory_order_seq_cst);
                actor_install_auth(meta);
                if (actor_alive_load(actor)
                        && actor_run_on_stop(self, actor, cb, bare_stop))
                    stopped_in_handler = 1;
            }
            if (callback_pin) march_dispatch_leave_unit(callback_slot, callback_version);
            if (stop_pin) march_dispatch_leave_unit(meta->dispatch_name_id, stop_version);
        }
    }

    /* The loop has exited (actor killed, or woken without a message at
     * scheduler shutdown -- from its own receive, or from a `receive()`
     * nested in a handler, which longjmp's to `stopped`) and this proc is
     * about to die and be freed by sched_loop.  Clear the meta handle so
     * march_kill / march_send observe NULL instead of waking or enqueueing
     * on a freed proc (use-after-free). */
stopped:
    if (self) { self->death_jmp = NULL; self->crash_jmp = saved_jmp; self->stop_jmp = saved_stop; }
    do_actor_death(actor, MARCH_DEATH_NORMAL, NULL, 0);
    /* Same as the crash-trap exit above. */
    atomic_store_explicit(&meta->green_thread, MARCH_GT_EXITED,
                          memory_order_release);
    hcr_actor_exit(meta);
    /* Release the state: the record's last reference frees it shallowly, so
     * its heap state fields are released here, by the compiled per-actor
     * function registered alongside the closure drops under the code
     * pointer of field 0 (the dispatch function's closure value).  Only on
     * a clean loop exit, where the record owns every field; a crash, a stop
     * taken inside a handler, or a panicking on_stop leaks them as before.
     * See specs/progress/2026-10-06-killed-actor-state-leak.md. */
    if (!stopped_in_handler) {
        void *dispatch = (void *)(uintptr_t)a[2];
        march_clo_drop_fn drop = IS_HEAP_PTR(dispatch)
            ? clo_drop_lookup(*(void **)((char *)dispatch + 16)) : NULL;
        if (drop) {
            /* A reply channel kept in the state is released here because
             * the actor died (Open calls, reply_ref_freed). */
            int64_t saved_dying = tl_dying_actor_pid;
            tl_dying_actor_pid = self ? self->pid : -1;
            drop(actor);
            tl_dying_actor_pid = saved_dying;
        }
    }
    /* The live actor's own reference (taken in march_spawn_common). */
    march_decrc(actor);
    meta_put(meta);
}

/* The compiled `receive()` builtin: a blocking mailbox pop from user code,
 * i.e. from INSIDE a handler (the dispatch loop uses march_sched_recv_user
 * directly).  MARCH_RECV_NO_MSG means "you were told to stop" (kill, or the
 * shutdown endgame); it must never reach user code, which would match on
 * the static sentinel and drop it.  An actor lands on its loop's death path
 * through stop_jmp; a task or main simply ends this green thread. */
static void inspect_reply(void *request, void *result);
static void *mk_err_cstr(const char *msg);

void *march_actor_recv(void) {
    void *msg = march_sched_recv();
    /* An inspect request popped by a receive INSIDE a handler: the actor's
     * state fields are moved out mid-handler, so it cannot be rendered now.
     * Answer "busy" at once (the inspector reports it as a timeout) and keep
     * receiving: user code never sees the request. */
    while (msg != MARCH_RECV_NO_MSG && IS_HEAP_PTR(msg)
            && ((march_hdr *)msg)->tag == MARCH_SYS_INSPECT_TAG) {
        inspect_reply(msg, mk_err_cstr("busy"));
        msg = march_sched_recv();
    }
    /* Epoch markers are invisible here (the scheduler skips them and leaves
     * them queued for the actor loop).  A legacy MARCH_MIGRATE_TAG message
     * belongs to the actor loop too and must not reach user code as a
     * value: drop it (it moves no epoch). */
    while (msg != MARCH_RECV_NO_MSG && IS_HEAP_PTR(msg)
            && ((int64_t *)msg)[1] == MARCH_MIGRATE_TAG) {
        migrate_msg_free(msg);
        msg = march_sched_recv();
    }
    if (msg != MARCH_RECV_NO_MSG) {
        call_msg_received(msg);   /* user code holds the call message now */
        return msg;
    }
    march_proc *p = march_sched_current();
    if (p && p->stop_jmp) {
        /* A reply channel a pad releases reports "actor died". */
        if (march_unwind_pads) tl_dying_actor_pid = p->pid;
        march_unwind_jump(p->stop_jmp);
    }
    /* A task stopped by a hard drain deadline completes its Task handle as
     * cancelled rather than just ending its green thread (follow-up 4). */
    march_sched_cancel_point();
    march_sched_exit();
    return MARCH_RECV_NO_MSG;   /* not reached */
}

/* ── Public actor API ────────────────────────────────────────────── */

/* Task 16 (with a Critical fix-up — see the review that produced this
 * comment): serializes ONLY the small handful of shared supervisor fields
 * touched by concurrent crashes — march_restart_budget_ok's sup_restart_ts
 * realloc, march_supervisor_notify's child->crash_streak/last_crash_ms
 * read-modify-write, and sup_meta->delayed_batch_pending. Supervision is
 * control-plane — restarts are rare relative to steady-state message
 * traffic — so a single global mutex here is deliberately simple rather
 * than per-supervisor.
 *
 * LEAF-LOCK CONTRACT — load-bearing, not a style choice: g_supervise_mu
 * must NEVER be held across do_actor_death, march_respawn_child, or any
 * call into a March closure (a supervisor's spawn_clo, a cleanup callback,
 * anything reachable from user code). Every critical section under this
 * mutex must be a short, self-contained read/write of plain C fields with
 * no possibility of the calling green thread yielding (no swapcontext) or
 * re-entering march_supervisor_notify while the lock is held.
 *
 * This contract exists because an earlier version of this mutex (held
 * across the restart-strategy dispatch) was a live deadlock: the restart
 * strategies call do_actor_death (budget-exhaustion kills the supervisor;
 * one_for_all kills live siblings before respawning), and do_actor_death
 * calls march_supervisor_notify AGAIN when the actor being killed is
 * itself supervised (nested supervision — a real, tested configuration) —
 * on the SAME thread, into the SAME non-recursive mutex. do_actor_death
 * also runs arbitrary March cleanup closures; any cleanup that calls
 * kill() on any supervised actor hit the identical self-deadlock. Worse,
 * march_respawn_child's spawn_clo call and any cleanup closure are
 * compiled March code that can yield on cooperative preemption —
 * swapcontext with the mutex held either re-dispatches another crashing
 * actor onto the SAME OS thread (relock deadlock) or migrates this green
 * thread to a DIFFERENT OS thread, so the eventual unlock happens from a
 * non-owner thread (undefined behavior; the mutex ends up permanently
 * wedged either way). Every current use below is a leaf: no do_actor_death,
 * no march_respawn_child, no March closure ever runs while g_supervise_mu
 * is held.
 *
 * PRE-EXISTING HAZARD this closes (was never safe before Task 16 either):
 * do_actor_death calls march_supervisor_notify with no lock held, and
 * do_actor_death can run on the crashing actor's own scheduler thread (the
 * crash trap in actor_green_thread) or on any foreign thread (march_kill
 * from an evloop) — so two children of the SAME supervisor crashing
 * concurrently on different threads could run march_restart_budget_ok's
 * sup_restart_ts realloc concurrently, which is heap corruption. Task 16
 * added child->crash_streak/last_crash_ms writes to that same
 * unsynchronized surface, which is why closing the race landed here.
 *
 * Lock ordering: g_supervise_mu is OUTER, g_tbl_mu is INNER wherever both
 * are used in the same call chain — but per the leaf-lock contract above,
 * nothing that itself takes g_tbl_mu (find_or_create_meta,
 * march_respawn_child) ever runs while g_supervise_mu is held, so in
 * practice the two mutexes are never nested at all. */
static pthread_mutex_t g_supervise_mu = PTHREAD_MUTEX_INITIALIZER;

/* Returns 1 (and appends `now` to sup_meta's restart history) if a restart
 * is currently permitted under its max_restarts-within-window budget;
 * returns 0 (budget exceeded — caller must crash the supervisor itself)
 * otherwise. Mirrors the identical window-check inlined in all three of
 * eval.ml's one_for_one_restart / one_for_all_restart / rest_for_one_restart. */
static int march_restart_budget_ok(march_actor_meta *sup_meta) {
    /* Task 14: march_now_ms() is CLOCK_MONOTONIC-backed (see its definition
     * in march_scheduler.c), unlike gettimeofday's wall clock, which an NTP
     * step or manual clock change can jump backward or forward — either
     * direction corrupts this budget: a backward step makes `now -
     * sup_restart_ts[i]` go negative (never prunes old entries, so the
     * budget can never refill), and a forward step silently discards recent
     * restarts as "outside the window" too early, letting a crash loop
     * through the budget it exists to stop. */
    double now = (double)march_now_ms() / 1000.0;
    double window = (double)sup_meta->supervisor_window_secs;
    /* Task 16 fix-up (Critical 1/2): g_supervise_mu is a LEAF lock — see its
     * declaration comment. This is its only remaining use in the restart
     * path: it protects the sup_restart_ts realloc against two children of
     * the same supervisor crashing concurrently on different threads (the
     * original motivation for the mutex). No user code (no do_actor_death,
     * no march_respawn_child, no March closure) runs under it. */
    pthread_mutex_lock(&g_supervise_mu);
    int kept = 0;
    for (int i = 0; i < sup_meta->sup_restart_len; i++) {
        if (now - sup_meta->sup_restart_ts[i] < window) {
            sup_meta->sup_restart_ts[kept++] = sup_meta->sup_restart_ts[i];
        }
    }
    sup_meta->sup_restart_len = kept;
    if (kept >= sup_meta->supervisor_max_restarts) {
        pthread_mutex_unlock(&g_supervise_mu);
        return 0;
    }
    sup_meta->sup_restart_ts = realloc(sup_meta->sup_restart_ts,
                                        (size_t)(kept + 1) * sizeof(double));
    sup_meta->sup_restart_ts[kept] = now;
    sup_meta->sup_restart_len = kept + 1;
    pthread_mutex_unlock(&g_supervise_mu);
    return 1;
}

/* Spawn a fresh replacement for sup_children[child_idx], link it to the
 * supervisor in that SAME slot (never appends — march_actor_register_child
 * is only for a child's initial spawn), inherit the crashed child's
 * epoch+1 (matching eval.ml spawn_child_actor's stale-capability-detection
 * inheritance), and write the new pid_index into the supervisor's state. */
/* Restart policy encoding, shared with lower_actor.ml's restart_type_int and
 * Ast.restart_type: 0 permanent, 1 transient, 2 temporary. */
#define MARCH_RESTART_PERMANENT 0
#define MARCH_RESTART_TRANSIENT 1
#define MARCH_RESTART_TEMPORARY 2

/* Should a child with policy [restart_type] be brought back after dying for
 * [reason]?  The whole table, in one place, because it is consulted from two
 * unrelated sites (march_supervisor_notify's filter and the batch strategies'
 * respawn loops) and they must not drift:
 *
 *   policy      CRASH   KILLED   NORMAL
 *   permanent   yes     yes      no
 *   transient   yes     no       no
 *   temporary   no      no       no
 *
 * NOTE March's `permanent` is deliberately NOT OTP's: OTP restarts a permanent
 * child even on a normal exit, while do_actor_death has always guarded the
 * notify with `reason != MARCH_DEATH_NORMAL`. Matching OTP here would silently
 * change every supervise block ever written. See
 * specs/2026-09-08-supervise-child-spec-design.md §4. */
static int march_child_should_restart(int32_t restart_type,
                                      march_death_reason reason) {
    if (reason == MARCH_DEATH_NORMAL) return 0;
    switch (restart_type) {
        case MARCH_RESTART_TRANSIENT: return reason == MARCH_DEATH_CRASH;
        case MARCH_RESTART_TEMPORARY: return 0;
        default:                      return 1;   /* permanent */
    }
}

/* The reason [meta] died, as the restart filter should see it. An unset
 * terminal_reason reads as CRASH on purpose: an unknown reason must restart a
 * permanent child (today's behaviour) rather than silently retire it. */
static march_death_reason march_meta_death_reason(march_actor_meta *meta) {
    march_pid_entry *pe = meta ? meta->pe : NULL;
    if (!pe || !atomic_load_explicit(&pe->terminal_set, memory_order_acquire))
        return MARCH_DEATH_CRASH;
    return pe->terminal_reason;
}

/* [supervisor] is the supervisor's record and [sup_meta] its meta, both
 * pinned by the caller (meta_pin) for the whole restart: the spawn closure
 * below is March code, so this can switch threads and wait. */
static void *march_respawn_child(void *supervisor, march_actor_meta *sup_meta, int child_idx) {
    march_sup_child *child = &sup_meta->sup_children[child_idx];
    int64_t old_pid_index = sup_child_pid(sup_meta, child_idx);
    /* The dead incarnation's TOMBSTONE, not its meta (which is freed once its
     * death is processed): the epoch is all the replacement needs from it,
     * and the tombstone is never freed.  Only THIS supervisor's restarts
     * write this slot's epochs, so a relaxed read suffices. */
    march_pid_entry *old_pe = pid_entry(old_pid_index);
    int64_t inherited_epoch = old_pe ? atomic_load_explicit(&old_pe->epoch,
                                             memory_order_relaxed) + 1 : 0;

    /* spawn_clo is a March closure cell (offset-16 word = $clo_wrap function
     * pointer), NOT a raw C function pointer — see march_sup_child's field
     * comment. The cell is always a ZERO-ARG thunk — the static
     * <ActorName>_spawn reference for a child without `init` arguments, or a
     * lifted lambda that calls <ActorName>_spawn with the captured arguments
     * (D24) — so its wrapper's only parameter is the closure cell itself
     * (contrast the 2-arg cleanup-closure convention in do_actor_death, whose
     * underlying function is Unit -> Unit). */
    typedef void *(*spawn_clo_fn_t)(void *);
    void **clo_fields = (void **)((char *)child->spawn_clo + 16);
    spawn_clo_fn_t fn_ptr = (spawn_clo_fn_t)(*clo_fields);
    /* Every apply function drops the closure it is handed (Perceus's
     * callee-side $clo release), and this cell is called on EVERY respawn of
     * the slot, so keep our reference: without the inc the first respawn
     * frees the cell and the second is a use-after-free.  For the static
     * <Actor>_spawn reference a non-capturing child passes, IS_HEAP_PTR
     * makes this a no-op, exactly as the drop is.  (A heap closure arrives
     * here when the child has `init` arguments — lower_actor.ml's respawn
     * thunk, D24 — and in a --test build when the child is itself a
     * supervisor whose spawn glue carries capabilities; see cap_passing.ml.) */
    march_incrc(child->spawn_clo);
    /* ocap phase 4: the replacement's `init` and its whole life run under
     * the slot's FIRST spawn's authority (march_sup_child.first_auth), not
     * under whatever is in force on this thread.  The thunk is March code
     * that can switch green threads; the slot belongs to this proc, so the
     * accessor in march_cap_enter/restore finds it again wherever it runs.
     *
     * A panic in the replacement's `init` skips the restore, deliberately
     * left so: march_panic either exits the process (no crash trap: the
     * dying child's own trap is already disarmed, as is main's) or longjmps
     * to the trap of the supervised actor that ran this restart (a kill from
     * its handler), which then dies.  Either way the proc whose slot holds
     * first_auth never runs March code again: its reap releases the slot,
     * and only [auth_saved]'s one reference leaks, once per such double
     * fault.  A replacement of that actor installs its own meta->auth
     * (actor_install_auth), so nothing runs under the stale slot. */
    void *auth_saved = march_cap_enter(child->first_auth);
    void *raw = fn_ptr(child->spawn_clo);
    void *new_child = march_spawn_supervised(raw);
    march_cap_restore(auth_saved);

    /* Take what the dead incarnation stashed on this slot (its names;
     * stash_child_for_restart). */
    pthread_mutex_lock(&g_supervise_mu);
    char **names = child->pending_names;
    int    n_names = child->pending_name_count;
    child->pending_names = NULL;
    child->pending_name_count = 0;
    pthread_mutex_unlock(&g_supervise_mu);

    /* From here to the activation nothing switches (registry_reserve_name is
     * plain C under leaf locks), so one critical section covers new_meta.
     * The child is not activated yet, so nothing but a kill by pid can end
     * it meanwhile, and then the activation below simply finds it dead. */
    march_reclaim_enter();
    march_actor_meta *new_meta = find_meta(new_child);
    if (new_meta) {
        pthread_mutex_lock(&g_tbl_mu);
        __atomic_store_n(&new_meta->sup_child_index, child_idx, __ATOMIC_RELAXED);
        __atomic_store_n(&new_meta->sup_pe, sup_meta->pe, __ATOMIC_RELEASE);
        atomic_store_explicit(&new_meta->pe->epoch, inherited_epoch,
                              memory_order_release);
        pthread_mutex_unlock(&g_tbl_mu);
        __atomic_store_n(&child->cur_pid, pe_pid_or_0(new_meta->pe),
                         __ATOMIC_RELEASE);
    }

    /* Task 6: carry the crashed incarnation's registered names forward onto
     * the replacement.  The registry's normal "first live claim wins" rule
     * (march_actor_register's, applied by registry_reserve_name and again by
     * registry_publish_names) decides each name individually: if nothing else claimed it while this
     * child was down, the replacement gets it, indistinguishable from the
     * crashed incarnation having held it the whole time; if some OTHER live
     * actor registered that exact name during the gap (a real race, however
     * unlikely inside a restart window), the reservation fails and that name
     * is deliberately DROPPED here rather than stolen back — the name
     * legitimately belongs to whoever holds it now, the same "first live
     * claim wins" rule that governs every other registration. Not logged:
     * this is not an error, just the registry's normal contract playing out. */
    /* Reserved here, published after the activation: see
     * registry_reserve_name.  A name not reserved is NULLed out so the
     * publish skips it. */
    for (int i = 0; i < n_names; i++) {
        void *key = march_string_lit(names[i], (int64_t)strlen(names[i]));
        if (!new_meta || !registry_reserve_name(key, new_child, new_meta)) {
            free(names[i]);
            names[i] = NULL;
        }
        march_decrc(key);   /* release our own ref from march_string_lit */
    }

    /* Publication above is complete before this proc can run and install its
     * supervised panic trap. */
    if (new_meta) activate_actor_green_thread(new_meta);

    /* Only now can whereis resolve the names to the replacement: its green
     * thread exists, so a send by name is delivered. */
    if (new_meta && n_names > 0)
        registry_publish_names(new_child, new_meta, names, n_names);
    march_reclaim_exit();
    for (int i = 0; i < n_names; i++) free(names[i]);
    free(names);

    /* Only now does the supervisor's state name the replacement.  Until the
     * activation above, a send to it found no green thread and was dropped
     * (march_send's MARCH_SEND_DEAD), so a reader of the state word (the
     * supervisor's handlers, Actor.get_field) could see a live pid whose
     * mailbox silently ate its messages. */
    if (new_meta) sup_slot_publish(supervisor, sup_meta, child_idx);

    return new_child;
}

/* one_for_one: only the crashed child is respawned; siblings untouched.
 * Mirrors eval.ml:1588-1637. */
static void march_one_for_one_restart(void *supervisor, march_actor_meta *sup_meta, int child_idx) {
    if (child_idx < 0 || child_idx >= sup_meta->sup_num_children) return;
    if (!march_restart_budget_ok(sup_meta)) {
        do_actor_death(supervisor, MARCH_DEATH_CRASH,
                       "restart intensity exceeded",
                       sizeof("restart intensity exceeded") - 1);
        return;
    }
    march_respawn_child(supervisor, sup_meta, child_idx);
}

/* one_for_all: every child is killed and respawned when any one crashes.
 * Mirrors eval.ml:1640-1687. child_idx (which one originally crashed) is
 * unused here — ALL children are affected identically. */
static void march_one_for_all_restart(void *supervisor, march_actor_meta *sup_meta, int child_idx) {
    (void)child_idx;
    if (!march_restart_budget_ok(sup_meta)) {
        do_actor_death(supervisor, MARCH_DEATH_CRASH,
                       "restart intensity exceeded",
                       sizeof("restart intensity exceeded") - 1);
        return;
    }
    int n = sup_meta->sup_num_children;
    if (n == 0) return;
    meta_pin live_children[n];
    for (int i = 0; i < n; i++) {
        int64_t stored_pid_index = sup_child_pid(sup_meta, i);
        /* Pinned by pid: a live child's meta and a counted reference to its
         * record, so neither can be freed across the kills below.  The
         * originally-crashed child is already dead at this point (Task 4's
         * do_actor_death ran on it before calling march_supervisor_notify),
         * so it pins as nothing and is only respawned (not double-killed) in
         * the loop below. */
        live_children[i] = meta_pin_pe(pid_entry(stored_pid_index));
        if (live_children[i].m) {
            /* Task 6, round-1 review fix: stash this sibling's registered
             * names BEFORE clearing sup_pe below — we already know for
             * certain it's about to be killed and respawned (the budget check
             * above already passed), but do_actor_death's own stash is gated
             * on sup_pe, which the next line clears purely to suppress a
             * recursive notify. See stash_child_for_restart's comment. */
            stash_child_for_restart(live_children[i].m, sup_meta, i);
            pthread_mutex_lock(&g_tbl_mu);
            __atomic_store_n(&live_children[i].m->sup_pe, NULL, __ATOMIC_RELEASE);
            pthread_mutex_unlock(&g_tbl_mu);
        }
    }
    for (int i = 0; i < n; i++) {
        if (live_children[i].m)
            do_actor_death(live_children[i].actor, MARCH_DEATH_KILLED, NULL, 0);
        meta_unpin(live_children[i]);
    }
    for (int i = 0; i < n; i++) {
        /* A `temporary` sibling swept up by this batch is killed like any
         * other, but must NOT come back — the kill above is internal
         * machinery, the respawn here is the actual restart decision. Missing
         * this is invisible to every single-child test: the child resurrects
         * only when a SIBLING crashes. */
        if (sup_meta->sup_children[i].restart_type == MARCH_RESTART_TEMPORARY)
            continue;
        march_respawn_child(supervisor, sup_meta, i);
    }
}

/* rest_for_one: the crashed child and every child declared AFTER it (in
 * sup_children array order, which matches sc_order — Task 3's field
 * injection walks sc.sc_fields in declaration order) are killed and
 * respawned; earlier siblings are untouched. Mirrors eval.ml:1691-1761. */
static void march_rest_for_one_restart(void *supervisor, march_actor_meta *sup_meta, int child_idx) {
    if (child_idx < 0 || child_idx >= sup_meta->sup_num_children) return;
    if (!march_restart_budget_ok(sup_meta)) {
        do_actor_death(supervisor, MARCH_DEATH_CRASH,
                       "restart intensity exceeded",
                       sizeof("restart intensity exceeded") - 1);
        return;
    }
    int n = sup_meta->sup_num_children;
    meta_pin live_children[n];
    for (int i = 0; i < n; i++) live_children[i] = (meta_pin){ NULL, NULL };
    for (int i = child_idx + 1; i < n; i++) {
        int64_t stored_pid_index = sup_child_pid(sup_meta, i);
        live_children[i] = meta_pin_pe(pid_entry(stored_pid_index));
        if (live_children[i].m) {
            /* See march_one_for_all_restart's identical comment — same
             * fix, same reasoning: stash before clearing sup_pe, since
             * do_actor_death's own stash won't see it set by the time it
             * runs for this sibling. */
            stash_child_for_restart(live_children[i].m, sup_meta, i);
            pthread_mutex_lock(&g_tbl_mu);
            __atomic_store_n(&live_children[i].m->sup_pe, NULL, __ATOMIC_RELEASE);
            pthread_mutex_unlock(&g_tbl_mu);
        }
    }
    for (int i = child_idx + 1; i < n; i++) {
        if (live_children[i].m)
            do_actor_death(live_children[i].actor, MARCH_DEATH_KILLED, NULL, 0);
        meta_unpin(live_children[i]);
    }
    for (int i = child_idx; i < n; i++) {
        /* See march_one_for_all_restart's identical skip. */
        if (sup_meta->sup_children[i].restart_type == MARCH_RESTART_TEMPORARY)
            continue;
        march_respawn_child(supervisor, sup_meta, i);
    }
}

typedef struct {
    int64_t sup_pid_index;  /* incarnation-precise identity; see sup_still_live */
    int     child_idx;
    int     strategy;       /* 0/1/2 — mirrors supervisor_strategy */
    int64_t not_before_ms;
} march_delayed_restart;

/* Incarnation-precise liveness of a restart's supervisor, which the caller
 * has pinned (so [sup_meta] is valid memory whatever happened meanwhile).
 * The supervisor is live exactly while its meta is still linked, which its
 * tombstone's `live` field says without touching the record: the death claim
 * clears it under g_tbl_mu.  This replaces two older probes that could be
 * fooled: march_is_alive(supervisor), an ADDRESS probe that a reused address
 * reads as alive (and that dereferenced a possibly-freed record), and an
 * address-keyed find_meta, which could resolve to a newer actor's meta.
 * See specs/progress/2026-08-16-delayed-restart-incarnation-precise.md. */
static int sup_still_live(march_actor_meta *sup_meta) {
    return atomic_load_explicit(&sup_meta->pe->live, memory_order_acquire)
           == sup_meta;
}

/* Runs on its own dedicated green thread (spawned by march_supervisor_notify
 * below), never on the crashing actor's scheduler thread. Parks until the
 * backoff deadline, then re-validates the supervisor is still alive before
 * running the (possibly budget-gated) restart strategy.
 *
 * Critical 1/2 fix-up: g_supervise_mu is never held across
 * march_one_for_one_restart/march_one_for_all_restart/march_rest_for_one_
 * restart, which run March closures (march_respawn_child's spawn_clo) and
 * can call do_actor_death (budget exhaustion, one_for_all's sibling kills)
 * — see g_supervise_mu's leaf-lock contract above march_restart_budget_ok.
 *
 * Review round 3 fix-up (found while validating round 2's widening fix,
 * under MARCH_NUM_SCHEDULERS>1 — this codebase's default, true OS-thread
 * parallelism across actors): an earlier version of this function cleared
 * delayed_batch_pending BEFORE calling the strategy, then called it with
 * the lock released. That opened a real window: a DIFFERENT child crashing
 * on another OS thread, between the clear and the strategy call actually
 * finishing, would see delayed_batch_pending already 0 and — for a
 * first-time (streak==1) crash — take the synchronous immediate-restart
 * path itself, launching a SECOND, fully concurrent, unsynchronized
 * march_one_for_all_restart/march_rest_for_one_restart racing this one.
 * The race itself is established by code-level argument (the window is
 * real and reachable, independent of any specific empirical outcome); the
 * uncaught-panic crashes observed while chasing it down were confounded
 * with a separate, pre-existing bug (see
 * specs/todos/2026-08-12-supervised-child-registration-race.md) that also
 * needs true parallelism to trigger, so they aren't offered as a clean
 * reproduction of THIS race specifically — MARCH_NUM_SCHEDULERS=1 making
 * the crashes disappear is consistent with either bug being the cause,
 * since both require real OS-thread concurrency.
 *
 * Fixed by keeping delayed_batch_pending SET for the entire in-flight
 * duration of the strategy call (batch strategies only), not just up to
 * the moment it starts, and looping: after each strategy call returns,
 * re-check whether any crash was DROPPED (skip_due_to_pending) while the
 * strategy was running — such a crash can only arrive as a drop, never as
 * a competing restart, because the flag never went false during that
 * window. If so, some child was not covered by the pass that just ran, so
 * loop and restart again (no additional delay: the point of backoff is
 * per-crash pacing, already served by the original park). Only once a
 * pass completes with no further drops is the flag finally cleared.
 * one_for_one needs none of this — a dead slot cannot crash again, so
 * there is only ever the one child_idx to restart, no pending flag, and
 * no race to close.
 *
 * Round-3 correction: checking only "did pending_min_child_idx get
 * LOWER" (round 2's original absorb condition) undercounts drops. A
 * sibling at index >= the idx this pass is about to use — e.g. a
 * freshly-respawned incarnation from an EARLIER pass of this SAME
 * in-flight restart, crashing again before the flag is cleared — is
 * dropped via skip_due_to_pending exactly like a lower-index one, but
 * widening pending_min_child_idx against it is a no-op (it's already <=
 * the new index), so the old min-idx-only check saw no change and cleared
 * the flag, stranding that incarnation dead forever — the identical
 * symptom class round 2 fixed, just at same/higher indexes instead of
 * lower ones. sup_meta->pending_drop_count (incremented on EVERY drop,
 * not just ones that lower the min) is what the loop actually compares
 * now: snapshot it before the pass, and after the pass, in the same
 * critical section that would otherwise clear the flag, re-run if it
 * advanced (using whatever pending_min_child_idx reads at that point —
 * the widening logic for the index itself is unchanged). */
static void delayed_restart_thread(void *arg) {
    march_delayed_restart *dr = (march_delayed_restart *)arg;
    while (march_now_ms() < dr->not_before_ms)
        march_sched_park_self_until(dr->not_before_ms);
    int64_t sup_pid_index = dr->sup_pid_index;
    int child_idx = dr->child_idx, strategy = dr->strategy;
    free(dr);
    /* Resolve the supervisor by pid index, never by its (possibly reused)
     * record address, and pin it: the strategies below run March code and
     * can switch threads.  A supervisor that died during the backoff pins as
     * nothing, and the restart is simply dropped with it (its meta, and any
     * flag left set on it, is freed with the supervisor). */
    meta_pin sup = meta_pin_pe(pid_entry(sup_pid_index));
    if (!sup.m) return;
    march_actor_meta *sup_meta = sup.m;
    void *supervisor = sup.actor;

    if (strategy == 0) {
        march_one_for_one_restart(supervisor, sup_meta, child_idx);
        meta_unpin(sup);
        return;
    }

    for (;;) {
        /* Minor 1 (TOCTOU): re-check liveness on every pass, not just the
         * first — the supervisor can die while an earlier pass's strategy
         * call was running. */
        pthread_mutex_lock(&g_supervise_mu);
        int alive = sup_still_live(sup_meta);
        int idx = sup_meta->pending_min_child_idx;
        int64_t drops_before = sup_meta->pending_drop_count;
        pthread_mutex_unlock(&g_supervise_mu);
        if (!alive) break;

        switch (strategy) {
            case 1: march_one_for_all_restart(supervisor, sup_meta, idx); break;
            case 2: march_rest_for_one_restart(supervisor, sup_meta, idx); break;
            default: break;
        }
        if (strategy != 1 && strategy != 2) break;

        /* delayed_batch_pending is STILL SET here — any crash that arrived
         * while the strategy call above was running could only be DROPPED
         * (skip_due_to_pending) and bump pending_drop_count, never start a
         * competing restart of its own. Comparing pending_drop_count
         * (round 3) rather than just pending_min_child_idx (round 2) is
         * required: a drop at an index >= idx widens nothing (the min-idx
         * check alone would see no change and wrongly conclude nothing
         * happened), but it's still a real drop of a child that this pass
         * did not cover — the SAME incarnation this pass may have just
         * respawned, if it crashed again before we get here. Any advance
         * means loop again, using whatever pending_min_child_idx reads now
         * (the widening logic for the index is unchanged from round 2). */
        pthread_mutex_lock(&g_supervise_mu);
        if (sup_meta->pending_drop_count != drops_before) {
            pthread_mutex_unlock(&g_supervise_mu);
            continue;
        }
        sup_meta->delayed_batch_pending = 0;
        pthread_mutex_unlock(&g_supervise_mu);
        break;
    }
    meta_unpin(sup);
}

/* Task 16: exponential backoff with jitter on repeat crashes of the same
 * child slot. The FIRST crash of a slot (crash_streak becomes 1) keeps the
 * pre-Task-16 synchronous, zero-delay restart exactly — this is what keeps
 * every existing supervision golden (examples/supervision_strategies.march,
 * the native supervision tests) byte-identical, since they each crash a
 * given child once. Only a REPEAT crash (streak > 1) takes the delayed
 * green-thread path, delaying the whole batch (one_for_all/rest_for_one
 * included) by the crashed child's streak delay.
 *
 * Important 2 fix-up: for the batch strategies (one_for_all/rest_for_one),
 * sup_meta->delayed_batch_pending prevents a SECOND batch restart —
 * synchronous or delayed — from being scheduled while one is already
 * pending. Without this, a delayed batch restart for child A racing an
 * intervening synchronous (first-crash) restart for child B would let the
 * later-firing one re-kill the freshly-respawned children from the earlier
 * one and double-charge the restart budget. An intervening crash (of
 * either child) while a batch restart is pending simply waits — for
 * one_for_all the pending restart already covers every child regardless.
 * For rest_for_one that is NOT automatically true: its restart window is
 * [child_idx, n), so an intervening crash of a LOWER-index sibling would be
 * silently outside that window and left dead forever (nothing else will
 * ever crash it again to trigger a fresh restart). sup_meta->
 * pending_min_child_idx tracks the lowest index that crashed during the
 * pending window (seeded from the index that claimed the flag, then only
 * ever lowered) and delayed_restart_thread uses it — not the original
 * claimant's own index — as the child_idx it hands to the strategy, so the
 * eventual restart widens down to cover every child that crashed in the
 * window. one_for_one is exempt from all of this — a dead slot cannot
 * crash again, so there is no batch to double and no widening needed. */
/* [sup] is the crashed child's supervisor, pinned by the caller (see
 * do_actor_death) for as long as this runs: the synchronous strategies below
 * run March code and can switch threads. */
static void march_supervisor_notify(meta_pin sup, march_actor_meta *crashed_meta) {
    march_actor_meta *sup_meta = sup.m;
    void *supervisor = sup.actor;
    int child_idx = crashed_meta->sup_child_index;
    if (child_idx < 0 || child_idx >= sup_meta->sup_num_children) return;
    march_sup_child *child = &sup_meta->sup_children[child_idx];

    /* Per-child restart policy (specs/2026-09-08-supervise-child-spec-design.md).
     * Placed HERE, before the g_supervise_mu section below, on purpose: that
     * section does the crash_streak read-modify-write that feeds the restart
     * budget, and a death that will not restart must charge nothing. Filtering
     * after it would let a program that retires N `temporary` children walk a
     * perfectly healthy supervisor toward its max_restarts ceiling. */
    if (!march_child_should_restart(child->restart_type,
                                    march_meta_death_reason(crashed_meta))) {
        if (getenv("MARCH_SUP_TRACE"))
            fprintf(stderr, "march: supervisor child=%d retired"
                    " (restart_type=%d, reason=%d) -- not restarting\n",
                    child_idx, (int)child->restart_type,
                    (int)march_meta_death_reason(crashed_meta));
        return;
    }

    int strategy = sup_meta->supervisor_strategy;
    int is_batch = (strategy == 1 || strategy == 2);

    /* Leaf-lock section: streak/last_crash_ms read-modify-write, the
     * pending-batch check, and (if this crash is the one that will own the
     * delayed restart) claiming delayed_batch_pending — all decided
     * atomically in ONE critical section so two children racing into
     * streak>1 concurrently can't both see "not pending" and both schedule
     * a batch restart. No user code runs here. */
    int64_t now;
    int32_t streak;
    int skip_due_to_pending, claimed_batch, claimed_sync_batch = 0;
    int64_t drops_before = 0;
    pthread_mutex_lock(&g_supervise_mu);
    now = march_now_ms();
    int64_t window_ms = (int64_t)sup_meta->supervisor_window_secs * 1000;
    if (child->last_crash_ms != 0 && now - child->last_crash_ms > window_ms)
        child->crash_streak = 0;           /* survived a full window: healed */
    child->crash_streak++;
    child->last_crash_ms = now;
    streak = child->crash_streak;
    skip_due_to_pending = is_batch && (sup_meta->delayed_batch_pending
                                       || sup_meta->batch_restart_in_flight);
    claimed_batch = 0;
    if (skip_due_to_pending) {
        /* Review round 2 fix: this crash is being dropped (no restart of
         * its own — the pending batch restart will cover it), but for
         * rest_for_one that pending restart's window only reaches down to
         * pending_min_child_idx. Widen it (never narrow) so this child
         * isn't left outside the eventual restart's [idx, n) range. */
        if (child_idx < sup_meta->pending_min_child_idx)
            sup_meta->pending_min_child_idx = child_idx;
        /* Review round 3 fix: EVERY drop counts here, regardless of
         * whether it widened pending_min_child_idx — delayed_restart_
         * thread's absorb loop needs to know a drop happened even when
         * child_idx >= the current min (e.g. a freshly-respawned sibling
         * from an earlier in-flight pass crashing again), since that drop
         * still leaves a child uncovered by the pass that's using the
         * unchanged min. See pending_drop_count's field comment. */
        sup_meta->pending_drop_count++;
    } else if (is_batch && streak > 1) {
        sup_meta->delayed_batch_pending = 1;
        sup_meta->pending_min_child_idx = child_idx;
        claimed_batch = 1;
    } else if (is_batch) {
        /* streak == 1: this crash will take the synchronous delay==0 path
         * below. Claim the in-flight marker HERE, inside the same critical
         * section that decided we are not skipping, so a sibling's
         * first crash arriving on another thread sees it and is deflected
         * into skip_due_to_pending (widening pending_min_child_idx and
         * counting the drop) exactly as it would be for a delayed restart.
         * drops_before is snapshotted in this SAME critical section, not
         * after the unlock, so a sibling deflected in the gap between the
         * unlock and the first strategy call is still absorbed. */
        sup_meta->batch_restart_in_flight = 1;
        sup_meta->pending_min_child_idx = child_idx;
        drops_before = sup_meta->pending_drop_count;
        claimed_sync_batch = 1;
    }
    int64_t delay = 0;
    if (streak > 1) {
        /* Same curve as ever, with the three constants now read from the
         * supervise block (Ast.default_backoff keeps them at 25 / 5000 / 25
         * when no `backoff` clause is written, so every existing program and
         * every supervision golden sees identical delays). Defensive
         * fallbacks: a meta registered before this field existed, or by a C
         * caller that passed nothing, reads 0 here. */
        int64_t base = sup_meta->backoff_base_ms > 0 ? sup_meta->backoff_base_ms : 25;
        int64_t cap  = sup_meta->backoff_cap_ms >= base ? sup_meta->backoff_cap_ms : 5000;
        int64_t jitter_pct = sup_meta->backoff_jitter_pct;
        if (jitter_pct < 0 || jitter_pct > 100) jitter_pct = 25;
        int shift = streak > 8 ? 7 : streak - 1;
        delay = base << shift;             /* 50,100,...,3200 at base 25 */
        if (delay > cap || delay < 0) delay = cap;
        /* +/-jitter_pct of the delay, seeded off a process-wide counter —
         * Math.random is not available here and rand() is process-global
         * anyway; a weak LCG is plenty for de-synchronizing a crash-storm's
         * retries. jitter_pct 0 disables it (the span below collapses to 0,
         * and `s % 1` is 0, so delay is left exactly on the curve). */
        static _Atomic uint32_t jitter_seed = 0x9E3779B9u;
        int64_t half_span = delay * jitter_pct / 100;   /* the +/- radius */
        uint32_t s = atomic_fetch_add_explicit(&jitter_seed, 0x9E3779B9u,
                                               memory_order_relaxed);
        s ^= s >> 16; s *= 0x45d9f3bu; s ^= s >> 16;
        delay += (int64_t)(s % (uint32_t)(2 * half_span + 1)) - half_span;
    }
    if (getenv("MARCH_SUP_TRACE"))
        fprintf(stderr, "march: supervisor backoff child=%d streak=%d delay_ms=%lld%s\n",
                child_idx, streak, (long long)delay,
                skip_due_to_pending
                    ? " (batch restart already pending, skipped)" : "");
    /* The unlock sits AFTER the trace line, not right after the decision
     * above, so trace lines from racing siblings come out in the order the
     * lock decided them: a claimant's line always precedes the line of the
     * sibling it deflected. Printed after the unlock, the deflected thread
     * could win the race to stderr and invert them, which made
     * test/native/supervisor_deflected_crash_absorbed flaky on CI. The delay
     * arithmetic above is lock-free and cheap; the stderr write under the
     * leaf lock only happens with MARCH_SUP_TRACE set. */
    pthread_mutex_unlock(&g_supervise_mu);

    if (skip_due_to_pending) return;

    /* Test seam (specs/todos/2026-08-17-supervision-race-test-seam.md, option
     * 2): MARCH_SUP_TEST_STALL_MS, read once, widens the gap between the
     * leaf-lock release above and the strategy call below from "a few
     * instructions" to a window a second OS thread can reliably land a
     * sibling crash inside. That is the interleaving the in-flight marker +
     * absorb loop exist for, and the only way to force it by construction
     * rather than by luck; test/native/supervisor_deflected_crash_absorbed
     * runs under it. Unset (the default) costs one cached getenv and nothing
     * else. Only the synchronous batch path stalls: a delayed restart already
     * has its backoff window, and a non-batch strategy has no marker to race. */
    if (claimed_sync_batch) {
        static _Atomic int stall_ms = -1;
        int ms = atomic_load_explicit(&stall_ms, memory_order_relaxed);
        if (ms < 0) {
            const char *e = getenv("MARCH_SUP_TEST_STALL_MS");
            ms = e ? atoi(e) : 0;
            if (ms < 0) ms = 0;
            atomic_store_explicit(&stall_ms, ms, memory_order_relaxed);
        }
        if (ms > 0) {
            /* Yield, don't sleep: a blocking usleep would pin this OS worker,
             * and a sibling whose crash is queued on THIS worker's run queue
             * would then only run after the stall — the exact opposite of
             * the interleaving the seam exists to force. Yielding keeps the
             * worker serving other green threads (the sibling included)
             * while this one loiters between the unlock and the strategy. */
            int64_t deadline = march_now_ms() + ms;
            while (march_now_ms() < deadline) {
                if (march_sched_current()) march_sched_yield();
                else usleep(1000);
            }
        }
    }

    if (delay == 0) {
        /* The first pass is unconditional and at child_idx, exactly as the
         * pre-fix code was — that is what keeps the single-crash supervision
         * goldens byte-identical. Everything below only engages when a
         * sibling was actually deflected mid-flight (pending_drop_count
         * advanced), which no golden does. */
        int idx = child_idx;
        for (;;) {
            switch (strategy) { /* today's immediate path */
                case 0: march_one_for_one_restart(supervisor, sup_meta, idx); break;
                case 1: march_one_for_all_restart(supervisor, sup_meta, idx); break;
                case 2: march_rest_for_one_restart(supervisor, sup_meta, idx); break;
                default: break;
            }
            if (!claimed_sync_batch) return;
            /* Absorb loop, mirroring delayed_restart_thread's. batch_restart_
             * in_flight is STILL SET here, so any sibling crash that landed
             * while the strategy above was running could only be DROPPED
             * (skip_due_to_pending), never start a competing restart — but a
             * drop performs no restart of its own, and NOTHING else will ever
             * crash that slot again to trigger one. The synchronous path has
             * no delayed_restart_thread to absorb those drops on its behalf,
             * so it must do it here or trade the race for a permanently dead
             * child. Two distinct ways a drop is left uncovered by the pass
             * that just ran:
             *   - rest_for_one's window is [idx, n): a deflected sibling at a
             *     LOWER index is outside it entirely (this is exactly the
             *     hazard pending_min_child_idx exists for on the delayed
             *     path);
             *   - either batch strategy: a slot this pass already respawned
             *     can crash again before we get here. That drop does not
             *     lower pending_min_child_idx, which is why the condition is
             *     pending_drop_count (round 3's correction), not the min.
             * Only once a pass completes with no further drops is the marker
             * cleared. No extra delay is introduced: streak==1 has none. */
            pthread_mutex_lock(&g_supervise_mu);
            if (sup_meta->pending_drop_count != drops_before) {
                drops_before = sup_meta->pending_drop_count;
                idx = sup_meta->pending_min_child_idx;
                /* The strategy can kill the SUPERVISOR (restart-intensity
                 * exhaustion -> do_actor_death), so re-check liveness before
                 * looping, as delayed_restart_thread does. If it died we
                 * return leaving the marker SET — same deliberate reasoning
                 * as there: clearing it on an orphaned meta would let some
                 * later crash of a child still pointing at this dead
                 * supervisor run a strategy against it. */
                /* Incarnation-precise, like delayed_restart_thread's
                 * recheck: sup_meta is pinned, and it is live exactly while
                 * it is still linked. */
                int alive = sup_still_live(sup_meta);
                pthread_mutex_unlock(&g_supervise_mu);
                if (!alive) return;
                continue;
            }
            sup_meta->batch_restart_in_flight = 0;
            pthread_mutex_unlock(&g_supervise_mu);
            return;
        }
    }
    march_delayed_restart *dr = malloc(sizeof *dr);
    if (!dr) {
        if (getenv("MARCH_SUP_TRACE"))
            fprintf(stderr,
                    "march: supervisor backoff child=%d streak=%d delay_ms=%lld"
                    " -- malloc failed, restart ABANDONED%s\n",
                    child_idx, streak, (long long)delay,
                    claimed_batch
                        ? " (any lower-index siblings that crashed and were"
                          " skipped while this batch restart was pending are"
                          " dropped along with it -- they stay dead until a"
                          " future crash schedules a new restart covering"
                          " their index)"
                        : "");
        /* Minor 2 aside: if this crash claimed delayed_batch_pending above
         * but the restart never actually gets scheduled, nothing would ever
         * clear the flag (delayed_restart_thread, the only clearer, never
         * runs) — every future crash of this supervisor's other children
         * would see skip_due_to_pending forever and the supervisor would
         * stop healing entirely. Roll the claim back so a later crash can
         * retry.
         *
         * Low (review round 2): between this crash claiming
         * delayed_batch_pending (in the earlier, now-released critical
         * section) and this rollback, some OTHER child could have crashed,
         * observed skip_due_to_pending, been dropped (no restart of its
         * own), and widened pending_min_child_idx down to its index — all
         * on the assumption that THIS crash's now-failing restart would
         * cover it. Rolling back loses that widening along with the flag,
         * so that child is stranded dead until some later crash (of any
         * child, anywhere at or below its index) schedules a fresh restart.
         * Under sustained OOM this is already a supervisor in serious
         * trouble; a full fix would mean re-deriving and re-dispatching for
         * every child crashed during the doomed window, which is not a
         * one-line change — documented here and in the trace above rather
         * than implemented, since OOM-at-malloc(sizeof(a few words)) is an
         * extreme, already-degraded scenario. */
        if (claimed_batch || claimed_sync_batch) {
            /* claimed_sync_batch cannot actually reach here today (it is only
             * ever set when streak == 1, which forces delay == 0 and returns
             * above), but rolling it back alongside claimed_batch keeps the
             * two claims symmetric: a stuck marker would silently disable
             * this supervisor's healing forever. */
            pthread_mutex_lock(&g_supervise_mu);
            sup_meta->delayed_batch_pending = 0;
            sup_meta->batch_restart_in_flight = 0;
            pthread_mutex_unlock(&g_supervise_mu);
        }
        return;
    }
    /* -1 for a supervisor not spawned yet (its child crashed during the
     * spawn glue): pid_entry(-1) is NULL, and the restart is dropped. */
    dr->sup_pid_index = pe_pid(sup_meta->pe);
    dr->child_idx = child_idx;
    dr->strategy = strategy;
    dr->not_before_ms = now + delay;
    /* D11: a restart runs the NEW code -- the current epoch, not the
     * epoch of whichever proc noticed the death. */
    march_sched_spawn_current(delayed_restart_thread, dr);
}

static void dispose_monitor_down(void *down) {
    if (!IS_HEAP_PTR(down)) return;
    int64_t *fields = (int64_t *)((char *)down + 16);
    void *target = (void *)(uintptr_t)fields[1];
    void *reason = (void *)(uintptr_t)fields[2];
    if (IS_HEAP_PTR(reason)
            && ((march_hdr *)reason)->tag == MARCH_DOWN_CRASH_TAG) {
        int64_t *reason_fields = (int64_t *)((char *)reason + 16);
        march_decrc((void *)(uintptr_t)reason_fields[0]);
    }
    march_decrc(reason);
    march_decrc(target);
    march_decrc(down);
}

static void deliver_monitor_down(void *watcher, int64_t mon_ref, void *target,
                                 march_death_reason reason,
                                 const char *message, size_t message_len) {
    /* A cheap early out (the watcher is dead or never spawned).  The decisive
     * check is repeated under g_tbl_mu below. */
    march_reclaim_enter();
    march_actor_meta *early = find_meta(watcher);
    int no_watcher = !early || !meta_gt(early);
    march_reclaim_exit();
    if (no_watcher) return;

    void *reason_value = march_alloc(reason == MARCH_DEATH_CRASH ? 24 : 16);
    ((march_hdr *)reason_value)->tag =
        reason == MARCH_DEATH_KILLED ? MARCH_DOWN_KILLED_TAG
      : reason == MARCH_DEATH_CRASH  ? MARCH_DOWN_CRASH_TAG
                                     : MARCH_DOWN_NORMAL_TAG;
    if (reason == MARCH_DEATH_CRASH) {
        const char *text = message ? message : "panic";
        size_t text_len = message ? message_len : sizeof("panic") - 1;
        int64_t *reason_fields = (int64_t *)((char *)reason_value + 16);
        reason_fields[0] = (int64_t)(uintptr_t)
            march_string_lit(text, (int64_t)text_len);
    }

    /* Down owns the target Pid and reason. Scalar fields use the uniform
     * tagged-slot encoding expected by generated boxed-pattern code. */
    void *down = march_alloc(40);
    ((march_hdr *)down)->tag = MARCH_DOWN_TAG;
    int64_t *down_fields = (int64_t *)((char *)down + 16);
    down_fields[0] = (mon_ref << 1) | 1;
    march_incrc(target);
    down_fields[1] = (int64_t)(uintptr_t)target;
    down_fields[2] = (int64_t)(uintptr_t)reason_value;

    /* Actor terminal ownership is claimed under g_tbl_mu (the death claim
     * unlinks the meta there) before the backing green thread reaches
     * PROC_DEAD. Scheduler-level liveness alone can therefore accept a Down
     * after the watcher is already logically dead. So the watcher is
     * resolved, and delivery decided, in the same g_tbl_mu critical section
     * as do_actor_death's claim: if delivery wins, the watcher was live at
     * enqueue ownership; if death wins, find_meta misses and the Down is
     * disposed locally. march_sched_send_control releases the mailbox lock
     * before waking and does not call a message disposer, so this lock order
     * has no inverse.  The meta and gt are resolved and used inside the
     * critical section. */
    int send_result = MARCH_SEND_DEAD;
    march_reclaim_enter();
    pthread_mutex_lock(&g_tbl_mu);
    march_actor_meta *watcher_meta = find_meta(watcher);
    march_proc *gt = watcher_meta ? meta_gt(watcher_meta) : NULL;
    if (gt && actor_alive_load(watcher))
        send_result = march_sched_send_control(gt, down);
    pthread_mutex_unlock(&g_tbl_mu);
    march_reclaim_exit();

    if (send_result != MARCH_SEND_OK)
        dispose_monitor_down(down);
}

/* The death claim, and the meta's unlink.  Caller holds g_tbl_mu and has
 * checked that [actor] is alive and [meta] (if any) still linked.  Publishes
 * death (alive = 0), writes the terminal reason on the tombstone, detaches
 * the monitor and cleanup lists into *monitors / *cleanups, and unlinks the
 * meta: from here on no lookup finds it, and the caller owns the reference
 * g_actor_tbl held.  The tombstone is published for address lookups BEFORE
 * the unlink, so a reader that misses g_actor_tbl finds it. */
static void death_claim_locked(void *actor, march_actor_meta *meta,
                               march_death_reason reason,
                               const char *message, size_t message_len,
                               march_monitor_node **monitors,
                               march_cleanup_node **cleanups) {
    /* Publish death in the initial terminal claim. Any cleanup callback,
     * registry observer, or Down receiver now sees is_alive == false. */
    actor_alive_store(actor, 0);
    if (!meta) return;
    march_pid_entry *pe = meta->pe;
    pe->terminal_reason = reason;
    if (reason == MARCH_DEATH_CRASH) {
        const char *text = message ? message : "panic";
        size_t text_len = message ? message_len : sizeof("panic") - 1;
        pe->terminal_message = malloc(text_len + 1);
        if (!pe->terminal_message) {
            pthread_mutex_unlock(&g_tbl_mu);
            fputs("march: out of memory storing actor crash reason\n", stderr);
            exit(1);
        }
        memcpy(pe->terminal_message, text, text_len);
        pe->terminal_message[text_len] = '\0';
        pe->terminal_message_len = text_len;
    }
    atomic_store_explicit(&pe->terminal_set, 1, memory_order_release);
    *monitors = meta->monitor_head;
    meta->monitor_head = NULL;
    /* Detach the cleanup list under the SAME lock, for the same reason
     * the monitor list is detached here: march_register_resource
     * prepends to meta->cleanup_head under g_tbl_mu (see its own
     * comment), so an unlocked walk-and-free here can race a concurrent
     * prepend and free a node the other thread just linked, or drop a
     * node the other thread is still linking onto what it thinks is the
     * live head. The closures themselves must NOT run under the lock —
     * they are arbitrary March code and can re-enter the runtime and
     * re-acquire g_tbl_mu — so this only detaches the head; the walk
     * runs after unlocking, on a list nothing else can still reach. */
    *cleanups = meta->cleanup_head;
    meta->cleanup_head = NULL;
    tomb_insert_locked(pe);
    atomic_store_explicit(&pe->live, NULL, memory_order_release);
    meta_unlink_locked(meta);
}

/* Mark `actor` dead, run its cleanup callbacks and monitor Down-notifications,
 * and wake its green thread. Non-normal deaths also notify a supervisor (if
 * present) for a possible restart. The ONE place that does this, called by an
 * explicit kill() and by a panic inside a supervised actor's handler
 * (the crash trap in actor_green_thread below) — mirrors the interpreter's
 * kill = crash_actor unification (eval.ml:3004-3006).
 *
 * [actor] must be a record the caller holds (the caller's own, a counted
 * reference, or the dying actor's thread's live reference). */
/* ── Crash ring (R2 of the observe plan) ───────────────────────────────
 * Written under g_crash_mu, a leaf lock taken only on a crash (never on a
 * hot path), read by the observe socket's CRASHES/TOP verbs. */
static march_obs_crash g_crash_ring[MARCH_CRASH_RING];
static uint64_t        g_crash_seq;   /* under g_crash_mu */
static pthread_mutex_t g_crash_mu = PTHREAD_MUTEX_INITIALIZER;

static void crash_ring_push(int64_t pid, const char *type, int kind,
                            uint32_t code_epoch, int64_t supervisor, int restart,
                            const char *message, size_t message_len) {
    pthread_mutex_lock(&g_crash_mu);
    march_obs_crash *e = &g_crash_ring[g_crash_seq % MARCH_CRASH_RING];
    e->seq = ++g_crash_seq;
    e->pid = pid;
    snprintf(e->type, sizeof e->type, "%s", type ? type : "");
    e->kind = kind;
    e->code_epoch = code_epoch;
    e->supervisor = supervisor;
    e->restart = restart;
    e->at_ms = march_unix_time_ms();
    size_t n = message && message_len < MARCH_CRASH_MSG_MAX ? message_len
             : message ? MARCH_CRASH_MSG_MAX : 0;
    if (n) memcpy(e->message, message, n);
    e->message[n] = '\0';
    e->message_len = n;
    pthread_mutex_unlock(&g_crash_mu);
}

int march_obs_crashes(march_obs_crash *out, int max, uint64_t *total) {
    pthread_mutex_lock(&g_crash_mu);
    uint64_t seq = g_crash_seq;
    int n = 0;
    for (uint64_t s = seq; s > 0 && n < max && seq - s < MARCH_CRASH_RING; s--)
        out[n++] = g_crash_ring[(s - 1) % MARCH_CRASH_RING];
    pthread_mutex_unlock(&g_crash_mu);
    if (total) *total = seq;
    return n;
}

static void obs_type_of(march_actor_meta *m, char *out, size_t cap);

/* [crash_kind]: what a CRASH death's ring entry says (hcr_hard_kill's kills
 * are MARCH_CRASH_KIND_DRAINING; a user panic("draining") is still a crash).
 * A parameter, not a thread-local: this function runs cleanup closures,
 * which can switch green threads. */
static void do_actor_death_kind(void *actor, march_death_reason reason,
                                const char *message, size_t message_len,
                                int crash_kind);

static void do_actor_death(void *actor, march_death_reason reason,
                           const char *message, size_t message_len) {
    do_actor_death_kind(actor, reason, message, message_len, MARCH_CRASH_KIND_CRASH);
}

static void do_actor_death_kind(void *actor, march_death_reason reason,
                                const char *message, size_t message_len,
                                int crash_kind) {
    march_monitor_node *monitors = NULL;
    march_cleanup_node *cleanups = NULL;

    /* Claim terminal state, detach the monitor list atomically with
     * demonitor/monitor registration, and unlink the meta.  Cleanup may
     * invoke arbitrary March code, so the table lock is released before any
     * callback runs.  The claim hands this function the table's reference to
     * the meta, which keeps it valid (across switches too) until the
     * meta_put at the end. */
    march_reclaim_enter();
    pthread_mutex_lock(&g_tbl_mu);
    march_actor_meta *meta = find_meta(actor);
    if (!actor_alive_load(actor)) {
        pthread_mutex_unlock(&g_tbl_mu);
        march_reclaim_exit();
        return;
    }
    death_claim_locked(actor, meta, reason, message, message_len,
                       &monitors, &cleanups);
    pthread_mutex_unlock(&g_tbl_mu);
    march_reclaim_exit();
    march_pid_entry *pe = meta ? meta->pe : NULL;

    /* Actor-event tracing: Exited, with how it died.  Before the cleanups
     * and the Down notifications, so it precedes anything they cause. */
    if (__builtin_expect(atomic_load_explicit(&g_introspect_armed,
                                              memory_order_relaxed) != 0, 0)) {
        march_reclaim_enter();
        march_trace_ev_exited(meta ? meta_gt(meta) : NULL,
                              meta ? pe_pid_or_0(pe) : -1, (int)reason);
        march_reclaim_exit();
    }

    /* Run cleanup callbacks in reverse acquisition order (cleanup_head was
     * most recently registered → already LIFO order). */
    if (cleanups) {
        /* The cleanup function is a March closure: fn(_ : Unit) : Unit.
         * Call it via the closure dispatch convention:
         *   closure[16] = function pointer, called as fn(closure, unit_arg) */
        march_cleanup_node *node = cleanups;
        while (node) {
            march_cleanup_node *next = node->next;
            void *clo = node->cleanup_fn;
            if (clo && IS_HEAP_PTR(clo)) {
                typedef void *(*clo_fn_t)(void *, void *);
                void **clo_fields = (void **)((char *)clo + 16);
                clo_fn_t fn_ptr = (clo_fn_t)(*(clo_fields));
                if (fn_ptr) {
                    /* Allocate a Unit argument */
                    void *unit_arg = march_alloc(16);
                    fn_ptr(clo, unit_arg);
                    march_decrc(unit_arg);
                }
            }
            free(node);
            node = next;
        }
    }

    /* The supervisor, pinned (its meta, and a reference to its record) for
     * the stash below and the notify at the end, IF this actor is supervised
     * and its death is one a restart may follow.  NULL if the supervisor has
     * died itself, in which case nothing will restart this child. */
    meta_pin sup = { NULL, NULL };
    if (meta && reason != MARCH_DEATH_NORMAL) {
        pthread_mutex_lock(&g_tbl_mu);
        march_pid_entry *sup_pe = meta->sup_pe;
        if (sup_pe)
            sup = meta_pin_locked(atomic_load_explicit(&sup_pe->live,
                                                       memory_order_relaxed));
        pthread_mutex_unlock(&g_tbl_mu);
    }

    /* Retire this actor's registered names BEFORE any Down notification
     * fires (below). A watcher woken by a Down that immediately calls
     * whereis/registered must not observe a name still mapped to this dead
     * incarnation — placing the retire here, ahead of the monitor walk,
     * closes that window entirely rather than merely narrowing it (unlike
     * Elixir, which relies on an EXIT signal racing a separate registry
     * process).
     *
     * Task 6: before that retire wipes meta->reg_names, stash them on the
     * restart's slot IF this actor is supervised — only a supervised actor
     * can possibly be respawned, so an unsupervised actor's names are simply
     * dropped as before. This must run strictly before registry_retire_meta:
     * that call is what frees reg_names, so stashing any later would copy
     * nothing. march_respawn_child (which may run synchronously right after
     * this function returns, or up to ~3.2s later on the delayed-restart
     * green thread — see march_supervisor_notify's backoff) is the sole
     * consumer.
     *
     * NOTE this gate only covers an actor dying with its sup_pe still set —
     * a directly-crashed/killed actor, including the originally-crashed
     * child of a one_for_all/rest_for_one batch. A live SIBLING being killed
     * as part of that same batch restart has its sup_pe cleared (to suppress
     * a recursive notify) *before* do_actor_death runs on it, so the
     * strategies stash for it themselves (stash_child_for_restart's
     * comment). */
    if (sup.m) stash_child_for_restart(meta, sup.m, meta->sup_child_index);
    if (meta) registry_retire_meta(meta, actor);

    /* Deliver one owned control value per node after the list is detached. */
    while (monitors) {
        march_monitor_node *next_mn = monitors->next;
        deliver_monitor_down(monitors->watcher, monitors->mon_ref, actor,
                             reason, pe ? pe->terminal_message : message,
                             pe ? pe->terminal_message_len : message_len);
        march_decrc(monitors->watcher);   /* the node's reference */
        free(monitors);
        monitors = next_mn;
    }

    /* Fire MONITOR_FIRE to any remote (cross-node) watchers of this pid. */
    if (meta) {
        int dist_reason = reason == MARCH_DEATH_KILLED
            ? MARCH_DIST_REASON_KILLED
            : reason == MARCH_DEATH_CRASH
                ? MARCH_DIST_REASON_CRASH : MARCH_DIST_REASON_NORMAL;
        march_dist_monitor_fire_pid(pe_pid_or_0(pe), dist_reason,
                                    reason == MARCH_DEATH_CRASH
                                        ? pe->terminal_message : NULL);
    }

    /* Wake the actor's green thread so it can notice death and exit. */
    if (meta) {
        march_reclaim_enter();   /* gt: resolved and used inside */
        march_proc *gt = meta_gt(meta);
        /* request_stop, not a bare wake: since the untimed recv re-parks on a
         * wake it cannot attribute to a message (see march_proc.stop_requested),
         * a plain march_sched_wake would leave a killed actor parked forever
         * instead of letting actor_green_thread observe NO_MSG and exit. */
        if (gt) march_sched_request_stop(gt);
        march_reclaim_exit();
    }

    /* Crash ring: after the notify, so the slot's crash streak (the restart
     * number) already counts this crash. */
    int64_t ring_sup = -1;
    int ring_restart = 0;
    if (sup.m) {
        march_supervisor_notify(sup, meta);
        ring_sup = pe_pid(sup.m->pe);
        int idx = meta->sup_child_index;
        pthread_mutex_lock(&g_supervise_mu);
        if (idx >= 0 && idx < sup.m->sup_num_children)
            ring_restart = sup.m->sup_children[idx].crash_streak;
        pthread_mutex_unlock(&g_supervise_mu);
        meta_unpin(sup);
    }
    if (reason == MARCH_DEATH_CRASH && meta) {
        char type[MARCH_OBS_TYPE_MAX];
        obs_type_of(meta, type, sizeof type);
        march_reclaim_enter();
        march_proc *gt = meta_gt(meta);
        uint32_t ce = gt ? atomic_load_explicit(&gt->code_epoch, memory_order_relaxed) : 0;
        march_reclaim_exit();
        crash_ring_push(pe_pid_or_0(pe), type,
                        crash_kind,
                        ce, ring_sup, ring_restart,
                        pe ? pe->terminal_message : message,
                        pe ? pe->terminal_message_len : message_len);
    }
    /* The reference the claim handed us.  If the actor's green thread has
     * already exited (or never started), this is the last one and the meta
     * is retired. */
    meta_put(meta);
}

void march_kill(void *actor) {
    do_actor_death(actor, MARCH_DEATH_KILLED, NULL, 0);
}

/* ── Graceful shutdown: stop, drain, then die ──────────────────────────
 * specs/todos/2026-08-12-graceful-shutdown-and-drain.md.
 *
 * `stop` is the deploy story `kill` cannot tell: kill drops whatever was
 * queued, so rolling a node loses exactly the requests that were waiting.
 * stop instead (1) marks the actor draining, after which march_send refuses
 * new work, (2) lets its own green thread run the receive loop until the
 * mailbox empties or the deadline passes, and (3) ends in an ordinary
 * MARCH_DEATH_NORMAL, which no restart type restarts.
 *
 * The actor drains on ITS OWN thread. Nothing here runs a handler, which is
 * what keeps this safe to call from any thread, including from inside another
 * actor's handler. */

/* Wait for [child] to finish draining, up to [deadline_ms] (absolute; < 0
 * means wait indefinitely). Past the deadline the child is killed outright —
 * OTP's semantics, and the reason `shutdown` is a budget rather than a
 * promise. Returns 1 if the child died on its own, 0 if it had to be killed. */
static int stop_await_death(void *child, int64_t deadline_ms) {
    while (march_is_alive(child)) {
        if (deadline_ms >= 0 && march_now_ms() >= deadline_ms) {
            do_actor_death(child, MARCH_DEATH_KILLED, NULL, 0);
            return 0;
        }
        /* Yield first so a child sharing this scheduler thread can actually
         * run; the sleep bounds the burn when the yield is a no-op (this can
         * be called from a non-green thread) or when the child is parked on
         * another scheduler thread. */
        march_sched_yield();
        struct timespec ts = { 0, 200 * 1000 };   /* 200us */
        nanosleep(&ts, NULL);
    }
    return 1;
}

static int64_t march_actor_stop_pinned(void *actor, march_actor_meta *meta,
                                       int64_t timeout_ms);

/* Stop [actor] gracefully. timeout_ms: < 0 wait forever, 0 stop as soon as the
 * current handler returns (queued messages are discarded), > 0 drain for at
 * most that long. Returns 1 if the actor was live and is now stopping.
 *
 * If [actor] supervises children, they are stopped FIRST and in REVERSE
 * declaration order — the mirror of the order they were started in, and the
 * same order rest_for_one already relies on — each with its own `shutdown`
 * budget from the child spec. A supervisor whose children are still finishing
 * work must outlive them, or their in-flight replies go to a dead parent. */
int64_t march_actor_stop(void *actor, int64_t timeout_ms) {
    if (!IS_HEAP_PTR(actor) || !actor_alive_load(actor)) return 0;
    /* Pinned, not just resolved: the child teardown and the wait below
     * switch threads.  [actor] itself is the caller's. */
    march_reclaim_enter();
    march_actor_meta *meta = find_meta(actor);
    int pinned = meta && meta_tryget(meta);
    march_reclaim_exit();
    if (!pinned) return 0;
    int64_t result = march_actor_stop_pinned(actor, meta, timeout_ms);
    meta_put(meta);
    return result;
}

static int64_t march_actor_stop_pinned(void *actor, march_actor_meta *meta,
                                       int64_t timeout_ms) {

    /* Park the deadline in its not-yet-armed state BEFORE publishing
     * `draining`, so the actor's own loop can never observe a stale 0 (which
     * reads as "your deadline passed") in the window between the claim below
     * and the real deadline being computed after the child teardown. */
    atomic_store_explicit(&meta->drain_deadline_ms, MARCH_DRAIN_NOT_ARMED,
                          memory_order_relaxed);

    /* Claim the transition. A second stop on an actor already draining is a
     * no-op rather than a deadline extension: two callers racing must not be
     * able to push the deadline out indefinitely. */
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&meta->draining, &expected, 1,
                                                 memory_order_acq_rel,
                                                 memory_order_acquire))
        return 0;

    /* Tear the subtree down first, deepest-declared child first. Each child's
     * own stop recurses, so a nested supervisor's grandchildren drain before
     * it does. sup_children is in declaration order (Task 3's field injection
     * walks sc_fields in order), so a reverse index walk IS reverse start
     * order. */
    if (meta->sup_num_children > 0) {
        for (int i = meta->sup_num_children - 1; i >= 0; i--) {
            int64_t stored_pid_index = sup_child_pid(meta, i);
            /* A live child, pinned (its meta and a counted reference to its
             * record) across the stop and the wait. */
            meta_pin child = meta_pin_pe(pid_entry(stored_pid_index));
            if (!child.m) continue;
            int64_t budget = meta->sup_children[i].shutdown_ms;
            if (getenv("MARCH_SUP_TRACE"))
                fprintf(stderr, "march: stopping supervised child %d"
                        " (shutdown_ms=%lld)\n", i, (long long)budget);
            /* Detach before stopping: this is an orderly teardown, not a
             * crash, so the child's death must not run a restart strategy
             * against a supervisor that is itself on the way out. Same
             * technique the batch strategies use for their sweep kills. */
            pthread_mutex_lock(&g_tbl_mu);
            __atomic_store_n(&child.m->sup_pe, NULL, __ATOMIC_RELEASE);
            pthread_mutex_unlock(&g_tbl_mu);
            if (budget == 0) {
                do_actor_death(child.actor, MARCH_DEATH_KILLED, NULL, 0);
            } else {
                march_actor_stop(child.actor, budget);
                stop_await_death(child.actor,
                                 budget < 0 ? -1 : march_now_ms() + budget);
            }
            meta_unpin(child);
        }
    }

    int64_t deadline = timeout_ms < 0 ? -1 : march_now_ms() + timeout_ms;
    atomic_store_explicit(&meta->drain_deadline_ms, deadline,
                          memory_order_relaxed);
    /* Published AFTER the deadline, and re-stored with release ordering so a
     * green thread that acquire-loads `draining` sees the deadline too. The
     * CAS above already set it; this store is the release fence. */
    atomic_store_explicit(&meta->draining, 1, memory_order_release);

    /* Wake it. request_stop, not a bare wake: an actor parked on an empty
     * mailbox must be able to LEAVE the untimed recv (which otherwise re-parks
     * on a wake it cannot attribute to a message), and an empty mailbox is
     * precisely the case where draining is already finished. */
    /* gt is resolved and used inside the critical section, including the
     * identity test against the current proc: outside it, a freed proc's
     * address could have been reused by the caller's own. */
    march_reclaim_enter();
    march_proc *gt = meta_gt(meta);
    if (gt) march_sched_request_stop(gt);
    int stopping_self = (gt == march_sched_current());
    march_reclaim_exit();

    /* Then WAIT for it, up to the same deadline. `stop` is a synchronous
     * operation on purpose: a deploy sequence's whole point is to know when
     * the in-flight work is finished, and a caller that has to poll is_alive
     * afterwards has been handed the hard half of the problem back. It is
     * also what makes stop behave identically on both backends — the
     * interpreter's eager scheduler drains inline, so an asynchronous
     * compiled stop would give the same program two different observable
     * orderings.
     *
     * Except when the caller IS the actor being stopped: an actor stopping
     * itself cannot wait for its own green thread to finish the queue it is
     * currently standing in. That call marks it draining and returns, and the
     * receive loop does the rest as soon as the handler returns. */
    if (!stopping_self)
        stop_await_death(actor, deadline);
    return 1;
}

/* Is [actor] draining (stopped but not yet dead)? Lets March tell "shutting
 * down" apart from "dead", which `is_alive` alone cannot express. */
int64_t march_actor_is_draining(void *actor) {
    if (!IS_HEAP_PTR(actor)) return 0;
    march_reclaim_enter();   /* meta: resolved and used inside */
    march_actor_meta *meta = find_meta(actor);
    int64_t d = meta && atomic_load_explicit(&meta->draining, memory_order_acquire);
    march_reclaim_exit();
    return d;
}

int64_t march_is_alive(void *actor) {
    return actor_alive_load(actor);
}

/* dist_monitor_register(target_pid, watcher_node, watcher_pid, fd): the March
 * surface of march_dist_monitor_register. The node id arrives as a March
 * string (length-prefixed, not NUL-terminated); the registry wants a C string
 * and strdup()s it, so a bounded copy is made here. */
void march_dist_monitor_register_pid(int64_t target_pid, void *node_str,
                                     int64_t watcher_pid, int64_t fd) {
    if (!node_str) return;
    march_string *s = (march_string *)node_str;
    size_t n = (size_t)s->len;
    char *node = (char *)malloc(n + 1);
    if (!node) return;
    memcpy(node, s->data, n);
    node[n] = 0;
    march_dist_monitor_register(target_pid, node, watcher_pid, (int)fd);
    free(node);
}

/* Dispose an undelivered/overflow-dropped/orphaned actor message. Registered
 * with the scheduler (march_sched_set_msg_dtor) below, at scheduler
 * lazy-init time, so it is called for: MARCH_MBOX_DROP_NEW's rejected
 * message, MARCH_MBOX_DROP_OLD's evicted message, and every message still
 * queued in a proc's mailbox when the scheduler reaps it dead.
 *
 * Two message shapes exist, matching actor_green_thread's receive loop
 * (which performs the identical discrimination — see its Phase 5 comment,
 * just above where it checks `((int64_t *)msg)[1] == MARCH_MIGRATE_TAG`):
 *   - the malloc'd migrate control message (march_migrate_msg_t): a
 *     standard 16-byte march object header shape (rc at word 0, tag at
 *     word 1) but allocated with malloc(), not march-heap-allocated, so it
 *     must be freed with free(), never march_decrc. MARCH_MIGRATE_TAG
 *     (0x4D494752, "MIGR") is chosen far outside the range of real ADT
 *     constructor tags (typically < 1000 — see its definition in
 *     march_runtime.h), so an ordinary march-heap value's tag word can
 *     never collide with it in practice, the same assumption the receive
 *     loop already relies on.
 *   - everything else: an ordinary march-heap value (or a tagged
 *     immediate, which IS_HEAP_PTR rejects, making march_decrc's own
 *     IS_HEAP_PTR guard a safe no-op for it) — disposed via march_decrc.
 *
 * Deliberately narrower than the receive loop's full gate: the receive loop
 * additionally requires `meta->dispatch_name_id` (only hot-reload actors
 * ever receive migrate messages — march_actor_broadcast_migrate only
 * targets them), but this dtor is actor-agnostic (the scheduler calls it
 * with only the message pointer, no actor context) and migrate messages are
 * never sent to non-hot-reload actors in the first place, so omitting that
 * gate here does not admit any message the receive loop's gate would have
 * rejected. */
static void march_actor_msg_dispose(void *msg) {
    if (IS_HEAP_PTR(msg) && ((int64_t *)msg)[1] == MARCH_MIGRATE_TAG) {
        migrate_msg_free(msg);
        return;
    }
    if (IS_HEAP_PTR(msg) && ((march_hdr *)msg)->tag == MARCH_DOWN_TAG) {
        dispose_monitor_down(msg);
        return;
    }
    /* A call message dropped unread (a full DROP_NEW mailbox, a DROP_OLD
     * eviction, a dead actor's drain): its caller learns now.  The message
     * itself is freed shallowly below, so its reply-ref is never released
     * and the free hook would never see it. */
    call_msg_lost(msg, CALLERR_ABANDONED);
    march_decrc(msg);
}

static void hcr_spawn_marker(march_actor_meta *meta, march_proc *gt);

/* Start [meta]'s green thread.  Caller is inside a critical section (or
 * holds a reference to [meta]).  The thread's reference is taken first, and
 * fails if the actor already died and its meta was retired (a supervised
 * child killed by pid before its activation): then there is nothing to run.
 * The proc is published with a compare-exchange from NULL, so it can never
 * overwrite the MARCH_GT_EXITED of a thread that ran and finished before
 * this store (see green_thread's comment). */
static void activate_actor_green_thread(march_actor_meta *meta) {
    if (atomic_load_explicit(&meta->green_thread, memory_order_acquire)) return;
    if (!meta_tryget(meta)) return;
    march_proc *green_thread = march_sched_spawn_daemon(actor_green_thread, meta);
    if (!green_thread) {
        meta_put(meta);
        static _Atomic int warned = 0;
        if (!atomic_exchange(&warned, 1))
            fprintf(stderr,
                    "march: FAILED to start actor green thread "
                    "(stack allocation) — this actor will drop all "
                    "messages; see Scheduler.stat(3)\n");
        return;
    }
    /* The trace hooks name an actor by pid; record it before the proc is
     * published (the CAS below) so no sender can see it without. */
    atomic_store_explicit(&green_thread->actor_pid1,
                          pe_pid_or_0(meta->pe) + 1, memory_order_relaxed);
    march_proc *expected = NULL;
    if (atomic_compare_exchange_strong_explicit(&meta->green_thread, &expected,
                                                green_thread, memory_order_acq_rel,
                                                memory_order_acquire))
        hcr_spawn_marker(meta, green_thread);
}

/* Register an actor with the scheduler and return it unchanged.
 * Called from generated ActorName_spawn() wrappers:
 *   let $raw = ActorName_spawn()
 *   march_spawn($raw)            -- returns $raw */
static void *march_spawn_common(void *actor, int defer_activation) {
    march_reclaim_enter();   /* meta: resolved and used inside */
    march_actor_meta *meta = find_or_create_meta(actor);
    if (!meta) {
        /* Spawning a record that is already dead: nothing to run. */
        march_reclaim_exit();
        return actor;
    }
    /* One locked section assigns the pid index and publishes the tombstone
     * by it, so nothing can observe a half-made identity.  A meta whose
     * tombstone already has a pid index belongs to an earlier spawn of this
     * very record (a record is spawned once by the lowering; this is
     * defence, not a path a compiled program takes): the new incarnation
     * gets a fresh meta, and the old one stays linked, as before the metas
     * PR.  dispatch_name_id and call_tags are carried over because
     * compiled code sets them on the record before spawning it. */
    /* Who spawned it (observe TREE): the calling green thread's actor.
     * Looked up before taking g_tbl_mu (find_meta is lock-free) and stored
     * before the pid is published below, so a walk that sees the pid sees it. */
    march_proc *spawner = march_sched_current();
    march_actor_meta *by = (spawner && spawner->actor) ? find_meta(spawner->actor) : NULL;
    int64_t spawned_by = by ? pe_pid(by->pe) : -1;
    pthread_mutex_lock(&g_tbl_mu);
    if (pe_pid(meta->pe) >= 0) {
        march_actor_meta *m = meta_new_locked(actor);
        __atomic_store_n(&m->dispatch_name_id, meta->dispatch_name_id, __ATOMIC_RELAXED);
        m->call_tags        = meta->call_tags;
        meta = m;
    }
    __atomic_store_n(&meta->spawned_by, spawned_by, __ATOMIC_RELAXED);
    atomic_store_explicit(&meta->pe->pid_index,
                          atomic_fetch_add_explicit(&g_next_pid_index, 1,
                                                    memory_order_relaxed),
                          memory_order_relaxed);
    pid_entry_publish_locked(meta->pe);
    pthread_mutex_unlock(&g_tbl_mu);
    /* Actor-event tracing: the spawner's proc selects the session, so a
     * spawn by `main` (no pid) is seen only through a pid it names. */
    if (__builtin_expect(atomic_load_explicit(&g_introspect_armed,
                                              memory_order_relaxed) != 0, 0))
        march_trace_ev_spawned(spawner, spawned_by, pe_pid(meta->pe));
    /* Initialize scheduler lazily. */
    int expected = 0;
    if (atomic_compare_exchange_strong_explicit(
            &g_sched_initialized, &expected, 1,
            memory_order_acq_rel, memory_order_acquire)) {
        march_sched_init();
        /* Reachable when something spawns an actor before march_spawn_main
         * has run (e.g. REPL/JIT, hot-reload, or any other embedding entry
         * point that does not go through the emitted @main -> march_spawn_
         * main path) -- see march_register_sched_callbacks' definition and
         * march_spawn_main's own call to it for why BOTH sites need this. */
        march_register_sched_callbacks();
    }
    /* A normal actor is runnable immediately. A supervise-block child uses
     * the deferred entry point and is activated by register_child only after
     * its supervisor pointer and restart slot are fully published. */
    /* The LIVE actor owns one reference to its own record, released by
     * actor_green_thread at its very last access (both exit paths). Without
     * it the record was kept alive only by whatever pids the program still
     * held: `let a = spawn(W)` with `a` never used again dropped the ONLY
     * reference right after spawn, freeing a running actor whose thread
     * then read and wrote its `alive` word in freed memory (ASAN, 2026-09-14:
     * heap-use-after-free in actor_green_thread / do_actor_death; glibc
     * saw it as `tcache_thread_shutdown(): unaligned tcache chunk` on the
     * ubuntu leg, test/native/actor_enumeration). A pid is a handle to a
     * running actor; the actor's lifetime is its own. */
    march_incrc(actor);
    /* ocap phase 4: the authority the actor runs under for life — the
     * spawner's (a restart enters the slot's first-spawn authority around
     * this call; march_respawn_child).  Before the activation, which
     * publishes the meta to the actor's own thread. */
    {
        void *auth = *march_sched_auth_slot();
        march_incrc(auth);
        void *old = meta->auth;
        meta->auth = auth;
        march_cap_release(old);
    }
    if (!defer_activation) activate_actor_green_thread(meta);
    march_reclaim_exit();
    /* Start the scheduler in a background thread so actor green threads run
     * even when the main thread is blocked inside the HTTP event loop.
     * For non-HTTP programs this is harmless: march_run_scheduler() joins
     * the background thread before returning. */
    march_ensure_sched_started();
    return actor;
}

void *march_spawn(void *actor) {
    return march_spawn_common(actor, 0);
}

void *march_spawn_supervised(void *actor) {
    return march_spawn_common(actor, 1);
}

void march_actor_set_dispatch_id(void *actor, uint32_t name_id, uint32_t build_epoch) {
    /* Called before march_spawn, so find_or_create_meta to ensure the entry
     * exists; march_spawn will find the same entry and attach the green thread.
     * [build_epoch]: the epoch of the code making this call, 0 from the base
     * image (see march_actor_meta.build_epoch). */
    march_reclaim_enter();   /* meta: resolved and used inside */
    march_actor_meta *meta = find_or_create_meta(actor);
    if (meta) {
        __atomic_store_n(&meta->dispatch_name_id, name_id, __ATOMIC_RELAXED);
        __atomic_store_n(&meta->build_epoch,
                         build_epoch ? build_epoch : MARCH_EPOCH_BASE, __ATOMIC_RELAXED);
    }
    march_reclaim_exit();
}

/* Interned handler-tag tables (see march_actor_meta.call_tags).  One per
 * distinct table: a program has one per actor type, and each hot patch that
 * changes an actor's handlers adds one, so the list stays short and is never
 * freed.  Immutable once published; readers need no lock. */
struct march_call_tags {
    struct march_call_tags *next;
    int64_t                 n;
    int32_t                 tags[];
};
static struct march_call_tags *g_call_tags = NULL;
static pthread_mutex_t g_call_tags_mu = PTHREAD_MUTEX_INITIALIZER;

static const struct march_call_tags *call_tags_intern(const int32_t *tags,
                                                      int64_t n) {
    if (!tags || n <= 0) return NULL;
    pthread_mutex_lock(&g_call_tags_mu);
    struct march_call_tags *t = g_call_tags;
    for (; t; t = t->next)
        if (t->n == n && memcmp(t->tags, tags, (size_t)n * sizeof(int32_t)) == 0)
            break;
    if (!t) {
        t = malloc(sizeof *t + (size_t)n * sizeof(int32_t));
        if (t) {
            t->n = n;
            memcpy(t->tags, tags, (size_t)n * sizeof(int32_t));
            t->next = g_call_tags;
            g_call_tags = t;
        }
    }
    pthread_mutex_unlock(&g_call_tags_mu);
    return t;
}

void march_actor_set_call_tags(void *actor, const int32_t *tags, int64_t n) {
    /* Emitted by codegen right after the actor record's alloc (same timing
     * as march_actor_set_dispatch_id): before march_spawn, so
     * find_or_create_meta creates the entry the spawn will reuse. */
    const struct march_call_tags *t = call_tags_intern(tags, n);
    march_reclaim_enter();   /* meta: resolved and used inside */
    march_actor_meta *meta = find_or_create_meta(actor);
    if (meta) meta->call_tags = t;
    march_reclaim_exit();
}

/* Live (allocated, not yet disposed) migrate messages. See
 * march_actor_inject_migrate_msg below. */
static _Atomic int64_t g_migrate_msgs_live = 0;
static void migrate_msg_free(void *mm) {
    atomic_fetch_sub_explicit(&g_migrate_msgs_live, 1, memory_order_relaxed);
    /* A marker holds a reference to its target's meta (hcr_inject_marker),
     * because it is read when the marker is processed or disposed, which can
     * be after the actor has died. */
    meta_put((march_actor_meta *)((march_migrate_msg_t *)mm)->meta);
    free(mm);
}

typedef struct {
    march_actor_meta *meta;
} hcr_target;

/* Every live actor whose dispatch_name_id matches ([dispatch_name_id] ==
 * UINT32_MAX: every live actor), each incrc'd so it stays alive until the
 * caller's matching decrc, and its meta pinned (the caller's meta_put)
 * because the caller keeps it across sends. Heap-grown, so there is no cap:
 * a fixed snapshot array (2048 entries, until 2026-09-21) silently skipped
 * every actor past it. Exits on OOM like find_or_create_meta: a partial
 * snapshot would be
 * that same silent skip. */
static hcr_target *hcr_snapshot(uint32_t dispatch_name_id, size_t *out_n) {
    hcr_target *t = NULL;
    size_t n = 0, cap = 0;
    pthread_mutex_lock(&g_tbl_mu);
    for (int b = 0; b < MARCH_SCHED_BUCKETS; b++) {
        for (march_actor_meta *m = atomic_load_explicit(&g_actor_tbl[b],
                                                         memory_order_relaxed);
             m; m = atomic_load_explicit(&m->tbl_next, memory_order_relaxed)) {
            if ((dispatch_name_id != UINT32_MAX
                     && m->dispatch_name_id != dispatch_name_id)
                    || !m->actor || !meta_gt(m))
                continue;
            if (n == cap) {
                cap = cap ? cap * 2 : 64;
                hcr_target *g = (hcr_target *)realloc(t, cap * sizeof(*t));
                if (!g) {
                    fputs("march: out of memory (hot-reload migrate)\n", stderr);
                    exit(1);
                }
                t = g;
            }
            /* Linked under g_tbl_mu: the table's reference is held, so the
             * pin cannot fail, and the live actor's own reference to its
             * record is still held (march_actor_meta's LIFETIME). */
            meta_tryget(m);
            march_incrc(m->actor);
            t[n].meta = m;
            n++;
        }
    }
    pthread_mutex_unlock(&g_tbl_mu);
    *out_n = n;
    return t;
}

/* Legacy (see march_runtime.h): malloc a MARCH_MIGRATE_TAG message and send
 * it as an ordinary user message.  march_sched_send's contract: only
 * MARCH_SEND_DEAD leaves it with us, so we free it -- with free(), never
 * march_decrc: it is malloc'd, not march-heap. */
static int hcr_inject_marker(march_proc *green_thread,
                             void *(*migrate_fn)(void *)) {
    march_migrate_msg_t *mm = (march_migrate_msg_t *)malloc(sizeof(*mm));
    if (!mm) return -1;
    mm->_rc        = 1;
    mm->_tag       = MARCH_MIGRATE_TAG;
    mm->migrate_fn = migrate_fn;
    mm->meta       = NULL;
    mm->pin        = 0;
    atomic_fetch_add_explicit(&g_migrate_msgs_live, 1, memory_order_relaxed);
    int st = green_thread ? march_sched_send(green_thread, mm) : MARCH_SEND_DEAD;
    if (st == MARCH_SEND_DEAD) migrate_msg_free(mm);
    return st;
}

static int64_t hcr_env_ms(const char *name, int64_t dflt) {
    const char *e = getenv(name);
    if (e && *e) {
        char *end;
        long long v = strtoll(e, &end, 10);
        if (*end == '\0' && v >= 0) return (int64_t)v;
    }
    return dflt;
}

/* Put an epoch marker for [epoch] in [gt]'s user mailbox, if its proc is
 * older than [epoch].  The marker holds one pin on [epoch] until it is
 * consumed (moved to the actor) or disposed (hcr_marker_dtor).  Called inside
 * a reclaim critical section (gt resolved there). */
static void hcr_send_epoch_marker(march_actor_meta *m, march_proc *gt,
                                  uint32_t epoch) {
    if (!gt) return;
    uint32_t ce = atomic_load_explicit(&gt->code_epoch, memory_order_relaxed);
    if (!ce || ce >= epoch) return;
    if (march_epoch_pin(epoch) != 0) {
        /* [epoch] has no holder, so it is not current any more: a newer
         * deploy's marker supersedes this one. */
        return;
    }
    int st = march_sched_send_marker(gt, NULL, epoch);
    if (st == MARCH_SEND_OK) {
        atomic_fetch_add_explicit(&g_hcr_markers_live, 1, memory_order_relaxed);
    } else {
        march_epoch_unpin(epoch);
        (void)m;
    }
}

/* II.4.6 step 4: a marker for every live actor older than [epoch]. */
static void hcr_mark_all(uint32_t epoch) {
    size_t n = 0;
    hcr_target *t = hcr_snapshot(UINT32_MAX, &n);
    for (size_t i = 0; i < n; i++) {
        march_actor_meta *m = t[i].meta;
        march_reclaim_enter();   /* gt: resolved and used inside */
        march_proc *gt = meta_gt(m);
        hcr_send_epoch_marker(m, gt, epoch);
        march_reclaim_exit();
        march_decrc(m->actor);
        meta_put(m);   /* hcr_snapshot's pin */
    }
    free(t);
}

/* The hard drain deadline (II.4.7): kill every actor whose proc is pinned at
 * or below [upto] -- do_actor_death's KILLED path, so a supervisor restarts it
 * (at the current epoch: see hcr_spawn_marker) -- and tell every other proc
 * pinned there to stop. */
static void hcr_hard_kill(uint32_t upto) {
    size_t n = 0;
    hcr_target *t = hcr_snapshot(UINT32_MAX, &n);
    for (size_t i = 0; i < n; i++) {
        march_actor_meta *m = t[i].meta;
        march_reclaim_enter();
        march_proc *gt = meta_gt(m);
        uint32_t ce = gt ? atomic_load_explicit(&gt->code_epoch,
                                                memory_order_relaxed) : 0;
        march_reclaim_exit();
        if (ce && ce <= upto && march_is_alive(m->actor)) {
            fprintf(stderr, "[hcr] drain: hard deadline for epoch <= %u: "
                    "killing actor on dispatch slot %u (epoch %u)\n",
                    upto, m->dispatch_name_id, ce);
            atomic_fetch_add_explicit(&g_hcr_killed, 1, memory_order_relaxed);
            /* A crash with the reason "draining": every supervisor restart
             * type restarts it (a KILLED transient child would stay dead),
             * and a monitor sees Crash("draining") -- SessionNode ends a
             * hosted session as drained on it. */
            do_actor_death_kind(m->actor, MARCH_DEATH_CRASH, "draining",
                                sizeof("draining") - 1, MARCH_CRASH_KIND_DRAINING);
        }
        march_decrc(m->actor);
        meta_put(m);   /* hcr_snapshot's pin */
    }
    free(t);
    int64_t stopped = march_sched_stop_epoch(upto);
    atomic_fetch_add_explicit(&g_hcr_stopped, stopped, memory_order_relaxed);
}

/* A new actor proc that inherited an epoch older than current (its spawner
 * had not reached its own marker yet, or it was spawned while an activation
 * was marking) gets a marker at once: it runs `init`'s state through the
 * migrations up to current before its first message.  Without this it would
 * never see a marker and would pin its epoch for good. */
static void hcr_spawn_marker(march_actor_meta *meta, march_proc *gt) {
    uint32_t cur = march_epoch_current();
    march_reclaim_enter();
    hcr_send_epoch_marker(meta, gt, cur);
    march_reclaim_exit();
}

void (*march_hcr_test_before_mark)(uint32_t epoch) = NULL;

void *march_hcr_test_send_stamped(void *actor, void *msg, uint32_t epoch) {
    atomic_store(&march_sched_test_stamp, epoch);
    void *r = march_send(actor, msg);
    atomic_store(&march_sched_test_stamp, 0);
    return r;
}

/* Check registered C/legacy callbacks too. Compiled hot-reload programs
 * register every type's bare callback at startup, before it can spawn. */
static int hcr_slot_has_on_stop(uint32_t slot) {
    if (march_dispatch_has_on_stop(slot)) return 1;
    size_t n;
    hcr_target *targets = hcr_snapshot(slot, &n);
    int found = 0;
    for (size_t i = 0; i < n; i++) {
        void *actor = targets[i].meta->actor;
        if (on_stop_lookup((void *)(uintptr_t)((int64_t *)actor)[2])) found = 1;
        march_decrc(actor);
        meta_put(targets[i].meta);
    }
    free(targets);
    return found;
}

/* The per-version setup of a staged unit: its ring on_stop_fn (copied
 * forward from the current version when the deploy supplies none and the
 * state is unchanged; a born unit's slot has no current version, so it gets
 * the unit's own), its image handle, and keep_for_older for a migration. */
static void hcr_stage_setup(const march_hcr_unit *u) {
    uint32_t idx = (uint32_t)u->ring_idx;
    void (*stop_fn)(void *) = u->on_stop_fn;
    if (!stop_fn && !u->state_changed && !u->born_name)
        stop_fn = march_dispatch_on_stop(u->slot, march_dispatch_current(u->slot));
    march_dispatch_set_on_stop(u->slot, idx, stop_fn);
    if (u->handle)
        march_dispatch_set_handle(u->slot, idx, u->handle);
    /* The version's .so holds a migration an older actor still has to
     * run: keep it while anything older is pinned. */
    if ((u->state_changed && u->migrate_fn)
            || (u->msgs_changed && u->migrate_msg_fn))
        march_dispatch_set_keep_for_older(u->slot, idx);
}

int march_hcr_activate(march_hcr_unit *u, int n, uint32_t requested_epoch,
                       int64_t soft_ms, int64_t hard_ms, march_hcr_wait *wait) {
    if (n <= 0) return MARCH_HCR_ERROR;
    /* A born unit names a function the node does not know, once per batch:
     * a registered name, or one name twice, would publish a second slot
     * under it.  The reload server never sends either; refuse here too,
     * before any side effect. */
    for (int i = 0; i < n; i++) {
        if (!u[i].born_name) continue;
        uint32_t known;
        if (march_dispatch_name_to_id(u[i].born_name, &known)) return MARCH_HCR_ERROR;
        for (int j = 0; j < i; j++)
            if (u[j].born_name && strcmp(u[j].born_name, u[i].born_name) == 0)
                return MARCH_HCR_ERROR;
    }
    march_hcr_prune_migration_pins();
    /* Born units (u[i].born_name) have no slot yet ([slot] is 0) and so no
     * actors and no ring: every pre-check below skips them.  hcr_snapshot(0)
     * would return every actor that has no dispatch slot. */
    uint32_t n_born = 0;
    for (int i = 0; i < n; i++) if (u[i].born_name) n_born++;
    for (int i = 0; i < n; i++) {
        if (u[i].born_name || !u[i].state_changed
                || !hcr_slot_has_on_stop(u[i].slot)) continue;
        if (!u[i].on_stop_fn) return MARCH_HCR_ERROR;
        uint32_t callback_slot;
        if (hcr_on_stop_slot(u[i].slot, &callback_slot)) {
            int covered = 0;
            for (int j = 0; j < n; j++)
                if (u[j].slot == callback_slot && u[j].fn) covered = 1;
            if (!covered) return MARCH_HCR_ERROR;
        }
    }
    if (soft_ms < 0) soft_ms = hcr_env_ms("MARCH_HCR_DRAIN_MS", MARCH_HCR_DRAIN_MS_DEFAULT);
    if (hard_ms < 0) hard_ms = hcr_env_ms("MARCH_HCR_HARD_DRAIN_MS", 0);

    /* 0. Room for the born units' slots (D10: a limit or an allocation
     * failure is refused here, before anything a reader can see changes;
     * chunks it allocates stay for the next registration).  Then every
     * known slot must have a ring version to stage into, and the pin table
     * room for the new epoch; otherwise nothing changes and the caller
     * waits (D32). */
    if (n_born) {
        int cap = march_dispatch_ensure_capacity(n_born);
        if (cap == MARCH_DISPATCH_CAP_LIMIT) return MARCH_HCR_SLOT_LIMIT;
        if (cap != 0) return MARCH_HCR_SLOT_ALLOC;
    }
    int blocked = 0;
    for (int i = 0; i < n && !blocked; i++)
        if (!u[i].born_name) blocked = !march_dispatch_can_stage(u[i].slot);
    uint32_t epoch = march_epoch_next(requested_epoch);
    int table_full = !blocked && march_epoch_reserve(epoch) != 0;
    if (blocked || table_full) {
        if (wait) {
            uint32_t eps[MARCH_EPOCH_PIN_SLOTS]; int64_t cnt[MARCH_EPOCH_PIN_SLOTS];
            int k = march_epoch_pin_table(eps, cnt, MARCH_EPOCH_PIN_SLOTS);
            uint32_t cur = march_epoch_current();
            wait->epoch = 0; wait->pins = 0; wait->table_full = table_full;
            for (int j = 0; j < k; j++)
                if (eps[j] != cur && (!wait->epoch || eps[j] < wait->epoch)) {
                    wait->epoch = eps[j];
                    wait->pins = cnt[j] - 0;
                }
            wait->deadline_ms = wait->epoch ? hcr_hard_deadline_in(wait->epoch) : -1;
        }
        return MARCH_HCR_WAIT;
    }

    /* 1. Stage every known unit's version (live = 0: no reader can select
     * it). */
    for (int i = 0; i < n; i++) {
        if (u[i].born_name) continue;
        u[i].ring_idx = march_dispatch_stage(u[i].slot, u[i].fn, u[i].impl_hash,
                                             u[i].sig_hash, u[i].kind, epoch);
        if (u[i].ring_idx < 0) {
            for (int j = 0; j < i; j++)
                if (!u[j].born_name)
                    march_dispatch_unstage(u[j].slot, (uint32_t)u[j].ring_idx);
            march_epoch_unpin(epoch);   /* the reservation */
            return MARCH_HCR_ERROR;
        }
        hcr_stage_setup(&u[i]);
    }

    /* 1b. Register the born units (D3).  Nothing below returns an error;
     * what can still go wrong ends the process (fail-stops).  For each:
     * reserve an id (nobody knows it yet), stage the first version at ring
     * epoch 0 (D4: it serves every epoch older than the slot's next version,
     * as a base slot's baseline does) with the same per-unit setup as step
     * 1, commit it, record the deploy epoch as born_epoch, and only then
     * publish the name, so a name is never findable before its slot holds a
     * version. */
    for (int i = 0; i < n; i++) {
        if (!u[i].born_name) continue;
        u[i].slot = march_dispatch_reserve_slot();
        u[i].ring_idx = march_dispatch_stage(u[i].slot, u[i].fn, u[i].impl_hash,
                                             u[i].sig_hash, u[i].kind, 0);
        if (u[i].ring_idx < 0) {   /* a fresh slot always has ring index 0 */
            fputs("march: hot reload: staging into a new dispatch slot failed\n", stderr);
            abort();
        }
        hcr_stage_setup(&u[i]);
        march_dispatch_commit(u[i].slot, (uint32_t)u[i].ring_idx);
        march_dispatch_set_born_epoch(u[i].slot, epoch);
        march_dispatch_publish_name(u[i].slot, u[i].born_name);
    }
    /* D7: each image re-resolves its slot cells, so its calls to a function
     * registered just now go through the new slot.  Once per image. */
    if (n_born) {
        for (int i = 0; i < n; i++) {
            if (!u[i].resolve_fn) continue;
            int seen = 0;
            for (int j = 0; j < i && !seen; j++) seen = u[j].resolve_fn == u[i].resolve_fn;
            if (!seen) u[i].resolve_fn();
        }
    }

    /* 2. The log record and the message-schema epochs, before anything can
     * run at the new epoch. */
    hcr_log_append(epoch, u, n);
    for (int i = 0; i < n; i++)
        if (u[i].msgs_changed)
            march_dispatch_set_msg_schema_epoch(u[i].slot, epoch);

    /* 3. Commit (live, current).  Nothing pinned below [epoch] can select
     * these versions: every pinned unit resolves at or below its own epoch.
     * Only runtime maintenance and proc-less entry points follow current. */
    for (int i = 0; i < n; i++)
        if (!u[i].born_name)   /* committed in step 1b */
            march_dispatch_commit(u[i].slot, (uint32_t)u[i].ring_idx);

    /* 4. Advance: new tasks and sessions now pin [epoch], and the reserved
     * entry becomes the current role's pin. */
    march_epoch_advance(epoch);

    /* 5. A marker in every actor's mailbox, behind what it already has. */
    if (march_hcr_test_before_mark) march_hcr_test_before_mark(epoch);
    hcr_mark_all(epoch);

    /* 6. Drain the older epochs. */
    if (soft_ms > 0 || hard_ms > 0)
        march_hcr_drain(epoch - 1, soft_ms, hard_ms);
    return (int)epoch;
}

int march_actor_publish_migrating(uint32_t dispatch_name_id, void *fn_ptr,
                                  const char *impl_hash, const char *sig_hash,
                                  uint8_t kind, uint32_t epoch,
                                  void *(*migrate_fn)(void *), int64_t drain_ms) {
    march_hcr_unit unit = {
        .slot = dispatch_name_id, .fn = fn_ptr, .impl_hash = impl_hash,
        .sig_hash = sig_hash, .kind = kind, .migrate_fn = migrate_fn,
        .migrate_msg_fn = NULL, .state_changed = 1, .msgs_changed = 0,
        .handle = NULL, .ring_idx = -1 };
    int r = march_hcr_activate(&unit, 1, epoch, drain_ms, 0, NULL);
    return r > 0 ? unit.ring_idx : -1;
}

void march_actor_broadcast_migrate(uint32_t dispatch_name_id,
                                   void *(*migrate_fn)(void *)) {
    if (!dispatch_name_id) return;
    size_t n = 0;
    hcr_target *t = hcr_snapshot(dispatch_name_id, &n);
    for (size_t i = 0; i < n; i++) {
        march_actor_meta *m = t[i].meta;
        march_reclaim_enter();
        march_proc *gt = meta_gt(m);
        hcr_inject_marker(gt, migrate_fn);
        march_reclaim_exit();
        march_decrc(m->actor);
        meta_put(m);   /* hcr_snapshot's pin */
    }
    free(t);
}

/* The per-target send, exposed so test/test_broadcast_migrate_leak.c can
 * drive the real send + conditional-free against an already-dead proc
 * (specs/todos/2026-08-18-broadcast-migrate-no-end-to-end-guard.md, option
 * 2). Returns march_sched_send's status, or -1 if the malloc failed. Every
 * migrate message ever allocated is counted in g_migrate_msgs_live and
 * uncounted at each of its three disposal sites (the DEAD path here, the
 * receive loop, march_actor_msg_dispose), so a leak on any path is a
 * non-zero march_migrate_msgs_live() after the fact. */
int march_actor_inject_migrate_msg(void *green_thread,
                                   void *(*migrate_fn)(void *)) {
    return hcr_inject_marker((march_proc *)green_thread, migrate_fn);
}

int64_t march_migrate_msgs_live(void) {
    return atomic_load_explicit(&g_migrate_msgs_live, memory_order_acquire);
}

/* Test seam: point an actor's meta at a scheduler proc without spawning a
 * real actor green thread, so a C test can put a PROC_DEAD proc where
 * march_actor_broadcast_migrate's Phase 1 filter will snapshot it. Never
 * called by generated code or the runtime itself. */
void march_test_actor_bind_green_thread(void *actor, void *proc) {
    march_reclaim_enter();   /* meta: resolved and used inside */
    march_actor_meta *meta = find_or_create_meta(actor);
    if (meta)
        atomic_store_explicit(&meta->green_thread, (march_proc *)proc,
                              memory_order_release);
    march_reclaim_exit();
}

void *march_test_actor_addr_of_pid(int64_t n) {
    march_pid_entry *pe = pid_entry(n);
    return pe ? pe->addr : NULL;
}

/* ── Lightweight task spawn ──────────────────────────────────────────────── */

/* Forward declarations for Result helpers defined later in this file. */
static void *mk_ok(void *value);
static void *mk_err(void *msg_str);
static void *mk_err_cstr(const char *msg);

/* Wrapper struct passed to the trampoline so it can access both the closure
 * and the Task heap object (to store the result on completion). */
typedef struct {
    void     *clo;   /* thunk closure pointer (ownership transferred from caller) */
    int64_t  *task;  /* Task heap object (weak ref — Task outlives the thread) */
    /* task_spawn_with_cancel's token (one reference, owned by this wrapper;
     * NULL for a plain task_spawn).  Checked once by the trampoline before
     * the closure runs: a token cancelled by then completes the Task as
     * cancelled without applying the closure. */
    march_cancel_token *tok;
} march_thunk_arg;

/* Green-thread trampoline for task_spawn thunk closures.
 * A March thunk closure has layout:
 *   offset  0..7 : ref count (i64)
 *   offset  8..11: tag (i32)
 *   offset 12..15: padding
 *   offset 16..23: apply fn ptr (fn(closure_ptr, i64) -> result_ptr)
 *
 * Called from the green-thread entry via march_sched_spawn.
 *
 * The Task object layout (48 bytes):
 *   word 0 (offset  0): ref count  (i64)
 *   word 1 (offset  8): tag+pad    (i32+i32)
 *   word 2 (offset 16): the task's state word (_Atomic int64_t; 0 = not
 *                        started).  Bit 0 (TASK_ST_RECORDED): the proc's PID
 *                        is in bits 3.., stored by the trampoline when it
 *                        first runs.  Bit 1 (TASK_ST_CANCEL_REQ): a
 *                        task_cancel_by_id landed before completion.  Bit 2
 *                        (TASK_ST_COMPLETED): the trampoline has finished;
 *                        from then on a cancel changes nothing.  A PID, never
 *                        the proc: the program holds a Task as long as it
 *                        likes, far past the proc's death, and a proc is
 *                        freed after its grace period.  Resolved by
 *                        march_task_cancel_by_id inside a critical section.
 *   word 3 (offset 24): result ptr  (field 1, written on completion)
 *   word 4 (offset 32): done flag   (_Atomic int64_t, 0=running, 1=done)
 *   word 5 (offset 40): in-scheduler waiter (_Atomic march_proc*, 0=none) —
 *                        see task_wait_done / march_thunk_trampoline below.
 *                        Bounded by the waiter's wait: it clears the word on
 *                        EVERY exit from task_wait_done, so a waiter that has
 *                        left (and may die) is never named here.
 *
 * Completion signalling: we write result to word 3 then release-store 1
 * into word 4, then wake any registered waiter (word 5).
 * march_task_await acquire-loads word 4 and never touches word 2 (which
 * names the proc by pid precisely because it outlives it).
 */
/* Foreign-thread task_await support: green threads park-and-wait (they must
 * never block an OS scheduler thread), but foreign threads (evloop pthreads)
 * previously busy-spun with sched_yield, burning a core per in-flight
 * request.  A single global condvar is broadcast on every task completion;
 * foreign waiters do a timed wait and re-check their own done flag, so a
 * broadcast that fires before a waiter registers is harmless (50ms bound). */
static pthread_mutex_t g_task_done_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_task_done_cv = PTHREAD_COND_INITIALIZER;

static void task_wait_done(int64_t *task) {
    if (march_sched_in_scheduler()) {
        /* Register ourselves as the task's waiter (word 5), then re-check
         * the done flag before parking — the standard check/register/
         * recheck sequence that closes the lost-wakeup race against
         * march_thunk_trampoline's completion store (see its comment).
         * Without the fast-path check up front, an already-done task would
         * still pay a park/wake round trip; without the recheck after
         * registering, a task that completes between our first check and
         * registering would park us with nobody left to wake us.
         *
         * Supersedes an earlier spin-then-sleep backoff here (wall-clock
         * CLOCK_MONOTONIC grace period before falling back to nanosleep):
         * that cut wasted CPU on a stalled wait but, A/B-tested against a
         * fork-join workload that crosses March's task-count scaling cliff
         * (~14K-22K concurrent task_spawns), didn't fix the underlying
         * throughput collapse — a LIFO local-deque starvation bug in
         * sched_loop kept genuine sibling work from ever being dispatched.
         * Parking properly (rather than periodically re-polling) removes
         * this proc from the dispatch loop entirely until there's an actual
         * reason to run it again, which addresses both issues at once. */
        march_proc *self = march_sched_current();
        for (;;) {
            if (atomic_load_explicit((_Atomic int64_t *)&task[4],
                                     memory_order_acquire) != 0) {
                /* Done: leave word 5 naming nobody.  On the first pass it
                 * holds no registration of ours (compare-exchange, so a
                 * second waiter's own registration is not erased); after a
                 * park it may still name us, and we are about to leave and
                 * may die, so the trampoline must not find us there.  (The
                 * trampoline loads and wakes inside a critical section, so a
                 * wake it already started is covered by the grace period.) */
                int64_t mine = (int64_t)(uintptr_t)self;
                atomic_compare_exchange_strong_explicit(
                    (_Atomic int64_t *)&task[5], &mine, 0,
                    memory_order_acq_rel, memory_order_relaxed);
                return;
            }
            /* SEQ_CST ON THE NEXT TWO OPERATIONS IS THE WHOLE FIX for the
             * long-standing ~1-in-20 missed-wakeup deadlock (specs/todos.md
             * "Scheduler fork-join").  This store-then-load and the
             * trampoline's mirror-image store(task[4])-then-load(task[5])
             * form a Dekker / store-buffering pair, and release/acquire does
             * NOT order a store before a subsequent load of a DIFFERENT
             * location.  Concretely, on ARMv8.3+ (Apple Silicon) clang
             * compiles memory_order_acquire to LDAPR — an RCpc load that is
             * architecturally allowed to complete before an earlier STLR
             * drains from the store buffer.  Both sides could therefore read
             * stale values simultaneously: we saw done==0 and parked forever
             * while the trampoline saw waiter==NULL and woke nobody — task
             * complete, waiter parked, exactly the lldb hang state.  This is
             * also why every prior analysis missed it: interleaving-based
             * reasoning implicitly assumes sequential consistency, TSan's
             * instrumentation strengthens the ordering enough to suppress
             * it, and MARCH_NUM_SCHEDULERS=1 removes the second thread.
             * seq_cst forces LDAR (RCsc), which cannot hoist above an
             * earlier STLR, closing the window on both sides.  (A
             * LockSupport-style wake permit in march_sched_wake was tried
             * first and measured useless — under this reordering the
             * trampoline never CALLS march_sched_wake at all, so no permit
             * scheme can help.) */
            atomic_store_explicit((_Atomic int64_t *)&task[5],
                                  (int64_t)(uintptr_t)self,
                                  memory_order_seq_cst);
            if (atomic_load_explicit((_Atomic int64_t *)&task[4],
                                     memory_order_seq_cst) != 0) {
                int64_t mine = (int64_t)(uintptr_t)self;
                atomic_compare_exchange_strong_explicit(
                    (_Atomic int64_t *)&task[5], &mine, 0,
                    memory_order_acq_rel, memory_order_relaxed);
                return;
            }
            march_sched_park_self();
            /* Resumed via march_sched_wake from the trampoline (or, in
             * principle, a spurious wake) — loop back and recheck rather
             * than assuming completion. */
        }
    }
    pthread_mutex_lock(&g_task_done_mu);
    while (atomic_load_explicit((_Atomic int64_t *)&task[4],
                                memory_order_acquire) == 0) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);          /* cond waits use REALTIME */
        ts.tv_nsec += 50 * 1000000L;                  /* 50ms re-check bound */
        if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }
        pthread_cond_timedwait(&g_task_done_cv, &g_task_done_mu, &ts);
    }
    pthread_mutex_unlock(&g_task_done_mu);
}

/* Tasks unwound by a hard drain deadline (march_sched_cancel_point). */
static _Atomic int64_t g_tasks_cancelled = 0;
#define MARCH_TASK_CANCELLED ((int64_t)0)
/* Task word 2, the state word (see the layout comment above). */
#define TASK_ST_RECORDED   ((int64_t)1)
#define TASK_ST_CANCEL_REQ ((int64_t)2)
#define TASK_ST_COMPLETED  ((int64_t)4)
#define TASK_ST_PID_SHIFT  3
static inline _Atomic int64_t *task_state(int64_t *task) {
    return (_Atomic int64_t *)&task[2];
}
/* Whether a FINISHED task (done flag seen) completed as cancelled: unwound or
 * never run (the sentinel in word 3), or cancelled while it ran (the result
 * in word 3 stays the Task's, released with it; no reader sees it).  Final
 * once the done flag is set: a cancel cannot set CANCEL_REQ after
 * COMPLETED, and the trampoline sets COMPLETED before the done flag. */
static inline int task_finished_cancelled(int64_t *task) {
    return task[3] == MARCH_TASK_CANCELLED
        || (atomic_load_explicit(task_state(task), memory_order_acquire)
            & TASK_ST_CANCEL_REQ) != 0;
}
int64_t march_tasks_cancelled(void) {
    return atomic_load_explicit(&g_tasks_cancelled, memory_order_relaxed);
}

static void march_thunk_trampoline(void *arg) {
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    march_thunk_arg *wa = (march_thunk_arg *)arg;
    void *clo = wa->clo;
    int64_t *task = wa->task;
    march_cancel_token *tok = wa->tok;
    free(wa);  /* free the small wrapper; clo and task are separately managed */
    /* task_spawn_with_cancel: a token already cancelled when the task first
     * runs (before the spawn, or between the spawn and now) means the
     * closure is never applied.  This is the token's only reader, so the
     * wrapper's reference is released here.  The skip used to live in the
     * scheduler's cancel_trampoline, which returned without calling this
     * trampoline at all: the Task was never marked done (task_await hung
     * forever) and the closure leaked. */
    int precancelled = tok && march_cancel_token_is_cancelled(tok);
    if (tok) march_cancel_token_unref(tok);
    /* Record our own proc handle in task[2] NOW, before executing the closure.
     * This closes the race where the spawning thread writes task[2] = p only
     * AFTER march_sched_spawn returns — a work-stealing scheduler can run
     * (and complete) this proc before the spawner gets CPU back. */
    if (task) {
        /* Record the pid and, in the same atomic step, see whether a cancel
         * already landed (task_cancel_by_id before the task first ran): then
         * the closure is never applied, as for a pre-cancelled token. */
        int64_t st = atomic_fetch_or_explicit(
            task_state(task),
            ((int64_t)march_sched_current()->pid << TASK_ST_PID_SHIFT) | TASK_ST_RECORDED,
            memory_order_acq_rel);
        if (st & TASK_ST_CANCEL_REQ) precancelled = 1;
    }
    typedef void *(*apply_fn_t)(void *, int64_t);
    apply_fn_t apply = *(apply_fn_t *)((char *)clo + 16);
    /* The cancellation landing (march_proc.task_jmp; DD step-6 follow-up 4):
     * a hard drain deadline unwinds a task here from its next cancellation
     * point, and its Task completes with the same "cancelled" error
     * march_task_cancel_by_id stores.  What the unwound frames held is not
     * released (as for a panic). */
    march_proc *self = march_sched_current();
    jmp_buf cancel_jmp;
    volatile int cancelled = 0;
    void *volatile result = NULL;
    if (precancelled) {
        /* The closure is ours and is never applied, so its apply function
         * never releases it (see the note on $clo at the end): release it
         * here, with its captures: march_clo_release runs the compiler's
         * registered capture-release for the closure's type (plain
         * march_decrc would free the cell and leak every capture).  A
         * capture-free closure is an immortal static global natively, where
         * this is a no-op. */
        march_clo_release(clo);
        cancelled = 1;
    } else {
        if (self) self->task_jmp = &cancel_jmp;
        if (_setjmp(cancel_jmp) == 0) {
            result = apply(clo, (int64_t)0);
        } else {
            march_frame_unwind(frame_mark);
            march_cap_unwind(auth_mark);
            cancelled = 1;
            /* Counts drain-deadline unwinds only, not pre-cancelled skips. */
            atomic_fetch_add_explicit(&g_tasks_cancelled, 1, memory_order_relaxed);
        }
        if (self) self->task_jmp = NULL;
    }
    if (task && cancelled) {
        /* MARCH_TASK_CANCELLED: the one even value task[3] can hold (every
         * real result is tagged odd below), which march_task_await turns
         * into Err("cancelled") and task_await_unwrap into a panic. */
        task[3] = MARCH_TASK_CANCELLED;
    }
    if (task) {
        /* Tag the result for the uniform March value convention: scalars (Int,
         * Bool, Unit) are returned as raw i64 by the apply function, but the
         * Ok(n) destructure path loads the field as ptr and applies a conditional
         * ashr-1 untag.  Tag all results as (raw << 1) | 1 so the untag recovers
         * the original value.  Heap pointers fit in 63 bits on all supported
         * targets (ARM64/x86-64 use ≤48-bit user-space addresses), so the shift
         * is lossless. */
        if (!cancelled) {
            int64_t raw = (int64_t)(uintptr_t)result;
            task[3] = (raw << 1) | (int64_t)1; /* tagged result at offset 24 */
            /* A heap result stays the Task's (see the MARCH_TASK_TAG case of
             * march_run_resource_dtor_slow); each read takes its own
             * reference. Decided now, while the result is still ours:
             * published by the done store below. */
            if (IS_HEAP_PTR(result))
                ((march_hdr *)task)->pad = MARCH_TASK_OWNS_RESULT;
        }
        /* From here a cancel changes nothing.  A cancel that landed while the
         * closure ran (it was not at a cancellation point) has set
         * CANCEL_REQ: the result just stored stays the Task's (released with
         * it) and every reader answers cancelled (task_finished_cancelled). */
        atomic_fetch_or_explicit(task_state(task), TASK_ST_COMPLETED,
                                 memory_order_acq_rel);
        /* SEQ_CST store + SEQ_CST load: this store(task[4])-then-load(task[5])
         * is one half of a Dekker / store-buffering pair with task_wait_done's
         * store(task[5])-then-load(task[4]) — see the long comment there.
         * The previous release/acquire pair allowed BOTH sides' loads to read
         * stale values on ARMv8.3+ (clang's acquire = LDAPR, an RCpc load
         * that may complete before an earlier STLR drains), which is the
         * ~1-in-20 missed-wakeup deadlock: we read waiter==NULL and woke
         * nobody while the waiter read done==0 and parked forever.  The
         * comment that used to live here — "a missed wake here is harmless
         * because the waiter's recheck catches done=1" — was the bug in
         * prose form: that recheck reasoning only holds under sequential
         * consistency, which release/acquire does not provide for a
         * store-then-load pair on different addresses.  seq_cst (STLR + LDAR,
         * RCsc) restores exactly the ordering the reasoning assumed, and the
         * store still carries the task[3]-before-done publication the release
         * store provided (seq_cst is a superset).  march_sched_wake remains a
         * safe no-op if the waiter is NULL or not yet parked. */
        atomic_store_explicit((_Atomic int64_t *)&task[4], 1,
                              memory_order_seq_cst);
        /* Load and wake inside one critical section: the waiter may leave
         * task_wait_done (spurious wake, sees done) and die between our load
         * and our wake; the section keeps its proc from being freed until
         * the wake is over. */
        march_reclaim_enter();
        march_proc *waiter = (march_proc *)(uintptr_t)atomic_load_explicit(
            (_Atomic int64_t *)&task[5], memory_order_seq_cst);
        if (waiter) march_sched_wake(waiter);
        march_reclaim_exit();
        /* Wake any foreign (non-scheduler) threads parked in task_wait_done's
         * timed wait.  Touches no task fields, so it is safe to do before or
         * after the decrc below; placed here to keep the "signal completion"
         * steps together. */
        pthread_mutex_lock(&g_task_done_mu);
        pthread_cond_broadcast(&g_task_done_cv);
        pthread_mutex_unlock(&g_task_done_mu);
        /* Drop the trampoline's RC hold taken at spawn time (see incrc in
         * march_task_spawn_thunk).  If the caller already dropped their handle
         * (fire-and-forget), this is the last reference and frees the object.
         * If the caller still holds the handle, this drops RC from 2 → 1. */
        march_decrc(task);
    }
    /* No march_decrc(clo) here. lib/tir/perceus.ml's insert_apply_fn_clo_drop
     * (see lib/tir/borrow.ml's $clo-ownership pin) now makes a CAPTURING
     * thunk's own apply function release its one reference to $clo
     * internally, as the last thing it does before returning. Decrementing
     * it again here double-consumed that single reference — confirmed via a
     * single-capture task_spawn thunk called through this trampoline,
     * SIGABRT("RC underflow") on every run before this fix, clean after.
     * A CAPTURE-FREE thunk's apply function does NOT drop $clo (see the
     * fv-extraction guard in insert_apply_fn_clo_drop) because natively its
     * closure is llvm_emit's immortal static global, where a decrement was
     * always a no-op — so removing this decrc changes nothing for that case
     * either. (Under the REPL/JIT a capture-free closure is a real
     * allocation and this removal does leave it unreleased when spawned via
     * task_spawn from a fragment — a narrow, documented leak, not a crash;
     * see specs/todos.md.) */
    march_sched_exit();
}

/* Spawn a thunk closure (fn () -> T) as an async green thread.
 *
 * Layout of the returned Task object (48 bytes):
 *   offset  0..7 : ref count (i64)
 *   offset  8..11: tag = 0 (i32)
 *   offset 12..15: padding
 *   offset 16..23: field 0 = tagged PID of the green thread (for cancel)
 *   offset 24..31: field 1 = result ptr (written by trampoline on exit)
 *   offset 32..39: done flag (atomic, 0=running, 1=done)
 *   offset 40..47: in-scheduler waiter (atomic march_proc*, 0=none)
 *
 * The caller can pass this to task_await / kill. */
void *march_task_spawn_thunk(void *clo_ptr) {
    int expected = 0;
    if (atomic_compare_exchange_strong_explicit(
            &g_sched_initialized, &expected, 1,
            memory_order_acq_rel, memory_order_acquire)) {
        march_sched_init();
        /* Every site that can win this CAS must register the callbacks —
         * whichever one wins is the ONLY one that runs, so a site that skips
         * this leaves them unregistered for the life of the process. Reached
         * first whenever a task_spawn precedes both march_spawn_main and any
         * actor spawn, which is exactly what a REPL/JIT session or a
         * --compile-so embedding does (neither emits the @main wrapper that
         * calls march_spawn_main). See march_register_sched_callbacks. */
        march_register_sched_callbacks();
    }
    /* Perceus treats task_spawn as a consuming call: the caller transfers its
     * reference to the task.  No IncRC needed here; the closure's existing
     * rc=1 is the task's reference, released by march_decrc in the trampoline. */
    march_ensure_sched_started();   /* start background scheduler if needed */
    /* Allocate Task at 48 bytes (header + proc ptr + result ptr + done flag
     * + in-scheduler waiter — see task_wait_done). */
    int64_t *task = (int64_t *)march_alloc(48);
    if (task) ((march_hdr *)task)->tag = MARCH_TASK_TAG;  /* see march_run_resource_dtor */
    /* march_alloc does not zero (2026-10-02): proc handle, result, done flag
     * and waiter all start at 0 by these stores, which happen BEFORE the
     * spawn publishes the object -- see the race note below. */
    if (task) { task[2] = 0; task[3] = 0; task[4] = 0; task[5] = 0; }
    /* Extra RC hold for the trampoline's wa->task raw pointer.  The caller
     * owns RC=1; this bumps to RC=2 so a fire-and-forget drop (RC→1) doesn't
     * free the object before the trampoline writes the result. */
    if (task) march_incrc(task);
    march_thunk_arg *wa = (march_thunk_arg *)malloc(sizeof(march_thunk_arg));
    if (!wa) { return (void *)task; }
    wa->clo  = clo_ptr;
    wa->task = task;
    wa->tok  = NULL;
    /* Publish the proc LAST.  Once march_sched_spawn returns, a work-stealing
     * scheduler on another OS thread may already be running march_thunk_trampoline
     * for this proc — which writes task[2] (proc handle), task[3] (result) and
     * task[4] (done flag).  Any store to the task object here, AFTER the spawn,
     * therefore races the trampoline with no synchronization between them and
     * can clobber a completed result/done flag back to zero (confirmed by
     * ThreadSanitizer: march_runtime.c:1833 write vs this site).  There is
     * nothing left to write: the four words were zeroed above, before the
     * spawn, and the trampoline records task[2] itself as its first action
     * (see march_thunk_trampoline).  Leave the task untouched from here. */
    (void)march_sched_spawn(march_thunk_trampoline, wa);
    return (void *)task;
}

/* Wait for a task to complete and return Ok(result).
 *
 * Spins on the task-embedded done flag (word 4) until the trampoline
 * release-stores 1 into it.  It never looks at the proc (word 2, now a pid):
 * reading a dead proc's status here once caused a use-after-free where
 * calloc reuse zeroed the freed memory, making p->status read as
 * PROC_RUNNABLE (0) forever. */
/* The answer to a read of a FINISHED task: Err("cancelled"), or a fresh
 * Ok cell holding task[3] as stored (tagged; the compiled call site untags
 * the field, Llvm_emit_task.normalise_task_result).  The Task keeps its own
 * reference to a heap result (MARCH_TASK_OWNS_RESULT), so the Ok cell takes
 * one of its own: any number of reads may each release theirs. */
static void *task_result_ok(int64_t *task) {
    int64_t slot = task[3];
    /* "cancelled": the interpreter's text (lib/eval/eval.ml task_await). */
    if (task_finished_cancelled(task)) return mk_err_cstr("cancelled");
    march_incrc((void *)(intptr_t)(slot >> 1));   /* no-op for a scalar */
    return mk_ok((void *)(uintptr_t)slot);
}

void *march_task_await(void *task_obj) {
    if (!task_obj) return mk_err_cstr("task_await: null task");
    int64_t *task = (int64_t *)task_obj;
    task_wait_done(task);
    return task_result_ok(task);
}

/* Non-blocking task_await: NULL while the task is still running, else
 * exactly what march_task_await would answer (Ok(result) or
 * Err("cancelled")).  NULL is Option's niche None for an
 * Option(Result(..)) (Result is a boxed type), so the running case costs one
 * acquire load and allocates nothing; the compiled call site re-encodes it
 * where Option is boxed (a program that declares its own Option).
 *
 * Never waits, never registers as the task's waiter (word 5), never touches
 * the proc: it reads only the done flag (word 4) and, once that is set, the
 * result (word 3), which the trampoline wrote before its release of word 4.
 * The Task is borrowed (lib/tir/borrow.ml), so polling every frame costs no
 * refcount traffic.  Once done the result word does not change (except to
 * cancelled, see march_task_cancel_by_id), so repeated polls
 * and a later task_await answer the same thing; each Some answer is a fresh
 * Ok cell holding its own reference to the result, as each await's is. */
void *march_task_poll(void *task_obj) {
    if (!task_obj) return mk_err_cstr("task_poll: null task");
    int64_t *task = (int64_t *)task_obj;
    if (atomic_load_explicit((_Atomic int64_t *)&task[4],
                             memory_order_acquire) == 0)
        return NULL;
    return task_result_ok(task);
}

/* Like march_task_await, but returns the tagged result value directly
 * (no Ok wrapper).  Used by task_await_unwrap to avoid allocating an
 * intermediate Ok object.  The caller (LLVM emit) applies the conditional
 * ashr untag to recover the original scalar or heap-pointer value. */
void *march_task_await_value(void *task_obj) {
    if (!task_obj) return (void *)1; /* tagged Unit/null */
    int64_t *task = (int64_t *)task_obj;
    task_wait_done(task);
    /* unwrap of a cancelled task: as unwrapping any Err. */
    if (task_finished_cancelled(task))
        march_panic_owned(march_string_lit("task cancelled", 14));
    return (void *)(uintptr_t)task[3]; /* tagged result */
}

/* Spawn a thunk closure with an associated cancel token.
 * If tok is non-NULL, march_thunk_trampoline checks it once, before applying
 * the closure: a token cancelled by then completes the Task as cancelled
 * (task_await answers Err("cancelled")) and releases the closure unapplied.
 * Behaves like march_task_spawn_thunk otherwise.  The token is borrowed
 * (lib/tir/borrow.ml): the trampoline's wrapper takes its own reference.
 *
 * Not spawned through march_sched_spawn_with_cancel: its cancel_trampoline
 * skips the user function outright on a cancelled token, and this user
 * function is the one that marks the Task done. */
void *march_task_spawn_with_cancel_thunk(void *clo_ptr, void *tok_ptr) {
    int expected = 0;
    if (atomic_compare_exchange_strong_explicit(
            &g_sched_initialized, &expected, 1,
            memory_order_acq_rel, memory_order_acquire)) {
        march_sched_init();
        /* Same reasoning as march_task_spawn_thunk's call just above. */
        march_register_sched_callbacks();
    }
    march_ensure_sched_started();
    int64_t *task = (int64_t *)march_alloc(48);  /* see march_task_spawn_thunk layout */
    if (task) ((march_hdr *)task)->tag = MARCH_TASK_TAG;
    /* Zero the four payload words before publishing -- march_alloc does not
     * (see march_task_spawn_thunk). */
    if (task) { task[2] = 0; task[3] = 0; task[4] = 0; task[5] = 0; }
    if (task) march_incrc(task);  /* trampoline's RC hold — see march_task_spawn_thunk */
    march_thunk_arg *wa = (march_thunk_arg *)malloc(sizeof(march_thunk_arg));
    if (!wa) { return (void *)task; }
    wa->clo  = clo_ptr;
    wa->task = task;
    march_cancel_token *tok = (march_cancel_token *)tok_ptr;
    if (tok) march_cancel_token_ref(tok);   /* the wrapper's reference */
    wa->tok  = tok;
    /* Publish the proc LAST — see march_task_spawn_thunk for why storing into
     * the task object after the spawn races the trampoline.  The payload was
     * zeroed above and the trampoline records task[2] itself. */
    (void)march_sched_spawn(march_thunk_trampoline, wa);
    return (void *)task;
}

/* Cancel a task.  Before it starts, or while it runs, the task completes as
 * cancelled: march_task_await answers Err("cancelled").  A task that is not
 * at a cancellation point runs to the end; its result stays the Task's and
 * is released with it.  After it completed, a cancel does nothing.
 * (specs/progress/2026-12-15-compiled-task-cancel-by-id-races-task-start.md)
 *
 * The decision is one CAS on the state word (word 2) against the
 * trampoline's two fetch_or's: whichever of "cancel requested" and
 * "completed" lands first wins.  This used to store the cancelled sentinel
 * into the result word (word 3) instead, and returned without doing anything
 * when the pid was not recorded yet: a task cancelled before it was
 * dispatched ran and answered Ok, and one cancelled while running had the
 * sentinel overwritten by its result. */
void march_task_cancel_by_id(void *task_obj) {
    if (!task_obj) return;
    int64_t *task = (int64_t *)task_obj;
    int64_t handle = atomic_load_explicit(task_state(task), memory_order_acquire);
    for (;;) {
        if (handle & (TASK_ST_COMPLETED | TASK_ST_CANCEL_REQ)) return;
        if (atomic_compare_exchange_weak_explicit(
                task_state(task), &handle, handle | TASK_ST_CANCEL_REQ,
                memory_order_acq_rel, memory_order_acquire))
            break;
    }
    if (!(handle & TASK_ST_RECORDED)) return;   /* not started yet */
    march_reclaim_enter();
    march_proc *p = march_sched_find(handle >> TASK_ST_PID_SHIFT);   /* NULL: already reaped */
    if (p) {
        /* Only from RUNNABLE or RUNNING (compare-exchange, not a blind
         * store).  A blind DEAD landing between a park's PROC_PARKED store
         * and its swapcontext made sched_loop REAP a proc that was still
         * registered as a waiter (Task word 5, a BLOCK waiter list, an
         * fd-wait entry, a timer): with reclaimed procs that is a
         * use-after-free, and before them it already recycled a live
         * stack.  From RUNNABLE the dispatch claim runs the proc to
         * completion as before; from RUNNING its next yield overwrites the
         * DEAD as before. */
        march_proc_status st = atomic_load_explicit(&p->status, memory_order_acquire);
        while ((st == PROC_RUNNABLE || st == PROC_RUNNING)
               && !atomic_compare_exchange_weak_explicit(
                      &p->status, &st, PROC_DEAD,
                      memory_order_acq_rel, memory_order_acquire))
            ;
    }
    march_reclaim_exit();
}

/* Read an int64 state field by 0-based index from an actor struct.
 *
 * The March programmer passes index 0 for the first state field, 1 for the
 * second, etc. (same as the eval interpreter).  The compiled actor struct
 * layout adds a 4-word header before the state fields:
 *
 *   word 0: rc          (reference count — from march_hdr)
 *   word 1: tag+pad     (GC tag — from march_hdr)
 *   word 2: $dispatch   (TIR field index 0 — closure ptr for message dispatch)
 *   word 3: $alive      (TIR field index 1 — 1=alive, 0=dead)
 *   word 4+: state fields in alphabetical order (TIR field indices 2+)
 *
 * We therefore add 4 to translate the caller's 0-based state-field index
 * into the correct word offset in memory. */
int64_t march_actor_get_int(void *actor, int64_t index) {
    return ((int64_t *)actor)[index + 4];
}

/* Delegate to the green thread scheduler.  Runs all spawned green threads
 * until they all complete (all actors have exited their loops).
 *
 * If march_spawn() already started a background scheduler thread (the common
 * case when the main thread is blocked in the HTTP event loop), we join that
 * thread instead of running the scheduler inline.  This ensures orderly
 * shutdown: the background thread drives all actors to completion, then the
 * join returns and the program exits normally. */
void march_run_scheduler(void) {
    /* The observe socket (march_observe.h): started on the main OS thread
     * when MARCH_OBSERVE_SOCKET (or MARCH_HOT_RELOAD_SOCKET) is set.  Once
     * only; a no-op otherwise.  A compiled program already started it in
     * spawn_main_impl, before `main` could run (see the comment there); this
     * call covers hosts that run the scheduler without march_spawn_main.  The
     * snapshot verbs register first: registration closes when it starts. */
    march_observe_snapshot_install();
    march_observe_maybe_start();
    if (atomic_load_explicit(&g_sched_bg_started, memory_order_acquire)) {
        /* Signal workers to stop accepting new work, then join. */
        march_sched_request_shutdown();
        pthread_join(g_sched_bg_thread, NULL);
        atomic_store_explicit(&g_sched_bg_started, 0, memory_order_relaxed);
        atomic_store_explicit(&g_sched_initialized, 0, memory_order_release);
        return;
    }
    if (g_in_scheduler) return;
    g_in_scheduler = 1;
    /* Publish that an inline scheduler is running BEFORE march_sched_run()
     * starts workers.  Ordering: this store happens-before the workers start,
     * which happens-before the main green thread runs, which happens-before
     * any evloop pthread exists — so evloop-origin march_ensure_sched_started
     * calls always observe the flag.  A theoretical window exists only for
     * foreign threads created before march_run_scheduler() is entered, which
     * do not occur in compiled-program startup (main itself is the first
     * green thread). */
    atomic_store_explicit(&g_sched_inline_running, 1, memory_order_release);
    march_sched_request_shutdown();
    march_sched_run();
    atomic_store_explicit(&g_sched_inline_running, 0, memory_order_release);
    g_in_scheduler = 0;
    atomic_store_explicit(&g_sched_initialized, 0, memory_order_release);
}

/* Actor-event tracing (march_trace.h): a message march_send refused.  The
 * armed word is the whole disarmed cost; the rest runs only while a session
 * records Dropped events.  The target's proc is gone or going, so the hook
 * gets its pid index (the tombstone resolves it) and matches by pid list.
 * [msg] is still ours (not yet released) and is read only for its tag. */
static inline void trace_drop_actor(void *actor, void *msg, int reason) {
    if (__builtin_expect(atomic_load_explicit(&g_introspect_armed,
                                              memory_order_relaxed) != 0, 0))
        march_trace_ev_dropped(march_sched_current(), NULL,
                               march_pid_index_of(actor), msg, reason);
}

/* Send a message to an actor.
 *
 * RC contract: we do NOT call march_incrc on msg.  Perceus at the call site
 * either transfers ownership (msg not used after send → no extra incrc) or
 * has already incremented (msg used after send → incrc before the call).
 * Either way we receive exactly one reference.  The dispatch function's own
 * Perceus instrumentation decrements it after unpacking.
 *
 * Returns Option(Unit): None (tag=0) if actor is dead, Some(()) (tag=1) if
 * the message was enqueued.
 */
/* Defined with the open-call table (Open calls, below). */
static void reply_slots_moved(void *msg, int64_t target_pid, int target_alive);

void *march_send(void *actor, void *msg) {
    if (!actor_alive_load(actor)) {
        /* Actor dead: release the reference we were given. */
        trace_drop_actor(actor, msg, 0 /* dead */);
        reply_slots_moved(msg, 0, 0);
        march_decrc(msg);
        void *none = march_alloc(16);
        return none;
    }

    /* The hot path's whole reclamation cost: the meta and the proc are
     * resolved, and gt handed to march_sched_send, inside one critical
     * section (a TLS counter on a scheduler thread), and neither is used
     * after it.  A dead target's meta is unlinked (find_meta misses) and its
     * green_thread reads as NULL once it has exited: both are DEAD.
     *
     * find_meta, not find_or_create_meta: a send can only race spawn if the
     * pid escaped before march_spawn returned, which the lowering forbids
     * (march_spawn creates the meta before returning the pid) — so a NULL
     * meta here means the actor was never spawned or has died. This is what
     * keeps march_send off g_tbl_mu entirely. */
    march_reclaim_enter();
    march_actor_meta *meta = find_meta(actor);
    /* A draining actor takes no new work: that is what makes `stop` a
     * shutdown rather than a pause. Rejected here rather than inside
     * march_sched_send so the message is never enqueued and never handed to
     * the mailbox disposer -- MARCH_SEND_DRAINING, distinct at the C level
     * from MARCH_SEND_DEAD and MARCH_SEND_DROPPED. March's `send` returns
     * Option(Unit), so it reports this the way it reports a dead target:
     * None, i.e. "not accepted". */
    if (meta && atomic_load_explicit(&meta->draining, memory_order_acquire)) {
        trace_drop_actor(actor, msg, 1 /* draining */);
        march_reclaim_exit();
        reply_slots_moved(msg, 0, 0);
        march_decrc(msg);
        void *none = march_alloc(16);
        return none;
    }
    march_proc *gt = meta ? meta_gt(meta) : NULL;
    /* Before the send: once enqueued the target may consume and free it. */
    if (gt) reply_slots_moved(msg, gt->pid, 1);
    int send_rc = gt ? march_sched_send(gt, msg) : MARCH_SEND_DEAD;
    if (send_rc == MARCH_SEND_DEAD) trace_drop_actor(actor, msg, 0 /* dead */);
    march_reclaim_exit();
    if (send_rc == MARCH_SEND_DEAD) {
        /* Actor died in the window between the checks above and the send;
         * march_sched_send did not enqueue or dispose the message (dead
         * targets are rejected before either happens), so we still own the
         * one reference we were given. */
        reply_slots_moved(msg, 0, 0);
        march_decrc(msg);
        void *none = march_alloc(16);
        return none;
    }
    /* MARCH_SEND_OK or MARCH_SEND_DROPPED: fire-and-forget semantics are
     * preserved either way — on DROPPED the mailbox's overflow policy already
     * handed the message to march_sched_send's registered disposer (Task 14),
     * so we must NOT decrc it again here. Shedding is observable via
     * Scheduler.dropped_messages(), not via this return value. */

    /* Return Some(()): ONE shared, immortal cell rather than a fresh
     * allocation per send.  The result is almost always discarded, and since a
     * discarded `send` result is now released (it used to leak, see
     * specs/progress/2026-10-01-compiled-actor-and-nominal-record-leaks.md),
     * a fresh cell cost an allocation AND a free on every send: +16% on
     * bench/actors/fanin_flood.  Immortal (march_decrc skips it), never reused
     * in place (FBIP's rc == 1 test is false), and it carries no heap child.
     * Layout: header {rc, tag = 1 (Some), pad = 0}, one Unit field (0). */
    static int64_t g_send_some_cell[3] __attribute__((aligned(16))) = {
        MARCH_RC_IMMORTAL, 1, 0 };
    return g_send_some_cell;
}

/* ── send_after / cancel_timer (specs/progress/2026-08-12-language-level-
   timers.md) ──────────────────────────────────────────────────────────── */
/* A TimerRef's single field: cancelled (0/1), at offset 16 (right after the
 * 16-byte march_hdr) — see MARCH_TIMER_TOKEN_TAG's doc comment in
 * march_runtime.h for the full RC design. Accessed directly (not via the
 * MARCH_FIELD macro, defined just below this point) since this function
 * comes first in file order. */
#define MARCH_TIMER_TOKEN_CANCELLED(tok) (((int64_t *)(tok))[2])

/* Registered with the scheduler below (march_sched_set_timer_token_ops) so
 * march_scheduler.c can check/release a SEND-kind timer entry's token
 * without depending on March's GC internals — same rationale, and same
 * indirection shape, as march_sched_set_msg_dtor / march_actor_msg_dispose
 * just above. */
static int64_t march_timer_token_is_cancelled(void *tok) {
    return atomic_load_explicit((_Atomic int64_t *)&MARCH_TIMER_TOKEN_CANCELLED(tok),
                                 memory_order_acquire);
}
static void march_timer_token_release(void *tok) {
    march_decrc(tok);
}

/* Register every scheduler callback the runtime layer supplies (the message
 * dtor for undelivered/orphaned mailbox messages, Task 14; the timer-token
 * ops for send_after/cancel_timer, this feature) in one place, so no
 * lazy-init call site can register only some of them and silently leave the
 * rest permanently unregistered for the life of the process — exactly the
 * bug this helper replaces: before it, march_spawn_common called
 * march_sched_set_msg_dtor directly, but march_spawn_main (which runs
 * first, and hence wins the CAS, in every normal compiled program) called
 * nothing.
 *
 * ALL FOUR sites that CAS g_sched_initialized 0->1 must call this, because
 * exactly one of them wins and the losers' bodies never run:
 *   - march_spawn_main                    (compiled @main; wins normally)
 *   - march_spawn_common                  (actor spawned before @main)
 *   - march_task_spawn_thunk              (task_spawn before either)
 *   - march_task_spawn_with_cancel_thunk  (ditto, with a cancel token)
 * The last two matter for the REPL/JIT and --compile-so embedding paths,
 * which never emit the @main wrapper that calls march_spawn_main, so a
 * leading task_spawn there is genuinely the first site reached. Adding a
 * fifth CAS site without calling this reintroduces the bug. */
static void march_register_sched_callbacks(void) {
    /* Task 14: give the scheduler a real disposer for messages it never
     * delivers (mailbox-overflow drops, and every message still queued
     * in a proc's mailbox when it is reaped dead) instead of leaking
     * them. See march_actor_msg_dispose's own comment for the two
     * message shapes it discriminates between, and the re-entrancy
     * contract on march_sched_set_msg_dtor for why the scheduler always
     * calls this with no scheduler lock held. */
    march_sched_set_msg_dtor(march_actor_msg_dispose);
    march_sched_set_marker_dtor(hcr_marker_dtor);
    /* send_after/cancel_timer (specs/progress/2026-08-12-language-level-
     * timers.md): give the scheduler's timer heap a way to check/release
     * a SEND-kind entry's TimerRef token without depending on March's GC
     * internals — same rationale as the message dtor just above. */
    march_sched_set_timer_token_ops(march_timer_token_is_cancelled,
                                    march_timer_token_release);
}

/* send_after(pid, msg, delay_ms) : TimerRef — see march_runtime.h's doc
 * comment on the declaration for the RC contract.
 *
 * actor is resolved to its current green thread ONCE, here, exactly like
 * march_send above — NOT re-resolved at fire time. If the actor is
 * respawned (e.g. a supervised restart) before the deadline, this timer
 * still targets the ORIGINAL process instance, which by then reads DEAD;
 * march_sched_send_after/timer_service treat that uniformly with "never
 * spawned" (gt == NULL) and "died before firing" — the message is disposed,
 * never silently redirected to the new instance. This matches march_send's
 * own pid-is-a-process-identity semantics and needs no extra bookkeeping.
 *
 * delay_ms <= 0 fires on the next timer_service tick (deadline = now). */
void *march_send_after(void *actor, void *msg, int64_t delay_ms) {
    void *tok = march_alloc(16 + 8);
    ((march_hdr *)tok)->tag = MARCH_TIMER_TOKEN_TAG;
    MARCH_TIMER_TOKEN_CANCELLED(tok) = 0;
    /* Second reference: the timer heap's own hold, released by
     * march_timer_token_release (via the registered ops) when timer_service
     * pops this entry — fired or not. The first reference (rc=1 from
     * march_alloc) is the one we return to the caller below. */
    march_incrc(tok);

    int64_t deadline = march_now_ms() + (delay_ms > 0 ? delay_ms : 0);
    /* The entry keeps gt's pid, not gt (march_sched_send_after), so gt is
     * needed only inside this critical section. */
    march_reclaim_enter();
    march_actor_meta *meta = find_meta(actor);
    march_proc *gt = meta ? meta_gt(meta) : NULL;
    march_sched_send_after(gt, msg, tok, deadline);
    march_reclaim_exit();
    return tok;
}

/* task_cancel_token_new() : CancelToken -- a march_alloc'd cell, rc=1, owned
 * by the caller (see struct march_cancel_token in march_scheduler.h for why it
 * must be a real March cell and not a malloc'd struct). */
march_cancel_token *march_cancel_token_new(void) {
    march_cancel_token *tok = (march_cancel_token *)march_alloc(sizeof(march_cancel_token));
    tok->tag = MARCH_CANCEL_TOKEN_TAG;
    atomic_init(&tok->cancelled, 0);
    return tok;
}

/* cancel_timer(ref) — see march_runtime.h's doc comment for the RC
 * contract: consumes (and releases) the one reference to tok it receives. */
void march_timer_cancel(void *tok) {
    if (!tok) return;
    atomic_store_explicit((_Atomic int64_t *)&MARCH_TIMER_TOKEN_CANCELLED(tok),
                          1, memory_order_release);
    march_decrc(tok);
}

/* ── Heap layout helpers (used by actor_call and file I/O) ────────────── */
/* Header layout: rc(8) | tag(4) | pad(4) | fields... */
#define MARCH_FIELD(obj, i) (((int64_t *)(obj))[2 + (i)])
#define MARCH_FIELD_PTR(obj, i) ((void *)MARCH_FIELD(obj, i))
#define MARCH_SET_TAG(obj, t) (((march_hdr *)(obj))->tag = (int32_t)(t))

/* ── Actor.call / Actor.reply (synchronous messaging) ────────────────── */

/* Correlation-checked replies (actor-system hardening, task 4): a call that
 * times out leaves its reply-in-flight — the handler may still deliver a
 * late reply after the caller has moved on to a SECOND call. Without a
 * correlation id, that late reply lands in the (still-live, per-call-owning)
 * caller's mailbox and is handed back as the answer to the unrelated second
 * call. Every reply is now wrapped in an envelope carrying the correlation
 * id minted for that specific march_actor_call invocation, and the receive
 * loop discards any envelope whose corr doesn't match the call it belongs to.
 *
 * Tag choice: 0x00CA11ED sits below the F19 global ctor-tag floor
 * (0x01000000 — see the call_tags comment above) so it can never collide
 * with a real user/stdlib constructor tag, and it doesn't collide with the
 * other reserved sentinel tags either: MARCH_STRING_TAG/-1, MARCH_RESOURCE_TAG/-2,
 * and MARCH_FLOAT_TAG/-3 (all negative int32, checked as literal != this one)
 * or MARCH_MIGRATE_TAG (0x4D494752, a different int64-typed protocol tag on
 * migration messages, not on this struct's int32 header tag field). */
#define MARCH_CALL_REPLY_TAG 0x00CA11ED
/* The error envelope: field 0 = corr, field 1 = why, a CALLERR_* tag
 * (march_runtime.h; tagged), field 2 = Actor.abandon's reason String, or a
 * tagged 0 for none.  Sent by open_call_fail; the wait turns it into the
 * value the call returns as Err (call_err_result). */
#define MARCH_CALL_ERR_TAG 0x00CA11EE
static _Atomic int64_t g_next_call_corr = 1;

/* ── Open calls ──────────────────────────────────────────────────────────
 *
 * A caller blocked in Actor.call waits for an envelope that only its reply
 * channel (the reply-ref, MARCH_REPLY_REF_TAG) can produce.  When the channel
 * is lost, nothing used to tell the caller, which waited out its whole
 * timeout.  Three ways to lose one, and why a free hook alone does not see
 * them all:
 *
 *   - the handler returns without replying: the ref's last release reaches
 *     march_run_resource_dtor_slow (reply_ref_freed below);
 *   - the call message is dropped unread (a full DROP_NEW mailbox, a DROP_OLD
 *     eviction, a dead actor's drain): march_actor_msg_dispose frees the
 *     message shallowly, so its ref is never released.  Each call message is
 *     recorded by address while it is queued (call_msgs) so the dispose path
 *     can find it (call_msg_lost);
 *   - the actor holding the channel dies with it in its state or mid-handler
 *     (a supervised panic releases neither): the scheduler fails every call a
 *     dead actor held when it reaps its proc (march_open_calls_actor_died).
 *
 * So the runtime keeps corr -> (caller pid, holder pid, tracked) for every
 * call in flight.  A reply, an abandon, or the caller's timeout closes the
 * entry; any of the losses above fails it, which closes it and sends the
 * caller a MARCH_CALL_ERR_TAG envelope.  Whoever closes the entry first wins:
 * a late reply after a timeout, or a free after a reply, finds it gone.  A ref
 * kept with march_actor_reply_retain is untracked: it may be anywhere now, so
 * the death sweep leaves it alone (its free still fails it).
 *
 * Both tables are open-addressed hashes under one mutex, never held across a
 * send, a free or a switch.  The counts are read unlocked so the common case
 * (no call in flight) costs one load on each path above. */
typedef struct {
    int64_t key;      /* corr, or a call message's address */
    int64_t caller;   /* calls: caller pid.  call_msgs: the corr */
    int64_t holder;   /* calls: proc pid of the actor holding the channel */
    int32_t tracked;  /* calls: 0 once retained (the death sweep skips it) */
    int32_t state;    /* 0 empty, 1 full, 2 deleted */
} oc_slot;

typedef struct {
    oc_slot *s;
    int64_t cap, n, used;   /* used = full + deleted */
} oc_table;

static pthread_mutex_t g_oc_mu = PTHREAD_MUTEX_INITIALIZER;
static oc_table g_calls, g_call_msgs;
/* pid -> how many entries of g_calls name it, as caller or holder (the count
 * is in oc_slot.caller).  Every green thread that ends asks whether it had a
 * call open; without this each one scanned all of g_calls, so a server whose
 * requests each make a call paid for every other request's call too. */
static oc_table g_call_pids;
static _Atomic int64_t g_calls_n, g_call_msgs_n;

static uint64_t oc_hash(int64_t k) {
    uint64_t x = (uint64_t)k;
    x ^= x >> 33; x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33; x *= 0xc4ceb9fe1a85ec53ULL;
    return x ^ (x >> 33);
}

static oc_slot *oc_find(oc_table *t, int64_t key) {
    if (!t->cap) return NULL;
    uint64_t m = (uint64_t)t->cap - 1;
    for (uint64_t i = oc_hash(key) & m;; i = (i + 1) & m) {
        oc_slot *s = &t->s[i];
        if (s->state == 0) return NULL;
        if (s->state == 1 && s->key == key) return s;
    }
}

/* Rehash into a table twice the size, or the same size when it is mostly
 * deleted slots. */
static void oc_rehash(oc_table *t) {
    int64_t cap = !t->cap ? 64 : (t->n * 4 < t->cap ? t->cap : t->cap * 2);
    oc_slot *ns = calloc((size_t)cap, sizeof *ns);
    if (!ns) { fputs("march: OOM (open-call table)\n", stderr); march_abort(__func__); }
    uint64_t m = (uint64_t)cap - 1;
    for (int64_t i = 0; i < t->cap; i++) {
        if (t->s[i].state != 1) continue;
        uint64_t j = oc_hash(t->s[i].key) & m;
        while (ns[j].state) j = (j + 1) & m;
        ns[j] = t->s[i];
    }
    free(t->s);
    t->s = ns;
    t->cap = cap;
    t->used = t->n;
}

/* The slot for [key], created empty if absent. */
static oc_slot *oc_insert(oc_table *t, int64_t key) {
    oc_slot *s = oc_find(t, key);
    if (s) return s;
    if ((t->used + 1) * 2 > t->cap) oc_rehash(t);
    uint64_t m = (uint64_t)t->cap - 1;
    uint64_t i = oc_hash(key) & m;
    while (t->s[i].state == 1) i = (i + 1) & m;
    if (t->s[i].state == 0) t->used++;
    s = &t->s[i];
    memset(s, 0, sizeof *s);
    s->state = 1;
    s->key = key;
    t->n++;
    return s;
}

static void oc_remove(oc_table *t, oc_slot *s) {
    s->state = 2;
    t->n--;
}

static void oc_publish_counts(void) {
    atomic_store_explicit(&g_calls_n, g_calls.n, memory_order_release);
    atomic_store_explicit(&g_call_msgs_n, g_call_msgs.n, memory_order_release);
}

/* Scheduler.stat(12): calls waiting for an answer. */
int64_t march_open_calls_count(void) {
    return atomic_load_explicit(&g_calls_n, memory_order_acquire);
}

/* One more, or one fewer, open call names [pid] (g_oc_mu held). */
static void call_pid_add(int64_t pid) { oc_insert(&g_call_pids, pid)->caller++; }

static void call_pid_drop(int64_t pid) {
    oc_slot *s = oc_find(&g_call_pids, pid);
    if (s && --s->caller == 0) oc_remove(&g_call_pids, s);
}

/* Take the open call [s] out of the table (g_oc_mu held). */
static void open_call_remove(oc_slot *s) {
    call_pid_drop(s->caller);
    call_pid_drop(s->holder);
    oc_remove(&g_calls, s);
}

static void open_call_add(int64_t corr, int64_t caller_pid, int64_t holder_pid) {
    pthread_mutex_lock(&g_oc_mu);
    oc_slot *s = oc_insert(&g_calls, corr);
    s->caller = caller_pid;
    s->holder = holder_pid;
    s->tracked = 1;
    call_pid_add(caller_pid);
    call_pid_add(holder_pid);
    oc_publish_counts();
    pthread_mutex_unlock(&g_oc_mu);
}

/* Close [corr]'s entry: 1 (and the caller's pid) if it was open, else 0. */
static int open_call_close(int64_t corr, int64_t *caller_pid_out) {
    if (atomic_load_explicit(&g_calls_n, memory_order_acquire) == 0) return 0;
    pthread_mutex_lock(&g_oc_mu);
    oc_slot *s = oc_find(&g_calls, corr);
    if (s) {
        if (caller_pid_out) *caller_pid_out = s->caller;
        open_call_remove(s);
        oc_publish_counts();
    }
    pthread_mutex_unlock(&g_oc_mu);
    return s != NULL;
}

static void open_call_untrack(int64_t corr) {
    if (atomic_load_explicit(&g_calls_n, memory_order_acquire) == 0) return;
    pthread_mutex_lock(&g_oc_mu);
    oc_slot *s = oc_find(&g_calls, corr);
    if (s) s->tracked = 0;
    pthread_mutex_unlock(&g_oc_mu);
}

/* Send the caller [caller_pid] an error envelope for [corr]: why [code], and
 * [reason] (an owned String, or NULL) for an Actor.abandon.  Unlimited: a
 * full DROP_NEW mailbox must not drop it, and a BLOCK one must not park a
 * thread that may be inside a free. */
static void send_call_err(int64_t caller_pid, int64_t corr, int code, void *reason) {
    void *env = march_alloc(16 + 24);
    MARCH_SET_TAG(env, MARCH_CALL_ERR_TAG);
    MARCH_FIELD(env, 0) = corr;
    MARCH_FIELD(env, 1) = ((int64_t)code << 1) | 1;
    MARCH_FIELD(env, 2) = reason ? (int64_t)(uintptr_t)reason : 1;
    march_reclaim_enter();
    march_proc *caller = march_sched_find(caller_pid);
    int rc = caller ? march_sched_send_unlimited(caller, env) : MARCH_SEND_DEAD;
    march_reclaim_exit();
    if (rc != MARCH_SEND_OK) {   /* the caller is gone: nobody to tell */
        if (reason) march_decrc(reason);
        march_decrc(env);
    }
}

/* Fail [corr]'s call with [code] (and, for an abandon, the owned [reason]
 * String, else NULL), if it is still open. */
static void open_call_fail_why(int64_t corr, int code, void *reason) {
    int64_t caller;
    if (open_call_close(corr, &caller)) send_call_err(caller, corr, code, reason);
    else if (reason) march_decrc(reason);
}

static void open_call_fail(int64_t corr, int code) {
    open_call_fail_why(corr, code, NULL);
}

/* The actor [pid] died (or any proc [pid] was reaped): fail every tracked
 * call it held with "actor died", and close, silently, every call it was
 * waiting on (nobody is left to answer; the pid is about to be reused). */
void march_open_calls_actor_died(int64_t pid) {
    if (atomic_load_explicit(&g_calls_n, memory_order_acquire) == 0) return;
    int64_t stack_corr[16], stack_caller[16];
    int64_t *corr = stack_corr, *caller = stack_caller;
    int64_t n = 0, cap = 16;
    pthread_mutex_lock(&g_oc_mu);
    if (!oc_find(&g_call_pids, pid)) {       /* in no open call: the usual case */
        pthread_mutex_unlock(&g_oc_mu);
        return;
    }
    for (int64_t i = 0; i < g_calls.cap; i++) {
        oc_slot *s = &g_calls.s[i];
        if (s->state != 1) continue;
        if (s->caller == pid) {
            open_call_remove(s);
        } else if (s->holder == pid && s->tracked) {
            if (n == cap) {
                int64_t ncap = cap * 2;
                int64_t *nc = malloc((size_t)ncap * sizeof *nc);
                int64_t *nk = malloc((size_t)ncap * sizeof *nk);
                if (!nc || !nk) { fputs("march: OOM (open-call sweep)\n", stderr); march_abort(__func__); }
                memcpy(nc, corr, (size_t)n * sizeof *nc);
                memcpy(nk, caller, (size_t)n * sizeof *nk);
                if (corr != stack_corr) { free(corr); free(caller); }
                corr = nc; caller = nk; cap = ncap;
            }
            corr[n] = s->key;
            caller[n] = s->caller;
            n++;
            open_call_remove(s);
        }
    }
    oc_publish_counts();
    pthread_mutex_unlock(&g_oc_mu);
    /* Sent outside the lock (send_call_err takes the caller's mailbox lock). */
    for (int64_t i = 0; i < n; i++)
        send_call_err(caller[i], corr[i], CALLERR_ACTOR_DIED, NULL);
    if (corr != stack_corr) { free(corr); free(caller); }
}

static int64_t reply_ref_corr(void *ref) { return MARCH_FIELD(ref, 1) >> 1; }

static int is_reply_ref(void *p) {
    return IS_HEAP_PTR(p) && ((march_hdr *)p)->tag == MARCH_REPLY_REF_TAG;
}

/* The last release of a reply-ref.  After a reply or an abandon the entry is
 * already closed and this does nothing; otherwise the channel was dropped
 * unanswered. */
static void reply_ref_freed(void *ref) {
    if (atomic_load_explicit(&g_calls_n, memory_order_acquire) == 0) return;
    int64_t corr = reply_ref_corr(ref);
    int why = CALLERR_ABANDONED;
    if (tl_dying_actor_pid >= 0) {
        pthread_mutex_lock(&g_oc_mu);
        oc_slot *s = oc_find(&g_calls, corr);
        if (s && s->holder == tl_dying_actor_pid) why = CALLERR_ACTOR_DIED;
        pthread_mutex_unlock(&g_oc_mu);
    }
    open_call_fail(corr, why);
}

/* A call message's address while it is queued: what call_msg_lost looks up. */
static void call_msg_mark(void *msg, int64_t corr) {
    pthread_mutex_lock(&g_oc_mu);
    oc_insert(&g_call_msgs, (int64_t)(uintptr_t)msg)->caller = corr;
    oc_publish_counts();
    pthread_mutex_unlock(&g_oc_mu);
}

/* Forget [msg]'s mark; its corr, or 0 if it was not a queued call message. */
static int64_t call_msg_unmark(void *msg) {
    if (atomic_load_explicit(&g_call_msgs_n, memory_order_acquire) == 0) return 0;
    if (!IS_HEAP_PTR(msg)) return 0;
    int64_t corr = 0;
    pthread_mutex_lock(&g_oc_mu);
    oc_slot *s = oc_find(&g_call_msgs, (int64_t)(uintptr_t)msg);
    if (s) {
        corr = s->caller;
        oc_remove(&g_call_msgs, s);
        oc_publish_counts();
    }
    pthread_mutex_unlock(&g_oc_mu);
    return corr;
}

static void call_msg_received(void *msg) { (void)call_msg_unmark(msg); }

/* [msg] is about to be freed unread (shallowly).  If it carries a call, fail
 * the call and release the reply-ref the shallow free would leak. */
/* Reply slots: message tag -> bit mask of the fields its handler declares
 * Reply(T), at index 1 or later (field 0 of a call request is the call's own
 * channel, whose holder is set when the call is sent).  Registered by the
 * codegen at each actor alloc beside its call tags, so a channel forwarded in
 * a message (send(back, Work(n, reply_to))) moves to the actor it is sent to:
 * that actor's death fails the call, and the sender's no longer does.  Kept
 * in its own open-addressed table under g_oc_mu; key = tag, caller = mask. */
static oc_table g_reply_slots;
static _Atomic int64_t g_reply_slots_n;

void march_register_reply_slots(int32_t tag, int64_t field_mask) {
    pthread_mutex_lock(&g_oc_mu);
    /* Replaces any previous mask: a hot patch may change a handler. */
    oc_insert(&g_reply_slots, (int64_t)tag)->caller = field_mask;
    atomic_store_explicit(&g_reply_slots_n, g_reply_slots.n, memory_order_release);
    pthread_mutex_unlock(&g_oc_mu);
}

/* [msg] is about to be enqueued for the actor [target_pid] (or dropped,
 * when ![target_alive]).  Each reply channel among its fields that is still
 * an open call moves to the target, or, with no live target to answer it,
 * fails with "actor died".  Costs one load when no call is open. */
static void reply_slots_moved(void *msg, int64_t target_pid, int target_alive) {
    if (atomic_load_explicit(&g_calls_n, memory_order_acquire) == 0) return;
    if (atomic_load_explicit(&g_reply_slots_n, memory_order_acquire) == 0) return;
    if (!IS_HEAP_PTR(msg)) return;
    int64_t mask = 0;
    int64_t fail_corr[64];
    int nfail = 0;
    pthread_mutex_lock(&g_oc_mu);
    oc_slot *rs = oc_find(&g_reply_slots, (int64_t)((march_hdr *)msg)->tag);
    if (rs) mask = rs->caller;
    for (int i = 1; mask && i < 64; i++) {
        if (!(mask & ((int64_t)1 << i))) continue;
        void *ref = (void *)(uintptr_t)MARCH_FIELD(msg, i);
        if (!is_reply_ref(ref)) continue;
        int64_t corr = reply_ref_corr(ref);
        oc_slot *c = oc_find(&g_calls, corr);
        if (!c) continue;
        if (target_alive) {
            call_pid_add(target_pid);
            call_pid_drop(c->holder);
            c->holder = target_pid;
            c->tracked = 1;
        }
        else fail_corr[nfail++] = corr;
    }
    pthread_mutex_unlock(&g_oc_mu);
    for (int i = 0; i < nfail; i++) open_call_fail(fail_corr[i], CALLERR_ACTOR_DIED);
}

/* [msg], about to be freed shallowly unread, may carry forwarded reply
 * channels (Reply slots): fail each call still open with [reason] and release
 * the channel, which the shallow free would leak. */
static void reply_slots_lost(void *msg, int reason) {
    if (atomic_load_explicit(&g_reply_slots_n, memory_order_acquire) == 0) return;
    if (!IS_HEAP_PTR(msg)) return;
    int64_t mask = 0;
    pthread_mutex_lock(&g_oc_mu);
    oc_slot *rs = oc_find(&g_reply_slots, (int64_t)((march_hdr *)msg)->tag);
    if (rs) mask = rs->caller;
    pthread_mutex_unlock(&g_oc_mu);
    for (int i = 1; mask && i < 64; i++) {
        if (!(mask & ((int64_t)1 << i))) continue;
        void *ref = (void *)(uintptr_t)MARCH_FIELD(msg, i);
        if (!is_reply_ref(ref)) continue;
        MARCH_FIELD(msg, i) = 1;
        open_call_fail(reply_ref_corr(ref), reason);
        march_decrc(ref);
    }
}


static void call_msg_lost(void *msg, int reason) {
    int64_t corr = call_msg_unmark(msg);
    if (corr) {
        open_call_fail(corr, reason);
        void *ref = MARCH_FIELD_PTR(msg, 0);
        MARCH_FIELD(msg, 0) = 1;   /* a tagged 0: nothing for a later reader */
        if (is_reply_ref(ref)) march_decrc(ref);
    }
    reply_slots_lost(msg, reason);
}



/* Shared unwrap for march_actor_call's receive loops (both the wait-forever
 * and the deadline-bounded path funnel through here). Returns:
 *   1  -> matched envelope; *out_payload holds the (ref-owned) reply value
 *   0  -> stale/mismatched envelope, already discarded — caller should retry
 *  -1  -> msg is not a reply envelope: an ordinary message to the caller.
 *         It is not this call's answer; the caller keeps it (see
 *         call_held below) and puts it back when the call returns.
 *   2  -> matched error envelope (open_call_fail); *out_payload holds the
 *         Err value the call returns (call_err_result for [typed]). */
static void *call_err_result(int typed, int code, void *reason);
static int march_actor_call_unwrap(void *msg, int64_t corr, int typed,
                                   void **out_payload) {
    if (IS_HEAP_PTR(msg) && ((march_hdr *)msg)->tag == MARCH_CALL_ERR_TAG) {
        int64_t got_corr = MARCH_FIELD(msg, 0);
        int code = (int)(MARCH_FIELD(msg, 1) >> 1);
        void *reason = MARCH_FIELD(msg, 2) == 1
                     ? NULL : (void *)(uintptr_t)MARCH_FIELD(msg, 2);
        march_decrc(msg);
        if (got_corr != corr) {
            if (reason) march_decrc(reason);
            return 0;
        }
        *out_payload = call_err_result(typed, code, reason);
        return 2;
    }
    if (IS_HEAP_PTR(msg) && ((march_hdr *)msg)->tag == MARCH_CALL_REPLY_TAG) {
        int64_t got_corr = MARCH_FIELD(msg, 0);
        void *payload = (void *)(uintptr_t)MARCH_FIELD(msg, 1);
        march_decrc(msg);
        if (got_corr != corr) {
            march_decrc(payload);   /* stale reply: drop it, keep waiting */
            return 0;
        }
        *out_payload = payload;
        return 1;
    }
    return -1;
}

/* Actor.CallFailure's header type id, so compiled `to_string` of a runtime-built
 * CallFailure names its constructor (see file_error_type_id). */
static int32_t call_failure_type_id(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "Actor.CallFailure");
}

/* The Err a failed call returns.  A [typed] call (Actor.call) gets an
 * Actor.CallFailure cell (tag [code]; Abandoned carries [reason], "" for the
 * runtime's own); the untyped form and inspect get the text
 * CallFailure.to_string gives (stdlib/actor.march).  Consumes [reason]. */
static void *call_err_result(int typed, int code, void *reason) {
    if (typed) {
        void *cell;
        if (code == CALLERR_ABANDONED) {
            cell = march_alloc(16 + 8);
            MARCH_FIELD(cell, 0) = (int64_t)(uintptr_t)
                (reason ? reason : march_string_lit("", 0));
        } else {
            if (reason) march_decrc(reason);
            cell = march_alloc(16);
        }
        MARCH_SET_TAG(cell, code);
        ((march_hdr *)cell)->pad = call_failure_type_id();
        return mk_err(cell);
    }
    const char *text;
    switch (code) {
    case CALLERR_ABANDONED:
        if (reason) {
            static const char prefix[] = "abandoned: ";
            march_string *r = (march_string *)reason;
            size_t plen = sizeof prefix - 1;
            size_t rlen = IS_HEAP_PTR(reason) ? (size_t)r->len : 0;
            char *buf = malloc(plen + rlen + 1);
            if (!buf) { fputs("march: OOM (actor_call)\n", stderr); march_abort(__func__); }
            memcpy(buf, prefix, plen);
            if (rlen) memcpy(buf + plen, r->data, rlen);
            void *str = march_string_lit(buf, (int64_t)(plen + rlen));
            free(buf);
            march_decrc(reason);
            return mk_err(str);
        }
        text = "abandoned"; break;
    case CALLERR_ACTOR_DIED: text = "actor died"; break;
    case CALLERR_NOT_ALIVE:  text = "actor not alive"; break;
    case CALLERR_NOT_FOUND:  text = "actor not found"; break;
    default:                 text = "no reply (timeout or unhandled Call)"; break;
    }
    if (reason) march_decrc(reason);
    return mk_err_cstr(text);
}

/* Messages an Actor.call's wait received that are not its reply, in arrival
 * order, with their mailbox sequence numbers.  The caller's mailbox is also
 * where its ordinary messages arrive: an actor calling from inside a handler
 * gets its own traffic there while it waits.  Those messages used to be
 * returned as the call's answer (and never reached their handler); now the
 * wait holds them and call_held_restore puts them back at the front of the
 * mailbox, in order, before the call returns — a selective receive. */
typedef struct {
    void    **msgs;
    uint64_t *seqs;
    int64_t   n, cap;
} call_held;

static void call_held_push(call_held *h, void *msg, uint64_t seq) {
    if (h->n == h->cap) {
        int64_t cap = h->cap ? h->cap * 2 : 4;
        void **msgs = realloc(h->msgs, (size_t)cap * sizeof *msgs);
        uint64_t *seqs = realloc(h->seqs, (size_t)cap * sizeof *seqs);
        if (!msgs || !seqs) {
            fputs("march: OOM (actor_call held messages)\n", stderr);
            march_abort(__func__);
        }
        h->msgs = msgs;
        h->seqs = seqs;
        h->cap = cap;
    }
    h->msgs[h->n] = msg;
    h->seqs[h->n] = seq;
    h->n++;
    march_sched_set_held(h->n);   /* observe: waiting work the mailbox no longer shows */
}

/* Put the held messages back and return ret (every exit of the wait). */
static void *call_held_restore(call_held *h, void *ret) {
    march_sched_requeue_user_front(h->msgs, h->seqs, h->n);
    if (h->n) march_sched_set_held(0);
    free(h->msgs);
    free(h->seqs);
    return ret;
}

/* The wait half of an Actor.call (and of Actor.inspect_state, which sends
 * its request differently but waits the same way): receive until the reply
 * whose correlation is [corr] arrives or [timeout_ms] passes (<= 0: wait
 * forever), holding every other message and putting them back in order.
 * Returns Ok(payload) or the call's Err (call_err_result: a CallFailure for a
 * [typed] call, the legacy text for the untyped form and inspect). */
static void *actor_call_wait(int64_t corr, int64_t timeout_ms, int typed) {
    call_held held = {0};
    uint64_t seq = 0;

    if (timeout_ms <= 0) {
        /* Preserve wait-forever semantics for callers that opt out. Still
         * loop on a mismatched correlation: a wait-forever call can also
         * receive a stale envelope left over from an EARLIER timed-out call
         * on the same green thread. */
        for (;;) {
            void *result = march_sched_recv_user_seq(&seq);
            if (result == MARCH_RECV_NO_MSG) {
                open_call_close(corr, NULL);
                return call_held_restore(&held,
                    call_err_result(typed, CALLERR_TIMEOUT, NULL));
            }
            void *payload;
            int rc = march_actor_call_unwrap(result, corr, typed, &payload);
            if (rc == 1)
                return call_held_restore(&held, mk_ok(payload));
            if (rc == 2)
                return call_held_restore(&held, payload);
            if (rc < 0)
                call_held_push(&held, result, seq);
            /* stale envelope (discarded) or held message: keep waiting */
        }
    }

    /* Timed wait: park with a deadline instead of busy yield-polling. The
     * scheduler wakes us early on reply (march_actor_reply's march_sched_send
     * → march_sched_wake) or lets the timer service fire at the deadline, so
     * a pending timed call no longer consumes a dispatch slot every turn.
     *
     * march_sched_recv_until (not march_sched_try_recv2 +
     * march_sched_park_self_until) is deliberate: it holds the mailbox lock
     * across both the emptiness check and the PROC_PARKED store, closing a
     * lost-wakeup window where march_sched_send could observe this proc as
     * still PROC_RUNNING between an unlocked emptiness check and a separate
     * PROC_PARKED store, and skip the wake — deferring delivery of an
     * already-arrived reply until the full timeout elapsed. See
     * march_sched_recv_until's doc comment in march_scheduler.h/.c.
     *
     * The Err payloads match the interpreter's no-reply message exactly so
     * both backends surface the same value.
     *
     * On timeout, a late reply CAN still land in the caller's mailbox (we
     * give up waiting, not the handler up replying) — but it now carries a
     * correlation id that no longer matches any call this green thread is
     * waiting on, so a SUBSEQUENT Actor.call on the same thread discards it
     * via march_actor_call_unwrap above instead of misdelivering it as that
     * later call's answer. (We don't merge this branch with the wait-forever
     * one above into a single march_sched_recv_until(INT64_MAX) path: recv_until
     * registers a timer-heap entry for its deadline, and a deadline of
     * INT64_MAX would never fire and never get removed — one leaked heap
     * slot per wait-forever call, unbounded for a call-heavy long-lived
     * server. Two branches, one shared unwrap helper, is the right split.) */
    int64_t deadline_ms = march_now_ms() + timeout_ms;
    for (;;) {
        void *msg = march_sched_recv_user_until_seq(deadline_ms, &seq);
        if (msg != MARCH_RECV_NO_MSG) {
            void *payload;
            int rc = march_actor_call_unwrap(msg, corr, typed, &payload);
            if (rc == 1)
                return call_held_restore(&held, mk_ok(payload));
            if (rc == 2)
                return call_held_restore(&held, payload);
            if (rc < 0)
                call_held_push(&held, msg, seq);
            /* stale envelope discarded or message held; the deadline may
             * have passed while we were draining, so re-check before looping. */
            if (march_now_ms() >= deadline_ms)
                break;
            continue;
        }
        if (march_now_ms() >= deadline_ms)
            break;
        /* Woken with an empty mailbox but time remains (spurious, or the
         * no-preempt-daemon degrade-to-yield path) — loop and try again. */
    }
    /* Timed out: close the call, so a reply that arrives now is dropped by
     * the replier instead of travelling here to be discarded, and the death
     * sweep and free hook have nothing to fail. */
    open_call_close(corr, NULL);
    return call_held_restore(&held, call_err_result(typed, CALLERR_TIMEOUT, NULL));
}

/* The send half of a call: resolve [actor], open call [corr], mark
 * [call_msg] and enqueue it, in one critical section (the meta and gt are
 * valid only inside it, and the wait that follows parks).  find_meta, not
 * find_or_create_meta, as in march_send: a NULL meta means the pid was never
 * spawned or has died.  An [untyped] call's [msg_tag] is its sentinel's
 * tag, a handler index translated to the handler's global tag here; a typed
 * call's [call_msg] already carries its global tag.  On failure the message
 * and the reply-ref are released and the error text returned; NULL means
 * the message is on its way, else the CALLERR_* tag (or -1: no scheduler). */
static int actor_call_send(void *actor, march_proc *caller,
                                   int64_t corr, void *reply_ref,
                                   void *call_msg, int untyped,
                                   int32_t msg_tag) {
    march_reclaim_enter();
    march_actor_meta *meta = find_meta(actor);
    march_proc *gt = meta ? meta_gt(meta) : NULL;
    if (gt && caller) {
        if (untyped) {
            /* Positional dispatch: the sentinel's per-type tag IS the
             * handler index. The actor's dispatch switch matches GLOBAL msg
             * tags (F19: a stable hash of the qualified constructor name,
             * unique across actors and NOT contiguous), so translate index
             * -> global tag via the table stamped at alloc time.
             *
             * Only translate a tag that is a handler index: a caller may
             * also pass the actor's OWN _Msg constructor (e.g.
             * actor_call_untyped(pool, Checkout(0))) whose tag is ALREADY
             * global (at or above 0x01000000, far past any index):
             * translating it would misroute (the
             * erased_option_niche_fbip_codegen regression). */
            const struct march_call_tags *ct = meta->call_tags;
            if (ct && msg_tag >= 0 && (int64_t)msg_tag < ct->n)
                msg_tag = ct->tags[msg_tag];
            MARCH_SET_TAG(call_msg, msg_tag);
        }
        /* Open the call and mark the message before the send: a full
         * DROP_NEW mailbox disposes it inside march_sched_send. */
        open_call_add(corr, caller->pid, gt->pid);
        call_msg_mark(call_msg, corr);
        if (march_sched_send(gt, call_msg) == MARCH_SEND_DEAD) {
            /* Not enqueued, and still ours: the target died after the
             * liveness test. */
            call_msg_unmark(call_msg);
            open_call_close(corr, NULL);
            march_reclaim_exit();
            march_decrc(call_msg);
            march_decrc(reply_ref);
            return CALLERR_NOT_ALIVE;
        }
        march_reclaim_exit();
        return CALL_SENT;
    }
    march_reclaim_exit();
    march_decrc(call_msg);   /* march_decrc does not recurse */
    march_decrc(reply_ref);
    return !gt ? CALLERR_NOT_FOUND : CALL_NO_SCHEDULER;
}

/* A fresh reply-ref for call [corr] made by [caller]: field 0 the caller's
 * PID, field 1 the corr, both tagged.  The PID, not the proc: a handler may
 * keep the ref across turns and the caller may time out and exit, so this
 * holder is unbounded; march_actor_reply resolves it inside a critical
 * section. */
static void *reply_ref_new(march_proc *caller, int64_t corr) {
    void *reply_ref = march_alloc(16 + 16);
    MARCH_SET_TAG(reply_ref, MARCH_REPLY_REF_TAG);
    MARCH_FIELD(reply_ref, 0) = (caller->pid << 1) | 1;
    MARCH_FIELD(reply_ref, 1) = (corr << 1) | 1;
    return reply_ref;
}

/*
 * march_actor_call: synchronous call — builds a wrapped message containing a
 * heap-allocated reply-ref (caller proc + correlation id) as the reply
 * channel (field 0), then sends it to the actor and blocks until the actor
 * calls march_actor_reply.
 *
 * Protocol:
 *   1. Read the tag from inner_msg (the zero-arg constructor like GetCount).
 *   2. Mint a correlation id and build the reply-ref; build a new heap struct
 *      with the same tag + one extra field: the reply-ref.  The actor handler
 *      receives this reply-ref as its first parameter (e.g.,
 *      `on GetCount(reply_to)`) and hands it back verbatim to Actor.reply.
 *   3. Send the augmented message to the actor's green thread.
 *   4. Wait for the reply: timeout_ms <= 0 blocks forever via
 *      march_sched_recv_user_seq(); a positive timeout_ms does a
 *      deadline-bounded park-with-timeout and returns Err("no reply (timeout
 *      or unhandled Call)") past the deadline. Any reply whose correlation
 *      id doesn't match this call's is discarded (see march_actor_call_unwrap
 *      above) instead of being handed back as this call's answer, and any
 *      other message is held and put back at the front of the mailbox when
 *      the call returns (call_held above).
 *   5. Return Ok(reply_value).
 *
 * RC contract: we consume one reference to inner_msg (via march_decrc after
 * reading the tag) and transfer ownership of the new call_msg (and the
 * reply-ref it carries) to the actor. The reply-ref is march-heap-allocated
 * with rc=1; march_actor_reply reads it and march_decrc's it (on the
 * envelope path). If the handler never calls Actor.reply, the ref's last
 * release fails the call (Open calls, above), and the caller gets
 * Err("abandoned") at once instead of its timeout.
 */
void *march_actor_call(void *actor, void *inner_msg, int64_t timeout_ms) {
    if (!actor_alive_load(actor)) {
        march_decrc(inner_msg);
        return call_err_result(0, CALLERR_NOT_ALIVE, NULL);
    }

    march_proc *caller = march_sched_current();

    /* Read the tag from inner_msg so we can reproduce it on the augmented msg.
     * inner_msg is assumed to be a zero-arg constructor (16 bytes: header only).
     * We decrc it now — the caller owned one reference. */
    int32_t msg_tag;
    if (IS_HEAP_PTR(inner_msg)) {
        msg_tag = ((march_hdr *)inner_msg)->tag;
        march_decrc(inner_msg);
    } else {
        /* Enum-shaped sentinel types (several nullary ctors) compile to
         * immediates: odd tagged ints carrying the ctor index. Decode
         * instead of dereferencing (which would fault). */
        int64_t raw = (int64_t)(intptr_t)inner_msg;
        msg_tag = (raw & 1) ? (int32_t)(raw >> 1) : 0;
    }

    int64_t corr = atomic_fetch_add_explicit(&g_next_call_corr, 1,
                                             memory_order_relaxed);
    /* reply-ref: heap obj, field0 = caller PID (tagged), field1 = corr.
     * The PID, not the proc: a handler may keep the ref across turns
     * (march_actor_reply_retain) and the caller may time out and exit, so
     * this holder is unbounded; march_actor_reply resolves it inside a
     * critical section.  Tagged odd so nothing mistakes it for a heap
     * pointer.  Built before the target is resolved, so that the whole
     * resolve-and-send is one critical section: march_alloc never switches. */
    void *reply_ref = NULL, *call_msg = NULL;
    if (caller) {
        reply_ref = reply_ref_new(caller, corr);
        /* The augmented call message: field 0 = reply-ref (16-byte header +
         * one 8-byte field).  Its tag is set once the target's call base is
         * known, below. */
        call_msg = march_alloc(24);
        MARCH_FIELD(call_msg, 0) = (int64_t)(uintptr_t)reply_ref;
    }

    int err = actor_call_send(actor, caller, corr, reply_ref,
                              call_msg, 1, msg_tag);
    if (err == CALL_NO_SCHEDULER)
        return mk_err_cstr("actor_call: not in scheduler context");
    if (err != CALL_SENT) return call_err_result(0, err, NULL);
    return actor_call_wait(corr, timeout_ms, 0);
}

/*
 * march_actor_call_req: a typed call (Actor.call with a call constructor).
 *
 * [msg] is the call request the program built: the handler's own message
 * cell, already tagged with its global tag, with field 0 left empty for the
 * reply channel (a constructor whose handler's first parameter is a
 * Reply(T); lib/tir/lower_expr.ml allocates the extra field).  We store a
 * fresh reply-ref there and send the cell itself, so the payload the caller
 * wrote reaches the handler unchanged.
 *
 * RC contract: we consume [msg] (the request is linear, so this is its only
 * reference) and hand it, with the reply-ref it now owns, to the actor.
 * Dropping the message unread releases the ref through the message's own
 * drop, which fails the call (Open calls).
 */
void *march_actor_call_req(void *actor, void *msg, int64_t timeout_ms) {
    if (!actor_alive_load(actor)) {
        march_decrc(msg);
        return call_err_result(1, CALLERR_NOT_ALIVE, NULL);
    }
#ifdef MARCH_RC_CHECKS
    /* A request is linear: the program holds no other reference to it. */
    if (IS_HEAP_PTR(msg) && ((march_hdr *)msg)->rc != 1) {
        fprintf(stderr, "march: a call request was shared (rc %lld)\n",
                (long long)((march_hdr *)msg)->rc);
        abort();
    }
#endif
    march_proc *caller = march_sched_current();
    if (!caller) {
        /* A misuse, not an outcome a caller could handle: there is no green
         * thread to park, so nothing to wait on. */
        march_decrc(msg);
        static const char why[] = "Actor.call: not in scheduler context";
        march_panic_owned(march_string_lit(why, (int64_t)sizeof why - 1));
        return NULL;
    }
    int64_t corr = atomic_fetch_add_explicit(&g_next_call_corr, 1,
                                             memory_order_relaxed);
    void *reply_ref = reply_ref_new(caller, corr);
    MARCH_FIELD(msg, 0) = (int64_t)(uintptr_t)reply_ref;
    /* The message now owns the ref: on failure actor_call_send releases the
     * message, whose release does not recurse, and then the ref. */
    int err = actor_call_send(actor, caller, corr, reply_ref, msg, 0, 0);
    if (err != CALL_SENT) return call_err_result(1, err, NULL);
    return actor_call_wait(corr, timeout_ms, 1);
}


/*
 * march_actor_reply: send a reply back to the caller blocked in actor_call.
 *
 * ref_ptr is the reply-ref built by march_actor_call: a heap struct with
 * field0 = caller pid, field1 = correlation id, both tagged (tag
 * MARCH_REPLY_REF_TAG).  The reply is sent only if the call is still open
 * (Open calls): a second reply, or one after the caller timed out, is dropped
 * here.
 * We wrap result in an envelope carrying that corr and send it to the
 * caller's mailbox, waking it from march_sched_recv_user() /
 * march_sched_recv_user_until().
 * The caller's unwrap (march_actor_call_unwrap) compares corr against the
 * one it is waiting on and discards the envelope if they don't match.
 *
 * Legacy path: if ref_ptr isn't one of our envelope-tagged reply-refs (a
 * bare proc pointer), send result directly with no envelope.  Compiled code
 * never takes it (every handler's reply ref is the one march_actor_call
 * built), and a bare value is NOT accepted as a call's answer: a caller
 * waiting in march_actor_call keeps it as an ordinary message.
 *
 * RC contract: march_actor_reply does NOT incrc result; it transfers the
 * caller's reference (the handler's Perceus instrumentation already owns
 * it) into the envelope's field 1. On the envelope path we also consume the
 * reply-ref's own reference via march_decrc(ref_ptr) — march_actor_call
 * handed it off to the actor with rc=1.
 */
/* march_actor_reply_retain: take a SECOND reference to a reply-ref so a
 * handler may hold it in its state and answer on a LATER turn.  Without
 * this, the ref's only reference is retired with the message envelope when
 * the handler returns, and an Actor.reply from a later turn is a
 * use-after-free (SIGBUS on the scheduler thread; NodeQueue's BlockSender
 * found it).  Balanced by march_actor_reply, which retires one reference
 * per reply -- so a held ref must be replied to exactly once, even after
 * its caller timed out (the mismatched-correlation reply is discarded).
 * A non-ref value (the interpreter-parity raw proc path) is returned as is. */
void *march_actor_reply_retain(void *ref_ptr) {
    if (is_reply_ref(ref_ptr)) {
        march_incrc(ref_ptr);
        /* The ref may now be kept anywhere: the death sweep cannot know
         * who holds it, so it leaves this call alone (Open calls). */
        open_call_untrack(reply_ref_corr(ref_ptr));
    }
    return ref_ptr;
}

void march_actor_reply(void *ref_ptr, void *result) {
    if (!is_reply_ref(ref_ptr)) {
        /* Not a reply-ref.  This used to be a "legacy path" that treated the
         * value as a raw march_proc * and sent to it; nothing produces one
         * (march_actor_call builds every reply-ref, and `self` returns the
         * actor, not its proc), and a stored proc pointer is exactly what
         * reclamation forbids.  Nobody can receive this reply: drop it. */
        march_decrc(result);
        return;
    }
    int64_t corr = reply_ref_corr(ref_ptr);
    int64_t caller_pid;
    /* Closed already (a second reply, a reply after the caller timed out,
     * or after the call was failed): nobody is waiting for this one. */
    if (!open_call_close(corr, &caller_pid)) {
        march_decrc(result);
        march_decrc(ref_ptr);
        return;
    }
    void *env = march_alloc(16 + 16);
    MARCH_SET_TAG(env, MARCH_CALL_REPLY_TAG);
    MARCH_FIELD(env, 0) = corr;
    MARCH_FIELD(env, 1) = (int64_t)(uintptr_t)result;
    march_decrc(ref_ptr);
    /* A caller that has exited (timed out and gone) resolves to NULL: a dead
     * send, exactly as sending to its dead proc was. */
    march_reclaim_enter();
    march_proc *caller = march_sched_find(caller_pid);
    if (caller) march_sched_send(caller, env);
    march_reclaim_exit();
}

/* march_actor_abandon(ref, reason): Actor.abandon.  The handler declines the
 * call on purpose; its caller's Actor.call returns Err("abandoned: <reason>")
 * at once.  Consumes both arguments.  A ref whose call is already closed (a
 * reply, a timeout, a second abandon) does nothing but release them. */
void march_actor_abandon(void *ref_ptr, void *reason) {
    if (is_reply_ref(ref_ptr)) {
        /* The envelope carries a String of its own: [reason] may be shared. */
        march_string *r = (march_string *)reason;
        void *own = IS_HEAP_PTR(reason) ? march_string_lit(r->data, r->len)
                                        : march_string_lit("", 0);
        open_call_fail_why(reply_ref_corr(ref_ptr), CALLERR_ABANDONED, own);
    }
    march_decrc(reason);
    march_decrc(ref_ptr);
}

/* ── Actor.inspect_state (R4 of the observe plan; stage B1 of
 * specs/2026-09-23-per-actor-introspection-design.md) ────────────────────
 *
 * Every actor type's compiled Name_inspect(actor) renders its state with
 * to_string and stores the String through march_actor_inspect_store, then
 * writes the state fields back exactly as a handler does (the on_stop
 * lowering).  Its spawn glue registers it here, keyed by the dispatch
 * closure every record of the type holds in word 2.  The table is
 * lock-free to read (a spawn re-registers, and pays one probe); inserts take
 * a mutex. */
#define INSPECT_SLOTS 1024
static _Atomic(void *) g_inspect_key[INSPECT_SLOTS];
static void           *g_inspect_fn[INSPECT_SLOTS];
static uint32_t        g_inspect_epoch[INSPECT_SLOTS];  /* code epoch when registered */
static pthread_mutex_t g_inspect_mu = PTHREAD_MUTEX_INITIALIZER;

static size_t inspect_slot(void *key) { return ((uintptr_t)key >> 4) & (INSPECT_SLOTS - 1); }

void march_register_actor_inspect(void *dispatch_clo, void *inspect_clo) {
    size_t h = inspect_slot(dispatch_clo);
    for (size_t i = 0; i < INSPECT_SLOTS; i++) {
        size_t k = (h + i) & (INSPECT_SLOTS - 1);
        void *cur = atomic_load_explicit(&g_inspect_key[k], memory_order_acquire);
        if (cur == dispatch_clo) return;          /* the common case: already there */
        if (cur == NULL) {
            pthread_mutex_lock(&g_inspect_mu);
            cur = atomic_load_explicit(&g_inspect_key[k], memory_order_relaxed);
            if (cur == NULL) {
                g_inspect_fn[k] = inspect_clo;
                /* The code version that ran this spawn glue: the spawning
                 * proc's epoch, or the current one when it is unpinned
                 * (runtime maintenance, epoch 0). */
                march_proc *p = march_sched_current();
                uint32_t e = p ? atomic_load_explicit(&p->code_epoch,
                                                      memory_order_relaxed) : 0;
                g_inspect_epoch[k] = e ? e : march_epoch_current();
                atomic_store_explicit(&g_inspect_key[k], dispatch_clo, memory_order_release);
                pthread_mutex_unlock(&g_inspect_mu);
                return;
            }
            pthread_mutex_unlock(&g_inspect_mu);
            if (cur == dispatch_clo) return;
        }
    }
    /* Table full (1024 actor types): this type simply cannot be inspected. */
}

static void *inspect_lookup(void *dispatch_clo, uint32_t *epoch) {
    size_t h = inspect_slot(dispatch_clo);
    for (size_t i = 0; i < INSPECT_SLOTS; i++) {
        size_t k = (h + i) & (INSPECT_SLOTS - 1);
        void *cur = atomic_load_explicit(&g_inspect_key[k], memory_order_acquire);
        if (cur == dispatch_clo) { *epoch = g_inspect_epoch[k]; return g_inspect_fn[k]; }
        if (cur == NULL) return NULL;
    }
    return NULL;
}

/* Called by Name_inspect on the actor's own green thread: keep the rendered
 * String (owned) for actor_answer_inspect. */
void march_actor_inspect_store(void *s) {
    march_proc *p = march_sched_current();
    if (!p) { march_decrc(s); return; }
    if (p->inspect_out) march_decrc(p->inspect_out);
    p->inspect_out = s;
}

/* An inspect request from a thread that is not a green thread (the observe
 * socket's STATE verb): it cannot receive a reply message, so it waits on
 * this instead.  Two references, the asker's and the request's; whichever
 * drops the last frees it, so an asker that timed out never leaves the
 * answering actor a dangling pointer.  A request still queued when its actor
 * dies is freed with the mailbox (shallowly) and its reference leaks: one
 * small allocation per such request. */
typedef struct inspect_waiter {
    pthread_mutex_t mu;
    pthread_cond_t  cv;
    int             refs;
    int             done;
    int             ok;      /* 1: text is the state; 0: text is the reason */
    char           *text;    /* malloc'd */
} inspect_waiter;

static void inspect_waiter_release(inspect_waiter *w) {
    pthread_mutex_lock(&w->mu);
    int last = --w->refs == 0;
    pthread_mutex_unlock(&w->mu);
    if (!last) return;
    pthread_mutex_destroy(&w->mu);
    pthread_cond_destroy(&w->cv);
    free(w->text);
    free(w);
}

static char *dup_march_string(void *s) {
    march_string *ms = (march_string *)s;
    size_t n = IS_HEAP_PTR(s) ? (size_t)ms->len : 0;
    char *out = (char *)malloc(n + 1);
    if (!out) return NULL;
    if (n) memcpy(out, ms->data, n);
    out[n] = '\0';
    return out;
}

/* Reply to an inspect request with [result] (an owned Result(String,
 * String)), consuming the request.  The request is a two-field record:
 * field 0 the green-thread asker's reply-ref, or 0 for an external asker,
 * whose inspect_waiter is field 1. */
static void inspect_reply(void *request, void *result) {
    void *reply_ref = (void *)(uintptr_t)MARCH_FIELD(request, 0);
    inspect_waiter *w = (inspect_waiter *)(uintptr_t)MARCH_FIELD(request, 1);
    /* march_decrc is shallow: freeing the request hands its one reference
     * to the reply-ref over to march_actor_reply, which retires it. */
    march_decrc(request);
    if (reply_ref) {
        march_actor_reply(reply_ref, result);
        return;
    }
    /* External: copy the text out, release the Result (and its String). */
    void *str = (void *)(uintptr_t)MARCH_FIELD(result, 0);
    int ok = ((march_hdr *)result)->tag == 0;
    char *text = dup_march_string(str);
    march_decrc(str);
    march_decrc(result);
    pthread_mutex_lock(&w->mu);
    w->ok = ok;
    w->text = text;
    w->done = 1;
    pthread_cond_signal(&w->cv);
    pthread_mutex_unlock(&w->mu);
    inspect_waiter_release(w);
}

/* Answer an inspect request between handlers: run the type's renderer under
 * a crash trap (a render that panics must not kill the actor) and reply
 * Ok(rendered) or Err(why). */
static void actor_answer_migrate_check(march_actor_meta *meta, march_proc *self,
                                       void *actor, void *request,
                                       void *(*check)(void *));

static void actor_answer_inspect(march_actor_meta *meta, march_proc *self,
                                 void *actor, void *request) {
    /* Not a message the program sent: take it back out of msgs_in. */
    if (self) atomic_store_explicit(&self->msgs_in,
        atomic_load_explicit(&self->msgs_in, memory_order_relaxed) - 1,
        memory_order_relaxed);
    /* Field 2: a hot reload's live-data migration check (M10) instead of a
     * render. */
    void *(*check)(void *) = NULL;
    {
        void *raw = (void *)(uintptr_t)MARCH_FIELD(request, 2);
        if (raw) memcpy(&check, &raw, sizeof(check));
    }
    if (check) {
        actor_answer_migrate_check(meta, self, actor, request, check);
        return;
    }
    uint32_t reg_epoch = 0;
    void *clo = inspect_lookup((void *)(uintptr_t)((int64_t *)actor)[2], &reg_epoch);
    if (!clo || !self) {
        inspect_reply(request, mk_err_cstr("no state renderer for this actor"));
        return;
    }
    /* A hot reload may have changed the state layout since this renderer was
     * registered; an old renderer over a new layout would read the wrong
     * fields.  Refuse rather than guess. */
    if (meta->dispatch_name_id
            && reg_epoch != atomic_load_explicit(&self->code_epoch, memory_order_relaxed)) {
        inspect_reply(request, mk_err_cstr("the actor's code changed by a hot reload since its renderer was registered"));
        return;
    }
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    jmp_buf jb;
    jmp_buf *saved_crash = self->crash_jmp;
    self->crash_jmp = &jb;
    void *result;
    if (_setjmp(jb) == 0) {
        typedef void (*inspect_fn_t)(void *, void *);
        inspect_fn_t fn = *(inspect_fn_t *)((char *)clo + 16);
        march_incrc(clo);
        fn(clo, actor);
        void *s = self->inspect_out;
        self->inspect_out = NULL;
        result = s ? mk_ok(s) : mk_err_cstr("the renderer produced nothing");
    } else {
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        /* The render panicked; the actor carries on.  The longjmp skips
         * every release in Name_inspect, so the actor record still owns its
         * fields (the loads moved nothing out of it that anything freed);
         * at worst the temporary state record leaks.  to_string does not
         * panic on any value it accepts: this is the design's
         * belt-and-braces. */
        const char *m = self->crash_message ? self->crash_message : "panic";
        size_t mlen = self->crash_message ? self->crash_message_len : 5;
        char buf[256];
        snprintf(buf, sizeof buf, "render failed: %.*s", (int)(mlen > 200 ? 200 : mlen), m);
        free(self->crash_message);
        self->crash_message = NULL;
        self->crash_message_len = 0;
        if (self->inspect_out) { march_decrc(self->inspect_out); self->inspect_out = NULL; }
        result = mk_err_cstr(buf);
    }
    self->crash_jmp = saved_crash;
    inspect_reply(request, result);
}

/* actor_inspect(pid, timeout_ms) : Result(String, String), stdlib-only
 * (Actor.inspect_state).  Err is "self", "dead", "timeout", "busy", or the
 * answerer's own reason. */
void *march_actor_inspect(void *actor, int64_t timeout_ms) {
    march_proc *caller = march_sched_current();
    if (!caller) return mk_err_cstr("not in scheduler context");
    if (caller->actor == actor) return mk_err_cstr("self");
    if (!actor_alive_load(actor)) return mk_err_cstr("dead");
    int64_t corr = atomic_fetch_add_explicit(&g_next_call_corr, 1, memory_order_relaxed);
    void *reply_ref = march_alloc(16 + 16);
    MARCH_SET_TAG(reply_ref, MARCH_REPLY_REF_TAG);
    MARCH_FIELD(reply_ref, 0) = (caller->pid << 1) | 1;
    MARCH_FIELD(reply_ref, 1) = (corr << 1) | 1;
    void *request = march_alloc(40);
    MARCH_SET_TAG(request, MARCH_SYS_INSPECT_TAG);
    MARCH_FIELD(request, 0) = (int64_t)(uintptr_t)reply_ref;
    MARCH_FIELD(request, 1) = 0;
    MARCH_FIELD(request, 2) = 0;   /* render, not a migration check */
    march_reclaim_enter();
    march_actor_meta *meta = find_meta(actor);
    march_proc *gt = meta ? meta_gt(meta) : NULL;
    /* Registered like a call, so march_actor_reply (which answers it through
     * inspect_reply) finds it open. */
    if (gt) open_call_add(corr, caller->pid, gt->pid);
    int rc = gt ? march_sched_send_unlimited(gt, request) : MARCH_SEND_DEAD;
    march_reclaim_exit();
    if (rc == MARCH_SEND_DEAD) {
        open_call_close(corr, NULL);
        march_decrc(request);          /* not enqueued: ours (a shallow free) */
        march_decrc(reply_ref);
        return mk_err_cstr("dead");
    }
    if (rc != MARCH_SEND_OK) return mk_err_cstr("dropped");   /* disposed by the send */
    void *r = actor_call_wait(corr, timeout_ms, 0);
    /* actor_call_wait: Ok(answer) where answer is the answerer's Result, or
     * Err(no reply). */
    /* r's one field is ours either way; march_decrc(r) frees only r. */
    void *inner = (void *)(uintptr_t)MARCH_FIELD(r, 0);
    int ok = ((march_hdr *)r)->tag == 0;
    march_decrc(r);
    if (ok) return inner;
    march_decrc(inner);
    return mk_err_cstr("timeout");
}

/* Actor.inspect_state for a thread that is not a green thread: the observe
 * socket's STATE verb (march_observe_debug.c).  See march_observe.h. */
void *march_pid_of_int(int64_t n);

int march_actor_inspect_external(int64_t pid, int64_t timeout_ms, char **out) {
    *out = NULL;
    void *actor = march_pid_of_int(pid);          /* owned, or the dead sentinel */
    if (!actor_alive_load(actor)) {
        march_decrc(actor);
        *out = strdup("dead");
        return 0;
    }
    inspect_waiter *w = (inspect_waiter *)calloc(1, sizeof *w);
    if (!w) { march_decrc(actor); *out = strdup("out of memory"); return 0; }
    pthread_mutex_init(&w->mu, NULL);
    pthread_cond_init(&w->cv, NULL);
    w->refs = 2;
    void *request = march_alloc(40);
    MARCH_SET_TAG(request, MARCH_SYS_INSPECT_TAG);
    MARCH_FIELD(request, 0) = 0;
    MARCH_FIELD(request, 1) = (int64_t)(uintptr_t)w;
    MARCH_FIELD(request, 2) = 0;   /* render, not a migration check */
    march_reclaim_enter();
    march_actor_meta *meta = find_meta(actor);
    march_proc *gt = meta ? meta_gt(meta) : NULL;
    int rc = gt ? march_sched_send_unlimited(gt, request) : MARCH_SEND_DEAD;
    march_reclaim_exit();
    march_decrc(actor);
    if (rc != MARCH_SEND_OK) {
        march_decrc(request);
        w->refs = 1;                               /* the request never held it */
        inspect_waiter_release(w);
        *out = strdup("dead");
        return 0;
    }
    struct timespec dl;
    clock_gettime(CLOCK_REALTIME, &dl);
    int64_t ns = (int64_t)dl.tv_nsec + (timeout_ms % 1000) * 1000000;
    dl.tv_sec += (time_t)(timeout_ms / 1000 + ns / 1000000000);
    dl.tv_nsec = (long)(ns % 1000000000);
    pthread_mutex_lock(&w->mu);
    while (!w->done)
        if (pthread_cond_timedwait(&w->cv, &w->mu, &dl) == ETIMEDOUT) break;
    int done = w->done, ok = w->ok;
    char *text = w->text;
    w->text = NULL;
    pthread_mutex_unlock(&w->mu);
    inspect_waiter_release(w);
    if (!done) { *out = strdup("timeout"); return 0; }
    *out = text ? text : strdup("");
    return ok;
}

/* ── Hot reload M10: the live-data migration check ─────────────────────────
 * specs/2026-11-04-lemmas-hcr-actors-choreography-design.md §3.3 item 3.
 * Before ACTIVATE, the reload server runs the NEW build's
 * __migrate_check_<Actor> (Desugar_migrate_check: migrate_state, then the new
 * state contract) on a copy of every live actor's state.  It runs on the
 * actor's own thread between handlers, as an inspect request does (field 2
 * holds the check), so the state is never read mid-handler.  The state is
 * incrc'd first: the check owns one reference and releases it, and Perceus
 * cannot reuse the live record in place.  The answer is Ok(verdict), the
 * String the check returned ("" holds, "!p" p fails, "?p; q" p and q were not
 * evaluable), or Err(why) when nothing was checked yet ("behind": the actor
 * has not reached the current epoch, so its state is not the deployed
 * shape). */
static void actor_answer_migrate_check(march_actor_meta *meta, march_proc *self,
                                       void *actor, void *request,
                                       void *(*check)(void *)) {
    if (!self) { inspect_reply(request, mk_err_cstr("no scheduler")); return; }
    if (meta->dispatch_name_id
            && atomic_load_explicit(&self->code_epoch, memory_order_relaxed)
               != march_epoch_current()) {
        inspect_reply(request, mk_err_cstr("behind"));
        return;
    }
    int64_t *a = (int64_t *)actor;
    void *state = (void *)(uintptr_t)a[4];
    void *frame_mark = march_frame_mark();
    march_cap_mark_t auth_mark = march_cap_mark();
    jmp_buf jb;
    jmp_buf *saved_crash = self->crash_jmp;
    self->crash_jmp = &jb;
    void *result;
    if (_setjmp(jb) == 0) {
        march_incrc(state);
        void *verdict = check(state);
        result = mk_ok(verdict);
    } else {
        /* The migration (or the contract) panicked on this state: a failed
         * check, not an unanswered one.  The copy's reference may leak. */
        march_frame_unwind(frame_mark);
        march_cap_unwind(auth_mark);
        const char *m = self->crash_message ? self->crash_message : "panic";
        size_t mlen = self->crash_message ? self->crash_message_len : 5;
        char buf[256];
        snprintf(buf, sizeof buf, "!the migration panicked: %.*s",
                 (int)(mlen > 200 ? 200 : mlen), m);
        free(self->crash_message);
        self->crash_message = NULL;
        self->crash_message_len = 0;
        result = mk_ok(march_string_lit(buf, (int64_t)strlen(buf)));
    }
    self->crash_jmp = saved_crash;
    inspect_reply(request, result);
}

/* Ask one actor to run [check]; 1 sent ([*wp] the waiter to read), 0 the
 * actor is gone. */
static int migrate_check_send(march_actor_meta *m, void *(*check)(void *),
                              inspect_waiter **wp) {
    inspect_waiter *w = (inspect_waiter *)calloc(1, sizeof *w);
    if (!w) return 0;
    pthread_mutex_init(&w->mu, NULL);
    pthread_cond_init(&w->cv, NULL);
    w->refs = 2;
    void *request = march_alloc(40);
    MARCH_SET_TAG(request, MARCH_SYS_INSPECT_TAG);
    MARCH_FIELD(request, 0) = 0;
    MARCH_FIELD(request, 1) = (int64_t)(uintptr_t)w;
    void *raw; memcpy(&raw, &check, sizeof(raw));
    MARCH_FIELD(request, 2) = (int64_t)(uintptr_t)raw;
    march_reclaim_enter();
    march_proc *gt = meta_gt(m);
    int rc = gt ? march_sched_send_unlimited(gt, request) : MARCH_SEND_DEAD;
    march_reclaim_exit();
    if (rc != MARCH_SEND_OK) {
        march_decrc(request);
        w->refs = 1;
        inspect_waiter_release(w);
        return 0;
    }
    *wp = w;
    return 1;
}

int march_hcr_migrate_check(uint32_t slot, void *(*check)(void *), int64_t timeout_ms,
                            char *out, size_t outsz, int *n_checked, char *unchecked,
                            size_t unchecked_sz) {
    *n_checked = 0;
    if (out && outsz) out[0] = '\0';
    if (unchecked && unchecked_sz) unchecked[0] = '\0';
    size_t n = 0;
    hcr_target *t = hcr_snapshot(slot, &n);
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    int64_t deadline = (int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000 + timeout_ms;
    int failed = 0;
    for (size_t i = 0; i < n && !failed; i++) {
        march_actor_meta *m = t[i].meta;
        int64_t pid = pe_pid_or_0(m->pe);
        for (;;) {
            inspect_waiter *w = NULL;
            if (!march_is_alive(m->actor) || !migrate_check_send(m, check, &w))
                break;                                   /* gone: nothing to check */
            struct timespec dl = { (time_t)(deadline / 1000), (long)(deadline % 1000) * 1000000 };
            pthread_mutex_lock(&w->mu);
            while (!w->done)
                if (pthread_cond_timedwait(&w->cv, &w->mu, &dl) == ETIMEDOUT) break;
            int done = w->done, ok = w->ok;
            char *text = w->text;
            w->text = NULL;
            pthread_mutex_unlock(&w->mu);
            inspect_waiter_release(w);
            if (!done) {
                snprintf(out, outsz, "pid:%lld timeout", (long long)pid);
                failed = 1;
                free(text);
                break;
            }
            if (!ok) {
                /* "busy" (asked inside a receive) or "behind" (not at the
                 * current epoch yet): ask again until the deadline. */
                int retry = text && (!strcmp(text, "busy") || !strcmp(text, "behind"));
                if (retry) {
                    free(text);
                    clock_gettime(CLOCK_REALTIME, &now);
                    if ((int64_t)now.tv_sec * 1000 + now.tv_nsec / 1000000 >= deadline) {
                        snprintf(out, outsz, "pid:%lld timeout", (long long)pid);
                        failed = 1;
                        break;
                    }
                    struct timespec ms = { 0, 5 * 1000000 };
                    nanosleep(&ms, NULL);
                    continue;
                }
                if (text && !strcmp(text, "dead")) { free(text); break; }
                snprintf(out, outsz, "pid:%lld %s", (long long)pid, text ? text : "no answer");
                failed = 1;
                free(text);
                break;
            }
            /* Ok(verdict). */
            if (text && text[0] == '!') {
                snprintf(out, outsz, "pid:%lld %s", (long long)pid, text + 1);
                failed = 1;
            } else {
                (*n_checked)++;
                if (text && text[0] == '?' && unchecked && unchecked_sz)
                    snprintf(unchecked, unchecked_sz, "%s", text + 1);
            }
            free(text);
            break;
        }
    }
    for (size_t i = 0; i < n; i++) {
        march_decrc(t[i].meta->actor);
        meta_put(t[i].meta);   /* hcr_snapshot's pin */
    }
    free(t);
    return failed ? -1 : 0;
}


/* ── Float builtins ──────────────────────────────────────────────────── */

double march_float_abs(double f) { return fabs(f); }
/* Float -> Int (float_ceil/floor/round/truncate and float_to_int).  [r] is
 * the argument already rounded to a whole number.  A bare (int64_t) cast of
 * NaN or of a value outside int64 is undefined behaviour in C (arm64
 * saturates, x86-64 gives INT64_MIN), and a value in [2^62, 2^63) fits int64
 * but not March's 63-bit Int, so it would wrap when tagged.  Both panic
 * instead, with the interpreter's messages (eval_runtime.ml's
 * int_of_float_checked) byte for byte.  -0x1p62 and 0x1p62 are exact
 * doubles, so the comparison is exact; NaN fails it and is tested first. */
static int64_t march_float_int_checked(double r, const char *op) {
    if (r >= -0x1p62 && r < 0x1p62) return (int64_t)r;
    char m[64];
    snprintf(m, sizeof m, "%s: %s", op,
             r != r ? "cannot convert NaN to Int" : "value out of Int range");
    march_panic_owned(march_string_lit(m, (int64_t)strlen(m)));
    abort();  /* march_panic does not return */
}

int64_t march_float_ceil(double f) { return march_float_int_checked(ceil(f), "float_ceil"); }
int64_t march_float_floor(double f) { return march_float_int_checked(floor(f), "float_floor"); }
int64_t march_float_round(double f) { return march_float_int_checked(round(f), "float_round"); }
int64_t march_float_truncate(double f) { return march_float_int_checked(trunc(f), "float_truncate"); }
double march_int_to_float(int64_t n) { return (double)n; }

/* ── Math builtins ───────────────────────────────────────────────────── */

double march_math_sin(double f)   { return sin(f); }
double march_math_cos(double f)   { return cos(f); }
double march_math_tan(double f)   { return tan(f); }
double march_math_asin(double f)  { return asin(f); }
double march_math_acos(double f)  { return acos(f); }
double march_math_atan(double f)  { return atan(f); }
double march_math_atan2(double y, double x) { return atan2(y, x); }
double march_math_sinh(double f)  { return sinh(f); }
double march_math_cosh(double f)  { return cosh(f); }
double march_math_tanh(double f)  { return tanh(f); }
double march_math_sqrt(double f)  { return sqrt(f); }
double march_math_cbrt(double f)  { return cbrt(f); }
double march_math_exp(double f)   { return exp(f); }
double march_math_exp2(double f)  { return exp2(f); }
double march_math_log(double f)   { return log(f); }
double march_math_log2(double f)  { return log2(f); }
double march_math_log10(double f) { return log10(f); }
double march_math_pow(double b, double e) { return pow(b, e); }

/* ── Extended string builtins ────────────────────────────────────────── */

/* Helper: None = raw 0 in the niche representation. */
/* The other two types this runtime builds cells for itself.  Both are
 * declared with BARE TIR names (the descriptor's `T` lines read `List` and
 * `Result`), and the C builders' tags already match the declaration order the
 * descriptor is keyed by -- Nil=0/Cons=1, Ok=0/Err=1 -- which is what makes
 * the stamp meaningful rather than merely present.
 *
 * Every mk_ok/mk_err/make_cons/make_nil call site in this file builds the
 * type its name says (audited: 14 mk_ok, 3 mk_err, 10 make_cons, 15
 * make_nil), so the id is a property of the helper, not of the caller.  A
 * helper reused for some other shape would print a confidently wrong
 * constructor, which is strictly worse than the "#<tag:N>" being fixed. */
static int32_t list_type_id(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "List");
}
static int32_t result_type_id(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "Result");
}

static void *make_none(void) {
    return (void *)0;
}

/* Helper: Some(int) = tagged immediate (val<<1)|1.
 * march_alloc never returns 0 or an odd-bit pointer, so niche None=0 and
 * Some(int)=odd are unambiguous against any heap pointer payload. */
static void *make_some_i64(int64_t val) {
    return (void *)(((int64_t)val << 1) | 1);
}

/* Helper: Some(ptr) = the raw pointer (heap ptr is always nonzero). */
static void *make_some_ptr(void *val) {
    return val;
}

/* Helper: allocate a Nil list node (tag=0). */
static void *make_nil(void) {
    void *nil = march_alloc(16);
    ((march_hdr *)nil)->pad = list_type_id();
    return nil;
}

/* Helper: allocate a Cons(head, tail) list node (tag=1). */
static void *make_cons(void *head, void *tail) {
    void *cons = march_alloc(16 + 16);  /* header + 2 ptr fields */
    int32_t *tp = (int32_t *)((char *)cons + 8);
    tp[0] = 1;  /* tag = Cons */
    ((march_hdr *)cons)->pad = list_type_id();
    void **fp = (void **)((char *)cons + 16);
    fp[0] = head;
    fp[1] = tail;
    return cons;
}

/* ── Run-time authority (ocap phase 4) ───────────────────────────────────
 *
 * specs/plans/2026-11-15-ocap-p4-runtime-plan.md, Task 1.  The current
 * authority is a list of Authority.Layer values (stdlib/authority.march),
 * innermost first, held in the running green thread's slot (march_proc.auth,
 * read through the scheduler's noinline march_sched_auth_slot: procs migrate
 * across OS threads, so the slot is never a _Thread_local of its own), else
 * the launch layers, set once at startup.  NULL is "empty" in both places.
 * The interpreter (lib/eval/eval_builtins.ml) and the JS runtime
 * (runtime/march_runtime.mjs) implement the same builtins over the list value
 * itself.
 *
 * march_cap_check_raw's fast path (runtime/march_extras.c) reads only the
 * two globals below: with no launch layers and no frame ever pushed, no slot
 * can be non-empty, so it answers 0 without touching TLS. */
_Atomic(void *) march_cap_launch = NULL;
_Atomic int march_cap_frames_ever = 0;
static _Atomic int march_cap_launch_set = 0;

/* A CapAuthRef is generic-RC to the compiler (no drop glue: it has no type
 * declaration), and march_decrc frees a cell without releasing its fields.
 * So the runtime releases the slot values IT drops (cap_restore's old slot, a
 * dead proc's slot) structurally, by the shapes stdlib/authority.march
 * declares:
 *   List(Layer)    Nil = tag 0 | Cons(Layer, List(Layer)) = tag 1
 *   Layer          Layer(CapLimit, String, List(CapEntry))   = tag 0
 *   CapLimit       ByLaunch = 0 | ByFnNeeds .. ByGrant(String) = 1..4
 *                  | ByMock(Int) = 5 (a scalar field: never followed)
 *   CapEntry       CapEntry(String, Arg)                   = tag 0
 *   Arg            Any = 0 | Paths(List(String)) = 1 | Hosts(String) = 2
 *                  | Names(List(String), List(String))    = 3
 *                  | HostAt(String, String, Bool, Int)    = 4
 *                    (fields 2 and 3 are scalars: never followed)
 *                  | PathsAt(List(String))                = 5
 * A cell is descended into only when this reference is its last (rc 1: no
 * other holder exists to race with), and only on a tag this table names.  A
 * type whose short name collides with a user type takes a global tag from
 * Llvm_builtins.collision_tag_base, far above these, so it is never misread:
 * at worst its fields leak.  Change a constructor there, change this. */
enum { CAP_K_LAYERS, CAP_K_LAYER, CAP_K_LIMIT, CAP_K_SCOPES, CAP_K_SCOPE,
       CAP_K_ARG, CAP_K_STRINGS, CAP_K_STRING };

static void march_cap_release_k(void *p, int k) {
    while (IS_HEAP_PTR(p)) {
        int64_t rc = march_rc_peek(p);
        if (rc >= MARCH_RC_IMMORTAL) return;
        void *next = NULL;
        int next_k = k;
        if (rc == 1) {
            int32_t tag = ((march_hdr *)p)->tag;
            void **f = (void **)((char *)p + 16);
            switch (k) {
            case CAP_K_LAYERS:
            case CAP_K_SCOPES:
            case CAP_K_STRINGS:
                if (tag == 1) {
                    march_cap_release_k(f[0], k == CAP_K_LAYERS ? CAP_K_LAYER
                                            : k == CAP_K_SCOPES ? CAP_K_SCOPE
                                            : CAP_K_STRING);
                    next = f[1];   /* the tail: iterate, don't recurse */
                }
                break;
            case CAP_K_LAYER:
                if (tag == 0) {
                    march_cap_release_k(f[0], CAP_K_LIMIT);
                    march_cap_release_k(f[1], CAP_K_STRING);
                    next = f[2]; next_k = CAP_K_SCOPES;
                }
                break;
            case CAP_K_LIMIT:
                if (tag >= 1 && tag <= 4) { next = f[0]; next_k = CAP_K_STRING; }
                break;
            case CAP_K_SCOPE:
                if (tag == 0) {
                    march_cap_release_k(f[0], CAP_K_STRING);
                    next = f[1]; next_k = CAP_K_ARG;
                }
                break;
            case CAP_K_ARG:
                if (tag == 1) { next = f[0]; next_k = CAP_K_STRINGS; }
                else if (tag == 2) { next = f[0]; next_k = CAP_K_STRING; }
                else if (tag == 3) {
                    march_cap_release_k(f[0], CAP_K_STRINGS);
                    next = f[1]; next_k = CAP_K_STRINGS;
                }
                else if (tag == 4) {
                    march_cap_release_k(f[0], CAP_K_STRING);
                    next = f[1]; next_k = CAP_K_STRING;
                }
                else if (tag == 5) { next = f[0]; next_k = CAP_K_STRINGS; }
                break;
            default:
                break;
            }
        }
        march_decrc(p);
        p = next;
        k = next_k;
    }
}

/* Releases one reference to a slot value (a List(Authority.Layer) or NULL). */
void march_cap_release(void *layers) {
    march_cap_release_k(layers, CAP_K_LAYERS);
}

/* Makes every cell of a value of shape [k] immortal, by the same table as
 * march_cap_release_k.  A cell that is already immortal (a literal string, a
 * static nullary constructor) is left alone, and so are its fields: nothing
 * mortal hangs off an immortal cell here. */
static void march_cap_immortalize_k(void *p, int k) {
    while (IS_HEAP_PTR(p)) {
        if (march_rc_peek(p) >= MARCH_RC_IMMORTAL) return;
        __atomic_store_n(&((march_hdr *)p)->rc, MARCH_RC_IMMORTAL, __ATOMIC_RELAXED);
        if (gc_trace_on()) gc_emit("immortal", p, 0, MARCH_RC_IMMORTAL, ((march_hdr *)p)->tag);
        int32_t tag = ((march_hdr *)p)->tag;
        void **f = (void **)((char *)p + 16);
        void *next = NULL;
        int next_k = k;
        switch (k) {
        case CAP_K_LAYERS:
        case CAP_K_SCOPES:
        case CAP_K_STRINGS:
            if (tag == 1) {
                march_cap_immortalize_k(f[0], k == CAP_K_LAYERS ? CAP_K_LAYER
                                        : k == CAP_K_SCOPES ? CAP_K_SCOPE
                                        : CAP_K_STRING);
                next = f[1];
            }
            break;
        case CAP_K_LAYER:
            if (tag == 0) {
                march_cap_immortalize_k(f[0], CAP_K_LIMIT);
                march_cap_immortalize_k(f[1], CAP_K_STRING);
                next = f[2]; next_k = CAP_K_SCOPES;
            }
            break;
        case CAP_K_LIMIT:
            if (tag >= 1 && tag <= 4) { next = f[0]; next_k = CAP_K_STRING; }
            break;
        case CAP_K_SCOPE:
            if (tag == 0) {
                march_cap_immortalize_k(f[0], CAP_K_STRING);
                next = f[1]; next_k = CAP_K_ARG;
            }
            break;
        case CAP_K_ARG:
            if (tag == 1) { next = f[0]; next_k = CAP_K_STRINGS; }
            else if (tag == 2) { next = f[0]; next_k = CAP_K_STRING; }
            else if (tag == 3) {
                march_cap_immortalize_k(f[0], CAP_K_STRINGS);
                next = f[1]; next_k = CAP_K_STRINGS;
            }
            else if (tag == 4) {
                march_cap_immortalize_k(f[0], CAP_K_STRING);
                next = f[1]; next_k = CAP_K_STRING;
            }
            else if (tag == 5) { next = f[0]; next_k = CAP_K_STRINGS; }
            break;
        default:
            break;
        }
        p = next;
        k = next_k;
    }
}

/* A framed function's layer, built once (ocap phase 4, lib/tir/auth_rt.ml).
 * The compiler emits every call to a `<f>$auth_layer` function as a call of
 * this, with a per-site cell: the first call runs [build]
 * (Authority.frame_layer, which parses the needs clause), makes the result
 * immortal and publishes it; every later call returns it without parsing,
 * allocating or touching a count.  Immortal, so the frames of every thread
 * can share it with no RC traffic, and cap_restore's walk stops at it.  Two
 * threads racing on a cold cell both build; the loser's copy, already
 * immortal (it must be before it is published: a reader treats the result
 * as a reference it may drop), is left unreferenced, a bounded one-time
 * cost. */
void *march_cap_layer_once(void **cell, void *(*build)(void)) {
    _Atomic(void *) *slot = (_Atomic(void *) *)cell;
    void *cached = atomic_load_explicit(slot, memory_order_acquire);
    if (cached) return cached;
    void *layer = build();
    march_cap_immortalize_k(layer, CAP_K_LAYER);
    void *winner = NULL;
    if (atomic_compare_exchange_strong_explicit(
            slot, &winner, layer, memory_order_acq_rel, memory_order_acquire))
        return layer;
    return winner;
}

static int march_cap_is_nil(void *l) {
    return !IS_HEAP_PTR(l) || ((march_hdr *)l)->tag == 0;
}

/* The slot of the running green thread (or of this OS thread, outside one). */
static inline void **march_cap_slot(void) { return march_sched_auth_slot(); }

/* Sets the "a frame was pushed" flag.  Loaded first: in a hot loop of
 * frame entries and captured calls the flag is already set, and a plain
 * store would keep writing a cache line every thread reads. */
static inline void march_cap_note_frame(void) {
    if (!atomic_load_explicit(&march_cap_frames_ever, memory_order_relaxed))
        atomic_store_explicit(&march_cap_frames_ever, 1, memory_order_relaxed);
}

/* One shared, immortal Nil for "no layers" (Task 10b): cap_layers used to
 * allocate a fresh Nil on every call made with an empty slot and no launch
 * layers, i.e. on every frame entry from the launch authority (twice: once
 * in Authority.enter_fn's decision-6 compare, once in cap_push).  Immortal,
 * so a reader's drop is a no-op and nothing ever reuses it in place (an
 * immortal cell is never unique).  Two threads racing on the first call
 * both build one; the loser frees its own, never published. */
static _Atomic(void *) march_cap_nil_cell = NULL;
static void *march_cap_nil(void) {
    void *nil = atomic_load_explicit(&march_cap_nil_cell, memory_order_acquire);
    if (nil) return nil;
    void *mine = make_nil();
    __atomic_store_n(&((march_hdr *)mine)->rc, MARCH_RC_IMMORTAL, __ATOMIC_RELAXED);
    void *winner = NULL;
    if (atomic_compare_exchange_strong_explicit(
            &march_cap_nil_cell, &winner, mine, memory_order_acq_rel, memory_order_acquire)) {
        /* Only the winner is immortal: the loser's cell is made mortal again
         * and freed below, and an "immortal" event for it would sit in the
         * trace before its "free". */
        if (gc_trace_on()) gc_emit("immortal", mine, 0, MARCH_RC_IMMORTAL, 0);
        return mine;
    }
    __atomic_store_n(&((march_hdr *)mine)->rc, 1, __ATOMIC_RELAXED);
    march_decrc(mine);
    return winner;
}

/* The layers in force under [cur] (a slot value): a new reference. */
static inline void *march_cap_layers_of(void *cur) {
    if (cur == NULL)
        cur = atomic_load_explicit(&march_cap_launch, memory_order_acquire);
    if (cur == NULL) return march_cap_nil();
    march_incrc(cur);
    return cur;
}

void *march_cap_layers(void) {
    return march_cap_layers_of(*march_cap_slot());
}

/* Sets the launch layers, once: 1 (and [layers] released) when they were
 * already set.  The C policy's launch (march_authority.c) calls this
 * directly, so a printing binary does not link march_panic. */
int march_cap_set_launch_once(void *layers) {
    if (atomic_exchange_explicit(&march_cap_launch_set, 1, memory_order_acq_rel)) {
        march_cap_release(layers);
        return 1;
    }
    if (march_cap_is_nil(layers)) {   /* an empty launch keeps the fast path */
        march_cap_release(layers);
        return 0;
    }
    atomic_store_explicit(&march_cap_launch, layers, memory_order_release);
    return 0;
}

void march_cap_set_launch(void *layers) {
    if (march_cap_set_launch_once(layers))
        march_panic_owned(march_string_lit("cap_set_launch: the launch authority is already set", 51));
}

void *march_cap_save(void) {
    void *cur = *march_cap_slot();
    march_incrc(cur);
    return cur;
}

/* ── The saved stack ──────────────────────────────────────────────────────
 *
 * Entering a frame (march_cap_push) or a captured body (march_cap_enter)
 * replaces the slot; the authority that was in force goes on the green
 * thread's saved stack (march_auth_state.saved), reference and all, and the
 * caller gets a TOKEN naming that entry.  march_cap_restore(token) pops the
 * entry back into the slot.
 *
 * The runtime holds the reference, not the compiled code, because a panic
 * abandons compiled code's locals: with the reference in a local, a catcher
 * could not tell whether the abandoned frame still held it (and adopt it)
 * or had already dropped it (a saved value nothing restores is dead after
 * the push), so it took a second reference and the first leaked, with the
 * whole chain below it.  Now march_cap_unwind pops to the depth of its
 * mark and releases exactly what the abandoned frames had saved.
 *
 * A token is ((index + 1) << 1) | 1: odd, so IS_HEAP_PTR rejects it and the
 * compiler's own incrc/decrc/march_cap_release on a CapAuthRef holding one
 * is a no-op, as it must be (a token carries no reference).  The word 1 is
 * "nothing to put back" (cap_enter of the authority already in force).  An
 * even word is a real authority with its own reference (march_cap_save),
 * which march_cap_restore installs as before. */
#define MARCH_CAP_SAME ((uintptr_t)1)

static inline void *march_cap_token(uint32_t index) {
    return (void *)((((uintptr_t)index + 1) << 1) | 1);
}

/* [old] (the slot's reference to it) onto the saved stack; its token. */
static inline void *march_cap_saved_push(march_auth_state *st, void *old) {
    if (__builtin_expect(st->len == st->cap, 0)) {
        uint32_t cap = st->cap ? st->cap * 2 : 16;
        void **v = (void **)realloc(st->saved, (size_t)cap * sizeof(void *));
        if (!v) { fprintf(stderr, "march: out of memory (authority stack)\n"); abort(); }
        st->saved = v;
        st->cap = cap;
    }
    st->saved[st->len] = old;
    return march_cap_token(st->len++);
}

/* Leaves the saved stack [depth] entries deep: entry [depth] goes back in
 * the slot, the entries above it (frames left without a restore: a panic,
 * or a tail call out of a frame) and the slot's old value are released.
 * Nothing to do when the stack is already that shallow. */
static void march_cap_pop_to(march_auth_state *st, uint32_t depth) {
    uint32_t len = st->len;
    if (len <= depth) return;
    void *old = st->auth;
    st->auth = st->saved[depth];
    st->len = depth;
    for (uint32_t i = len - 1; i > depth; i--) march_cap_release(st->saved[i]);
    march_cap_release(old);
}

/* cap_restore past its first test: a token pops the saved stack (one entry
 * when the frame is the innermost, the usual case; more when frames above it
 * were left without a restore), an authority of its own (march_cap_save) is
 * installed.  Out of line so that march_cap_restore's no-op path saves no
 * registers: inlined, it cost every captured call four more instructions
 * than before the saved stack (bench/cap_capture_closures.march). */
static __attribute__((noinline)) void march_cap_restore_slow(uintptr_t w) {
    march_auth_state *st = march_sched_auth_state();
    void *old = st->auth;
    if (w & 1) {
        uint32_t depth = (uint32_t)(w >> 1) - 1;
        if (__builtin_expect(st->len != depth + 1, 0)) {
            march_cap_pop_to(st, depth);
            return;
        }
        st->auth = st->saved[depth];
        st->len = depth;
    } else {
        st->auth = (void *)w;
    }
    march_cap_release(old);
}

/* Leaves a captured body or a frame.  The word 1 (cap_enter changed
 * nothing) is a no-op without even reading the slot. */
void march_cap_restore(void *saved) {
    if ((uintptr_t)saved == MARCH_CAP_SAME) return;
    march_cap_restore_slow((uintptr_t)saved);
}

/* Where a panic catcher is entered: the saved stack's depth, and the
 * authority in force (no reference taken: the slot keeps it). */
march_cap_mark_t march_cap_mark(void) {
    march_auth_state *st = march_sched_auth_state();
    march_cap_mark_t m = { st->auth, st->len, st->elen };
    return m;
}

/* After a caught panic: the authority of [mark] in force again.  The panic
 * longjmped past the restores of the frames and captured bodies it was
 * inside, so the slot may still hold one of theirs, and the code after the
 * catch would run under it (the interpreter restores on the way out,
 * lib/eval/eval.ml's Fun.protect; this makes the compiled runtimes agree).
 * Popping to the mark's depth puts back what the first abandoned frame
 * saved, which is the mark's authority, and releases the rest.
 *
 * The second step covers a slot changed without the stack (stdlib-internal
 * code that installs a march_cap_save value by hand): the mark's authority
 * goes back with a reference of its own. */
void march_cap_unwind(march_cap_mark_t mark) {
    march_auth_state *st = march_sched_auth_state();
    /* The handle uses the panic jumped out of (march_handle.c, "The entered
     * stack"): left here, at every site that puts the authority back. */
    if (__builtin_expect(st->elen > mark.handles, 0)) march_handle_unwind_to(mark.handles);
    march_cap_pop_to(st, mark.depth);
    void *cur = st->auth;
    if (cur == mark.auth) return;
    march_incrc(mark.auth);
    st->auth = mark.auth;
    march_cap_release(cur);
}

/* Frame entry from the launch authority (an empty slot) pushes
 * Cons(layer, <launch layers or Nil>), the same value every time for one
 * frame.  Task 10b caches it, immortal, in a small table keyed by the
 * layer (immortal and per frame, from march_cap_layer_once, so its address
 * is a stable key), instead of allocating it on entry and freeing it on
 * leave.  An entry is written once (a CAS from empty) and never replaced,
 * so at most MARCH_CAP_PUSH_CACHE cells are ever cached and a reader may
 * keep using any cell it loaded.  A collision, a mortal layer or a
 * non-empty slot (a frame inside a frame: its tail is the outer, mortal
 * stack) takes the allocating path, as before. */
#define MARCH_CAP_PUSH_CACHE 64
static _Atomic(void *) march_cap_push_cache[MARCH_CAP_PUSH_CACHE];

static void *march_cap_push_top(void *layer, void *cur) {
    if (cur == NULL && IS_HEAP_PTR(layer) && march_rc_peek(layer) >= MARCH_RC_IMMORTAL) {
        void *below = atomic_load_explicit(&march_cap_launch, memory_order_acquire);
        if (below == NULL) below = march_cap_nil();
        _Atomic(void *) *e =
            &march_cap_push_cache[((uintptr_t)layer >> 4) & (MARCH_CAP_PUSH_CACHE - 1)];
        void *hit = atomic_load_explicit(e, memory_order_acquire);
        if (hit) {
            void **f = (void **)((char *)hit + 16);
            if (f[0] == layer && f[1] == below) return hit;
            return make_cons(layer, march_cap_layers_of(NULL));
        }
        void *top = make_cons(layer, march_cap_layers_of(NULL));
        if (((void **)((char *)top + 16))[1] != below)
            return top;   /* the launch layers were set in between */
        __atomic_store_n(&((march_hdr *)top)->rc, MARCH_RC_IMMORTAL, __ATOMIC_RELAXED);
        void *expected = NULL;
        if (atomic_compare_exchange_strong_explicit(
                e, &expected, top, memory_order_acq_rel, memory_order_acquire)) {
            /* After the swap, so a loser's cell (mortal again below) never
             * has an "immortal" event in the trace. */
            if (gc_trace_on()) gc_emit("immortal", top, 0, MARCH_RC_IMMORTAL, 1);
            return top;
        }
        /* Lost the race: [top] was never published, so it is still ours
         * alone; use it as an ordinary pushed cell. */
        __atomic_store_n(&((march_hdr *)top)->rc, 1, __ATOMIC_RELAXED);
        return top;
    }
    return make_cons(layer, march_cap_layers_of(cur));
}

void *march_cap_push(void *layer) {
    march_cap_note_frame();
    march_auth_state *st = march_sched_auth_state();
    void *old = st->auth;
    st->auth = march_cap_push_top(layer, old);
    return march_cap_saved_push(st, old);   /* the slot's reference moves there */
}

/* A captured function value's entry: [auth] (borrowed) in force for its
 * body.  When [auth] is already in force (the usual case: a value called
 * under the authority it was made under) nothing is written and no count
 * is touched; the tagged result tells cap_restore so. */
void *march_cap_enter(void *auth) {
    march_auth_state *st = march_sched_auth_state();
    void *old = st->auth;
    if (old == auth) return (void *)MARCH_CAP_SAME;
    if (auth != NULL) march_cap_note_frame();
    march_incrc(auth);
    st->auth = auth;
    return march_cap_saved_push(st, old);
}

/* MARCH_GRANT, trimmed of spaces and tabs; "" when unset or blank. */
void *march_cap_grant_text(void) {
    const char *v = getenv("MARCH_GRANT");
    if (v == NULL) v = "";
    while (*v == ' ' || *v == '\t' || *v == '\n' || *v == '\r') v++;
    size_t n = strlen(v);
    while (n > 0 && (v[n - 1] == ' ' || v[n - 1] == '\t'
                     || v[n - 1] == '\n' || v[n - 1] == '\r')) n--;
    return march_string_lit(v, (int64_t)n);
}

/* The current directory, for Authority's path checks (cap_cwd). The same
 * answer as march_process_cwd, under a symbol the capability symbol table
 * does not attribute to IO.Process: every checked operation links it. */
void *march_cap_cwd(void) {
    char buf[4096];
    if (getcwd(buf, sizeof(buf)) == NULL) return march_string_lit("", 0);
    return march_string_lit(buf, (int64_t)strlen(buf));
}

/* The mock registry (ocap phase 7; test builds only). A `mock` block
 * registers its handler record here and its authority layer names it by the
 * returned index, ByMock(id): the layer itself stays an ordinary
 * Authority.Layer that march_cap_release walks by tag. A handler is kept
 * for the life of the process: closures, tasks and actors made inside the
 * block keep reaching it after the block ends, and the registry cannot run
 * the record's drop glue, so a registered handler is never released (a
 * bounded cost of one record per `mock` entry, in test binaries only). */
static pthread_mutex_t march_mock_mu = PTHREAD_MUTEX_INITIALIZER;
static void **march_mock_tab = NULL;
static int64_t march_mock_n = 0, march_mock_cap = 0;

int64_t march_mock_register(void *handler) {
    march_incrc(handler);
    pthread_mutex_lock(&march_mock_mu);
    if (march_mock_n == march_mock_cap) {
        int64_t nc = march_mock_cap ? march_mock_cap * 2 : 16;
        void **nt = (void **)realloc(march_mock_tab, (size_t)nc * sizeof(void *));
        if (nt == NULL) { pthread_mutex_unlock(&march_mock_mu); abort(); }
        march_mock_tab = nt;
        march_mock_cap = nc;
    }
    int64_t id = march_mock_n++;
    march_mock_tab[id] = handler;
    pthread_mutex_unlock(&march_mock_mu);
    return id;
}

void *march_mock_lookup(int64_t id) {
    pthread_mutex_lock(&march_mock_mu);
    void *h = (id >= 0 && id < march_mock_n) ? march_mock_tab[id] : NULL;
    pthread_mutex_unlock(&march_mock_mu);
    march_incrc(h);
    return h;
}

/* Authority.launch_init's launch error (cap_launch_fail): the text on fd 2
 * (verbatim, but for the `--grant` naming below), then exit status 2. Its own symbol, deliberately absent from the
 * capability symbol table (lib/caps/cap_symbols.ml). */
void march_cap_launch_fail(void *text) {
    fflush(stdout);
    if (text != NULL) {
        march_string *s = (march_string *)text;
        const char *p = s->data;
        size_t left = (size_t)s->len;
        /* A grant given as `--grant` (MARCH_GRANT_FROM_FLAG, set by the CLI
         * for the interpreter, --jit and the REPL) is named as the flag, as
         * the interpreter's cap_launch_fail does. */
        static const char var[] = "march: MARCH_GRANT ";
        static const char flag[] = "march: --grant ";
        const char *ff = getenv("MARCH_GRANT_FROM_FLAG");
        if (ff != NULL && left >= sizeof var - 1 && memcmp(p, var, sizeof var - 1) == 0) {
            const char *q = flag;
            size_t ql = sizeof flag - 1;
            while (ql > 0) {
                ssize_t w = write(2, q, ql);
                if (w < 0) { if (errno == EINTR) continue; break; }
                q += w; ql -= (size_t)w;
            }
            p += sizeof var - 1;
            left -= sizeof var - 1;
        }
        while (left > 0) {
            ssize_t w = write(2, p, left);
            if (w < 0) { if (errno == EINTR) continue; break; }
            p += w; left -= (size_t)w;
        }
    }
    _exit(2);
}

/* Helper: allocate a 2-element tuple (tag=0, 2 ptr fields). */
/* actor_terminal_reason(pid_index) -> Option((tag, message)): the reason a
 * local actor died, with DistLink's wire tags (0 Normal, 1 Killed, 2 Crash),
 * or None while it is alive or unknown. Looks up the META by pid index and
 * reads only its terminal fields: a MONITOR_REQ for a pid whose record has
 * already been freed must not touch the record (the meta outlives it). */
static void *make_tuple2(void *a, void *b);
static void *make_cons(void *head, void *tail);
static void *make_nil(void);

/* dist_monitor_pending() -> List((target_pid, (watcher_node, (watcher_pid,
 * (reason_tag, reason_msg))))): every fired-but-unacked MONITOR_FIRE, for the
 * March-side resend. Nested pairs because the runtime can build tuples and
 * cons cells but not records. Collected under the registry lock, allocated
 * outside it. */
struct pending_acc { int64_t *tp; char **node; int64_t *wp; int *tag; char **msg; int n, cap; };
static void pending_cb(int64_t target_pid, const char *watcher_node, int64_t watcher_pid,
                       int reason_tag, const char *reason_msg, void *ctx) {
    struct pending_acc *a = (struct pending_acc *)ctx;
    if (a->n == a->cap) {
        int nc = a->cap ? a->cap * 2 : 8;
        a->tp = realloc(a->tp, sizeof(int64_t) * nc); a->node = realloc(a->node, sizeof(char *) * nc);
        a->wp = realloc(a->wp, sizeof(int64_t) * nc); a->tag = realloc(a->tag, sizeof(int) * nc);
        a->msg = realloc(a->msg, sizeof(char *) * nc); a->cap = nc;
    }
    a->tp[a->n] = target_pid; a->node[a->n] = strdup(watcher_node ? watcher_node : "");
    a->wp[a->n] = watcher_pid; a->tag[a->n] = reason_tag;
    a->msg[a->n] = strdup(reason_msg ? reason_msg : ""); a->n++;
}
void *march_dist_monitor_pending(void) {
    struct pending_acc a = {0};
    march_dist_monitor_pending_walk(pending_cb, &a);
    void *list = make_nil();
    for (int i = a.n - 1; i >= 0; i--) {
        void *tagged_tp = (void *)((a.tp[i] << 1) | 1);
        void *tagged_wp = (void *)((a.wp[i] << 1) | 1);
        void *tagged_tag = (void *)(((int64_t)a.tag[i] << 1) | 1);
        void *inner = make_tuple2(tagged_tag, march_string_lit(a.msg[i], (int64_t)strlen(a.msg[i])));
        void *p2 = make_tuple2(tagged_wp, inner);
        void *p1 = make_tuple2(march_string_lit(a.node[i], (int64_t)strlen(a.node[i])), p2);
        list = make_cons(make_tuple2(tagged_tp, p1), list);
        free(a.node[i]); free(a.msg[i]);
    }
    free(a.tp); free(a.node); free(a.wp); free(a.tag); free(a.msg);
    return list;
}

int64_t march_dist_monitor_forget_node_str(void *node_str) {
    if (!node_str) return 0;
    march_string *s = (march_string *)node_str;
    size_t n = (size_t)s->len;
    char *node = (char *)malloc(n + 1);
    if (!node) return 0;
    memcpy(node, s->data, n); node[n] = 0;
    int64_t r = march_dist_monitor_forget_node(node);
    free(node);
    return r;
}

void march_dist_monitor_ack_pid(int64_t target_pid, int64_t watcher_pid) {
    march_dist_monitor_ack(target_pid, watcher_pid);
}

/* Read from the pid's tombstone, which is never freed: a dead pid can be
 * asked for its terminal reason at any later time. */
void *march_actor_terminal_reason(int64_t pid_index) {
    march_pid_entry *pe = pid_entry(pid_index);
    if (!pe || !atomic_load_explicit(&pe->terminal_set, memory_order_acquire))
        return NULL;
    void *tag = (void *)(((int64_t)pe->terminal_reason << 1) | 1);
    const char *m = pe->terminal_message ? pe->terminal_message : "";
    size_t n = pe->terminal_message ? pe->terminal_message_len : 0;
    return make_tuple2(tag, march_string_lit(m, (int64_t)n));
}

static void *make_tuple2(void *a, void *b) {
    void *tup = march_alloc(16 + 16);
    /* tag stays 0 */
    void **fp = (void **)((char *)tup + 16);
    fp[0] = a;
    fp[1] = b;
    return tup;
}

/* ── SIMD first-byte scan for march_memmem ──────────────────────────────
 *
 * march_simd_memchr is a hand-written vector byte-scanner: broadcast the
 * target byte across a 16-byte register, compare it against the buffer in
 * 64-byte chunks (four 16-byte lanes) to get a per-lane equality mask, use a
 * single cheap "did ANY of the 64 bytes match" reduction to skip the whole
 * chunk on a miss, and only when that reduction says yes, find the exact
 * lane and byte position — falling through to a 16-byte loop and then a
 * scalar tail for whatever is left under 64/16 bytes. This is the same
 * "compiled at build time for the target ISA" split as
 * runtime/march_http_parse_simd.c: SSE2 is the x86-64 ABI baseline (always
 * available, no -msse4.2/-mavx flag needed — unlike that file's SSE4.2
 * PCMPESTRI path) and NEON is the AArch64 ABI baseline (always available on
 * both CI platforms, macos-15 arm64 and any aarch64 Linux target; see
 * bin/main.ml's arch_cflags, which passes -msse4.2 only for X86_64/Native
 * and leaves arm64 flag-less with the comment "NEON by default"). Anything
 * else (32-bit ARM without NEON, WASM) falls back to plain libc memchr,
 * which is always correct.
 *
 * Each of the three implementations has IDENTICAL contract to libc memchr:
 * given a starting pointer and byte count, return a pointer to the first
 * occurrence of the target byte in that exact range, or NULL. Because every
 * loop stage's trip count is gated on its own chunk size fitting in what's
 * left (i + 64 <= n, then i + 16 <= n, then plain i < n for the scalar
 * tail), no load ever starts past `n` minus its own width — no
 * out-of-bounds read for any n, including n < 16 (neither vector loop body
 * ever runs then).
 */

#if defined(__SSE2__)
#include <emmintrin.h>
/* Four 16-byte lanes (64 bytes/iteration) so the common "no match in this
 * chunk" case pays one OR + one movemask-and-test across the whole 64 bytes
 * instead of a movemask-and-branch every 16 — libc memchr on both platforms
 * this runtime targets does the equivalent wide-chunk trick, and a plain
 * 16-bytes-at-a-time loop measured meaningfully slower than it in practice. */
static const char *march_simd_memchr(const char *p, char c, size_t n) {
    const __m128i target = _mm_set1_epi8(c);
    size_t i = 0;
    for (; i + 64 <= n; i += 64) {
        __m128i c0 = _mm_loadu_si128((const __m128i *)(p + i));
        __m128i c1 = _mm_loadu_si128((const __m128i *)(p + i + 16));
        __m128i c2 = _mm_loadu_si128((const __m128i *)(p + i + 32));
        __m128i c3 = _mm_loadu_si128((const __m128i *)(p + i + 48));
        __m128i e0 = _mm_cmpeq_epi8(c0, target);
        __m128i e1 = _mm_cmpeq_epi8(c1, target);
        __m128i e2 = _mm_cmpeq_epi8(c2, target);
        __m128i e3 = _mm_cmpeq_epi8(c3, target);
        __m128i any = _mm_or_si128(_mm_or_si128(e0, e1), _mm_or_si128(e2, e3));
        if (_mm_movemask_epi8(any)) {
            int m0 = _mm_movemask_epi8(e0);
            if (m0) return p + i + __builtin_ctz((unsigned)m0);
            int m1 = _mm_movemask_epi8(e1);
            if (m1) return p + i + 16 + __builtin_ctz((unsigned)m1);
            int m2 = _mm_movemask_epi8(e2);
            if (m2) return p + i + 32 + __builtin_ctz((unsigned)m2);
            int m3 = _mm_movemask_epi8(e3);
            return p + i + 48 + __builtin_ctz((unsigned)m3);
        }
    }
    for (; i + 16 <= n; i += 16) {
        __m128i chunk = _mm_loadu_si128((const __m128i *)(p + i));
        __m128i eq = _mm_cmpeq_epi8(chunk, target);
        int mask = _mm_movemask_epi8(eq);
        if (mask) return p + i + __builtin_ctz((unsigned)mask);
    }
    for (; i < n; i++) if (p[i] == c) return p + i;
    return NULL;
}
#elif defined(__ARM_NEON) || defined(__ARM_NEON__) || defined(__aarch64__)
#include <arm_neon.h>
/* Same 64-byte-chunk shape as the SSE2 path above, using vmaxvq_u8 (a single
 * horizontal-max-across-lanes instruction) as the cheap "any lane matched"
 * test in place of movemask: a plain 16-bytes-at-a-time loop that always
 * paid two vgetq_lane_u64 + ctzll extractions per chunk (even on a miss)
 * measured ~45% SLOWER than libc memchr on Apple Silicon; this reduction
 * shape only pays the precise per-lane extraction once a chunk is known to
 * contain a hit. */
static const char *march_simd_memchr(const char *p, char c, size_t n) {
    const uint8x16_t target = vdupq_n_u8((uint8_t)c);
    size_t i = 0;
    for (; i + 64 <= n; i += 64) {
        uint8x16_t c0 = vld1q_u8((const uint8_t *)(p + i));
        uint8x16_t c1 = vld1q_u8((const uint8_t *)(p + i + 16));
        uint8x16_t c2 = vld1q_u8((const uint8_t *)(p + i + 32));
        uint8x16_t c3 = vld1q_u8((const uint8_t *)(p + i + 48));
        uint8x16_t e0 = vceqq_u8(c0, target);
        uint8x16_t e1 = vceqq_u8(c1, target);
        uint8x16_t e2 = vceqq_u8(c2, target);
        uint8x16_t e3 = vceqq_u8(c3, target);
        uint8x16_t any = vorrq_u8(vorrq_u8(e0, e1), vorrq_u8(e2, e3));
        if (vmaxvq_u8(any)) {
            uint8x16_t hit_eq; size_t base;
            if (vmaxvq_u8(e0))      { hit_eq = e0; base = i; }
            else if (vmaxvq_u8(e1)) { hit_eq = e1; base = i + 16; }
            else if (vmaxvq_u8(e2)) { hit_eq = e2; base = i + 32; }
            else                    { hit_eq = e3; base = i + 48; }
            uint64_t lo = vgetq_lane_u64(vreinterpretq_u64_u8(hit_eq), 0);
            if (lo) return p + base + (__builtin_ctzll(lo) >> 3);
            uint64_t hi = vgetq_lane_u64(vreinterpretq_u64_u8(hit_eq), 1);
            return p + base + 8 + (__builtin_ctzll(hi) >> 3);
        }
    }
    for (; i + 16 <= n; i += 16) {
        uint8x16_t chunk = vld1q_u8((const uint8_t *)(p + i));
        uint8x16_t eq = vceqq_u8(chunk, target);
        uint64_t lo = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 0);
        if (lo) return p + i + (__builtin_ctzll(lo) >> 3);
        uint64_t hi = vgetq_lane_u64(vreinterpretq_u64_u8(eq), 1);
        if (hi) return p + i + 8 + (__builtin_ctzll(hi) >> 3);
    }
    for (; i < n; i++) if (p[i] == c) return p + i;
    return NULL;
}
#else
static const char *march_simd_memchr(const char *p, char c, size_t n) {
    return (const char *)memchr(p, c, n);
}
#endif

/* Substring search shared by every string search site in this file.
 *
 * Two stages: march_simd_memchr finds candidate first bytes with a
 * hand-written SIMD scan (see above), memcmp confirms.  The previous
 * implementation called memcmp at every byte offset, which measured at
 * roughly 0.5 GB/s; delegating the first-byte scan to libc memchr (itself
 * usually SIMD internally, but not something this codebase writes or
 * controls) was the intermediate step before this hand-written kernel.
 *
 * march_string is LENGTH-COUNTED and may contain NUL bytes, so nothing here may
 * use strstr/strchr or treat NUL as a terminator.
 *
 * On a failed candidate the scan resumes at hit + 1, NOT hit + nlen: needles
 * can overlap, and skipping the whole needle would miss the match in
 * ("aaaa", "aa") starting at index 1.  A match that straddles a 16-byte SIMD
 * window boundary is still found correctly: march_simd_memchr only locates
 * the needle's FIRST byte (a single-byte compare, so window boundaries never
 * split what it is looking for), and the subsequent memcmp of the full
 * needle is an ordinary linear scan with no window structure of its own.
 *
 * Returns a pointer into [hay], or NULL when there is no match. */
static const char *march_memmem(const char *hay, int64_t haylen,
                                const char *needle, int64_t nlen) {
    if (nlen == 0) return hay;
    if (nlen > haylen) return NULL;
    const char first = needle[0];
    const char *p = hay;
    int64_t remaining = haylen;
    while (remaining >= nlen) {
        /* Only the first (remaining - nlen + 1) bytes can start a match; a hit
         * beyond that could not be followed by a full needle. */
        const char *hit =
            march_simd_memchr(p, first, (size_t)(remaining - nlen + 1));
        if (!hit) return NULL;
        if (memcmp(hit, needle, (size_t)nlen) == 0) return hit;
        remaining -= (hit - p) + 1;
        p = hit + 1;
    }
    return NULL;
}

int64_t march_string_contains(void *s, void *sub) {
    march_string *ss = (march_string *)s;
    march_string *su = (march_string *)sub;
    if (su->len == 0) return 1;
    if (ss->len < su->len) return 0;
    return march_memmem(ss->data, ss->len, su->data, su->len) != NULL;
}

int64_t march_string_starts_with(void *s, void *prefix) {
    march_string *ss = (march_string *)s;
    march_string *sp = (march_string *)prefix;
    if (ss->len < sp->len) return 0;
    return memcmp(ss->data, sp->data, (size_t)sp->len) == 0 ? 1 : 0;
}

int64_t march_string_ends_with(void *s, void *suffix) {
    march_string *ss = (march_string *)s;
    march_string *su = (march_string *)suffix;
    if (ss->len < su->len) return 0;
    return memcmp(ss->data + ss->len - su->len, su->data, (size_t)su->len) == 0 ? 1 : 0;
}

void *march_string_slice(void *s, int64_t start, int64_t len) {
    march_string *ss = (march_string *)s;
    int64_t slen = ss->len;
    if (start < 0) start = 0;
    if (start > slen) start = slen;
    if (len < 0) len = 0;
    if (start + len > slen) len = slen - start;
    return march_string_lit(ss->data + start, len);
}

/* Char builtins */
void *march_char_from_int(int64_t n) {
    char c = (char)(n & 0xFF);
    return march_string_lit(&c, 1);
}

int64_t march_char_to_int(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    return (int64_t)(unsigned char)sc->data[0];
}

int64_t march_char_is_digit(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return (ch >= '0' && ch <= '9') ? 1 : 0;
}

int64_t march_char_is_alphanumeric(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return ((ch >= '0' && ch <= '9') ||
            (ch >= 'a' && ch <= 'z') ||
            (ch >= 'A' && ch <= 'Z')) ? 1 : 0;
}

/* ASCII-only, first byte, like the siblings above.  The interpreter's
 * versions (eval_builtins.ml) test the same ASCII ranges and use
 * Char.uppercase_ascii / lowercase_ascii, so any other byte (a UTF-8 lead
 * byte included) answers false / is returned unchanged on both backends. */
int64_t march_char_is_alpha(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) ? 1 : 0;
}

int64_t march_char_is_uppercase(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return (ch >= 'A' && ch <= 'Z') ? 1 : 0;
}

int64_t march_char_is_lowercase(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return (ch >= 'a' && ch <= 'z') ? 1 : 0;
}

/* Return a FRESH one-byte string; the argument is only read (borrowed). */
void *march_char_to_uppercase(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return march_string_lit("", 0);
    char ch = sc->data[0];
    if (ch >= 'a' && ch <= 'z') ch = (char)(ch - 'a' + 'A');
    return march_string_lit(&ch, 1);
}

void *march_char_to_lowercase(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return march_string_lit("", 0);
    char ch = sc->data[0];
    if (ch >= 'A' && ch <= 'Z') ch = (char)(ch - 'A' + 'a');
    return march_string_lit(&ch, 1);
}

int64_t march_char_is_whitespace(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return (ch == ' ' || ch == '\t' || ch == '\n' ||
            ch == '\r' || ch == '\f' || ch == '\v') ? 1 : 0;
}

/* Float/Int conversion */
int64_t march_float_to_int(double f) {
    return march_float_int_checked(trunc(f), "float_to_int");
}

/* Returns List(String). */
void *march_string_chars(void *s) {
    march_string *ss = (march_string *)s;
    void *list = make_nil();
    for (int64_t i = ss->len - 1; i >= 0; i--) {
        void *ch = march_string_lit(ss->data + i, 1);
        list = make_cons(ch, list);
    }
    return list;
}

/* Returns List(Int).  UTF-8 per RFC 3629, the same decoder as the
 * interpreter's `string_to_codepoints` and stdlib String.to_codepoints: a
 * lead byte must be followed by enough continuation bytes (10xxxxxx), and
 * overlong forms, surrogates and values above 0x10FFFF are invalid.  A byte
 * that does not start a valid sequence gives its own value (0x80..0xFF) and
 * advances one byte, so a truncated sequence such as F0 9F 98 comes back as
 * [240, 159, 152]. */
static int cp_cont(const unsigned char *d, int64_t len, int64_t k) {
    return k < len && (d[k] & 0xC0) == 0x80;
}

void *march_string_to_codepoints(void *s) {
    march_string *ss = (march_string *)s;
    const unsigned char *d = (const unsigned char *)ss->data;
    int64_t len = ss->len;
    /* Collect forward into a temporary array, then cons up in reverse — the
     * list has to come out in source order and Cons builds back-to-front. */
    int64_t cap = len > 0 ? len : 1, n = 0;
    int64_t *cps = (int64_t *)malloc(sizeof(int64_t) * (size_t)cap);
    for (int64_t i = 0; i < len; ) {
        int64_t b = d[i], cp = -1, w = 1;
        if (b < 0x80) { cp = b; }
        else if (b >= 0xC2 && b <= 0xDF && cp_cont(d, len, i + 1)) {
            cp = ((b & 0x1F) << 6) | (d[i+1] & 0x3F); w = 2;
        } else if (b >= 0xE0 && b <= 0xEF && cp_cont(d, len, i + 1) && cp_cont(d, len, i + 2)) {
            cp = ((b & 0x0F) << 12) | ((int64_t)(d[i+1] & 0x3F) << 6) | (d[i+2] & 0x3F); w = 3;
            if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) cp = -1;
        } else if (b >= 0xF0 && b <= 0xF4 && cp_cont(d, len, i + 1) && cp_cont(d, len, i + 2)
                   && cp_cont(d, len, i + 3)) {
            cp = ((b & 0x07) << 18) | ((int64_t)(d[i+1] & 0x3F) << 12)
               | ((int64_t)(d[i+2] & 0x3F) << 6) | (d[i+3] & 0x3F); w = 4;
            if (cp < 0x10000 || cp > 0x10FFFF) cp = -1;
        }
        if (cp < 0) { cps[n++] = b; i += 1; }
        else        { cps[n++] = cp; i += w; }
    }
    void *list = make_nil();
    for (int64_t i = n - 1; i >= 0; i--)
        list = make_cons(make_some_i64(cps[i]), list);
    free(cps);
    return list;
}

/* Returns Option(String) in the NICHE encoding (None = 0, Some(p) = p), which
 * is what a heap-pointer payload gets — same as march_process_env.
 * None for an out-of-range codepoint or a UTF-16 surrogate half. */
void *march_string_from_codepoint(int64_t cp) {
    if (cp < 0 || cp > 0x10FFFF) return make_none();
    if (cp >= 0xD800 && cp <= 0xDFFF) return make_none();
    char buf[4];
    int64_t n;
    if (cp <= 0x7F) {
        buf[0] = (char)cp; n = 1;
    } else if (cp <= 0x7FF) {
        buf[0] = (char)(0xC0 | (cp >> 6));
        buf[1] = (char)(0x80 | (cp & 0x3F)); n = 2;
    } else if (cp <= 0xFFFF) {
        buf[0] = (char)(0xE0 | (cp >> 12));
        buf[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        buf[2] = (char)(0x80 | (cp & 0x3F)); n = 3;
    } else {
        buf[0] = (char)(0xF0 | (cp >> 18));
        buf[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
        buf[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
        buf[3] = (char)(0x80 | (cp & 0x3F)); n = 4;
    }
    return make_some_ptr(march_string_lit(buf, n));
}

/* Length of the UTF-8 piece at d[0..n): a lead byte (C2-DF, E0-EF, F0-F4)
 * followed by its continuation bytes (80-BF) is one code point; anything
 * else (a stray continuation byte, C0/C1/F5-FF, a truncated sequence) is a
 * one-byte piece of its own.  `string_split(s, "")` splits by it; the
 * interpreter (eval_builtins.ml, utf8_piece_len) and the March-level
 * `String.fold_split_ranges` use the same rule. */
static int64_t march_utf8_piece_len(const unsigned char *d, int64_t n) {
    unsigned char b = d[0];
    int64_t want = b < 0x80 ? 1
                 : (b >= 0xC2 && b <= 0xDF) ? 2
                 : (b >= 0xE0 && b <= 0xEF) ? 3
                 : (b >= 0xF0 && b <= 0xF4) ? 4 : 1;
    if (want > n) return 1;
    for (int64_t k = 1; k < want; k++)
        if ((d[k] & 0xC0) != 0x80) return 1;
    return want;
}

void *march_string_split(void *s, void *sep) {
    march_string *ss = (march_string *)s;
    march_string *sp = (march_string *)sep;
    if (sp->len == 0) {
        /* One string per UTF-8 code point (an invalid byte is its own
         * piece), so a multi-byte character is never cut into invalid
         * one-byte strings.  Forward walk into an array, then cons up. */
        const unsigned char *d = (const unsigned char *)ss->data;
        int64_t cap = ss->len > 0 ? ss->len : 1, count = 0, i = 0;
        void **parts = malloc(sizeof(void *) * (size_t)cap);
        while (i < ss->len) {
            int64_t k = march_utf8_piece_len(d + i, ss->len - i);
            parts[count++] = march_string_lit(ss->data + i, k);
            i += k;
        }
        void *list = make_nil();
        for (int64_t j = count - 1; j >= 0; j--) list = make_cons(parts[j], list);
        free(parts);
        return list;
    }
    /* Collect parts in forward order using a temporary array. */
    int64_t cap = 16;
    int64_t count = 0;
    void **parts = malloc(sizeof(void *) * (size_t)cap);
    int64_t start = 0;
    /* memmem walk rather than a memcmp at every offset.  Separators are found
     * by the SIMD-optimised memchr fast path; the emitted parts and the
     * empty-field behaviour for adjacent separators are unchanged. */
    while (start <= ss->len - sp->len) {
        const char *hit = march_memmem(ss->data + start, ss->len - start,
                                       sp->data, sp->len);
        if (!hit) break;
        int64_t i = hit - ss->data;
        if (count >= cap) { cap *= 2; parts = realloc(parts, sizeof(void *) * (size_t)cap); }
        parts[count++] = march_string_lit(ss->data + start, i - start);
        start = i + sp->len;
    }
    if (count >= cap) { cap *= 2; parts = realloc(parts, sizeof(void *) * (size_t)cap); }
    parts[count++] = march_string_lit(ss->data + start, ss->len - start);
    /* Build list from back to front. */
    void *list = make_nil();
    for (int64_t i = count - 1; i >= 0; i--) {
        list = make_cons(parts[i], list);
    }
    free(parts);
    return list;
}

/* Returns Option(Tuple(String, String)). */
void *march_string_split_first(void *s, void *sep) {
    march_string *ss = (march_string *)s;
    march_string *sp = (march_string *)sep;
    if (sp->len == 0) return make_none();
    for (int64_t i = 0; i + sp->len <= ss->len; i++) {
        if (memcmp(ss->data + i, sp->data, (size_t)sp->len) == 0) {
            void *head = march_string_lit(ss->data, i);
            void *tail = march_string_lit(ss->data + i + sp->len, ss->len - i - sp->len);
            void *tup = make_tuple2(head, tail);
            return make_some_ptr(tup);
        }
    }
    return make_none();
}

/* Join a List of strings (single-char or multi-char) into one string. */
void *march_string_from_chars(void *lst) {
    /* First pass: compute total length. */
    int64_t total = 0;
    void *cur = lst;
    while (1) {
        int32_t tag = *(int32_t *)((char *)cur + 8);
        if (tag == 0) break; /* Nil */
        march_string *ch = *(march_string **)((char *)cur + 16);
        total += ch->len;
        cur = *(void **)((char *)cur + 24);
    }
    march_string *r = march_string_alloc(total);
    int64_t off = 0;
    cur = lst;
    while (1) {
        int32_t tag = *(int32_t *)((char *)cur + 8);
        if (tag == 0) break; /* Nil */
        march_string *ch = *(march_string **)((char *)cur + 16);
        march_str_copy(r->data + off, ch->data, (size_t)ch->len);
        off += ch->len;
        cur = *(void **)((char *)cur + 24);
    }
    r->data[total] = '\0';
    return r;
}

/* Replace first occurrence. */
void *march_string_replace(void *s, void *old, void *new_) {
    march_string *ss = (march_string *)s;
    march_string *so = (march_string *)old;
    march_string *sn = (march_string *)new_;
    if (so->len == 0) {
        /* Return a copy. */
        return march_string_lit(ss->data, ss->len);
    }
    const char *hit = march_memmem(ss->data, ss->len, so->data, so->len);
    if (hit) {
        int64_t i = hit - ss->data;
        int64_t newlen = ss->len - so->len + sn->len;
        march_string *r = march_string_alloc(newlen);
        march_str_copy(r->data, ss->data, (size_t)i);
        march_str_copy(r->data + i, sn->data, (size_t)sn->len);
        march_str_copy(r->data + i + sn->len, ss->data + i + so->len, (size_t)(ss->len - i - so->len));
        r->data[newlen] = '\0';
        return r;
    }
    return march_string_lit(ss->data, ss->len);
}

/* Replace all occurrences. */
void *march_string_replace_all(void *s, void *old, void *new_) {
    march_string *ss = (march_string *)s;
    march_string *so = (march_string *)old;
    march_string *sn = (march_string *)new_;
    if (so->len == 0) {
        return march_string_lit(ss->data, ss->len);
    }
    /* Build result in a growable buffer. */
    int64_t cap = ss->len + 64;
    char *buf = malloc((size_t)cap);
    int64_t out = 0;
    int64_t i = 0;
    /* Jump between matches and bulk-copy the span in front of each, rather than
     * testing and copying one byte at a time.  The old loop paid a memcmp per
     * input byte in the common no-match case AND copied the literal text a byte
     * at a time; this pays one memchr-driven search per match and one memcpy
     * per span. */
    while (i <= ss->len - so->len) {
        const char *hit = march_memmem(ss->data + i, ss->len - i, so->data, so->len);
        if (!hit) break;
        int64_t at   = hit - ss->data;
        int64_t span = at - i;                 /* literal bytes before the match */
        while (out + span + sn->len + 1 >= cap) { cap *= 2; buf = realloc(buf, (size_t)cap); }
        march_str_copy(buf + out, ss->data + i, (size_t)span);
        out += span;
        march_str_copy(buf + out, sn->data, (size_t)sn->len);
        out += sn->len;
        i = at + so->len;
    }
    /* Copy the remaining tail in one go. */
    {
        int64_t rest = ss->len - i;
        while (out + rest + 1 >= cap) { cap *= 2; buf = realloc(buf, (size_t)cap); }
        march_str_copy(buf + out, ss->data + i, (size_t)rest);
        out += rest;
    }
    void *result = march_string_lit(buf, out);
    free(buf);
    return result;
}

/* ASCII-only case mapping, deliberately NOT ctype.h's tolower/toupper.
 *
 * Two reasons, one correctness and one speed:
 *
 * 1. ctype.h is LOCALE-SENSITIVE, and March strings are UTF-8. Under a
 *    single-byte locale, tolower rewrites bytes >= 0x80 — measured on macOS,
 *    en_US.ISO8859-1 maps 0xC3 to 0xE3, and 0xC3 is the lead byte of every
 *    2-byte UTF-8 sequence. That silently corrupts the encoding. March never
 *    calls setlocale, but any linked library or embedding application can, and
 *    then these functions change behaviour underneath it. Depending on global
 *    process state for string semantics is not a defensible contract.
 *
 * 2. The unsigned-wrap comparison is branch-free and lets the compiler
 *    vectorize the surrounding loop, where a call to tolower cannot be.
 *
 * Scope is unchanged: ASCII only. Non-ASCII bytes pass through untouched,
 * which is what the previous implementation effectively did in the "C" locale
 * and what the stdlib docs describe. Full Unicode case mapping is a different
 * feature (it is not byte-wise — it changes string length). */
static inline char march_ascii_lower(char c) {
    unsigned char u = (unsigned char)c;
    return (char)((unsigned char)(u - 'A') < 26u ? (unsigned char)(u + 32) : u);
}
static inline char march_ascii_upper(char c) {
    unsigned char u = (unsigned char)c;
    return (char)((unsigned char)(u - 'a') < 26u ? (unsigned char)(u - 32) : u);
}

void *march_string_to_lowercase(void *s) {
    march_string *ss = (march_string *)s;
    march_string *r = march_string_alloc(ss->len);
    for (int64_t i = 0; i < ss->len; i++) {
        r->data[i] = march_ascii_lower(ss->data[i]);
    }
    r->data[ss->len] = '\0';
    str_stats_copied(ss->len);
    return r;
}

void *march_string_to_uppercase(void *s) {
    march_string *ss = (march_string *)s;
    march_string *r = march_string_alloc(ss->len);
    for (int64_t i = 0; i < ss->len; i++) {
        r->data[i] = march_ascii_upper(ss->data[i]);
    }
    r->data[ss->len] = '\0';
    str_stats_copied(ss->len);
    return r;
}

static int is_ws(char c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r';
}

void *march_string_trim(void *s) {
    march_string *ss = (march_string *)s;
    int64_t start = 0, end = ss->len;
    while (start < end && is_ws(ss->data[start])) start++;
    while (end > start && is_ws(ss->data[end - 1])) end--;
    return march_string_lit(ss->data + start, end - start);
}

void *march_string_trim_start(void *s) {
    march_string *ss = (march_string *)s;
    int64_t start = 0;
    while (start < ss->len && is_ws(ss->data[start])) start++;
    return march_string_lit(ss->data + start, ss->len - start);
}

void *march_string_trim_end(void *s) {
    march_string *ss = (march_string *)s;
    int64_t end = ss->len;
    while (end > 0 && is_ws(ss->data[end - 1])) end--;
    return march_string_lit(ss->data, end);
}

void *march_string_repeat(void *s, int64_t n) {
    march_string *ss = (march_string *)s;
    /* An empty string repeats to "" at once: looping n times over nothing
     * hung for a huge n. */
    if (n <= 0 || ss->len == 0) return march_string_lit("", 0);
    int64_t total;
    /* Bug fix: ss->len * n silently overflows when both values are large,
     * producing a tiny allocation that the memcpy loop then overflows.
     * Example: len=500_000_000, n=5 wraps to a negative total.
     * A total over repeat_max_bytes (2^57 - 9, OCaml's
     * Sys.max_string_length on a 64-bit host) is refused with the same
     * message as the interpreter's string_repeat; a smaller total that
     * cannot be allocated is "out of memory" in both (march_string_alloc). */
    const int64_t repeat_max_bytes = ((int64_t)1 << 57) - 9;
    if (__builtin_mul_overflow(ss->len, n, &total) || total > repeat_max_bytes) {
        fputs("march: runtime error: string too large (repeat overflow)\n", stderr); exit(1);
    }
    march_string *r = march_string_alloc(total);
    for (int64_t i = 0; i < n; i++) {
        march_str_copy(r->data + i * ss->len, ss->data, (size_t)ss->len);
    }
    r->data[total] = '\0';
    return r;
}

void *march_string_reverse(void *s) {
    march_string *ss = (march_string *)s;
    march_string *r = march_string_alloc(ss->len);
    for (int64_t i = 0; i < ss->len; i++) {
        r->data[i] = ss->data[ss->len - 1 - i];
    }
    r->data[ss->len] = '\0';
    str_stats_copied(ss->len);
    return r;
}

/* json_quote_string(s): the JSON string literal for s -- '"', s with the
 * escapes below, '"' -- in one counted allocation.  Json.to_string used to do
 * this in March, two calls per byte (string_byte_at + escape_of) and a
 * concat for the quotes: about 15% of the CPU of a 100-object response.
 *
 * Writes exactly what stdlib Json's escape_of did, and what the interpreter
 * (eval_builtins.ml) and JS (march_runtime.mjs) versions write: \" \\ \n \r
 * \t \b \f, any other byte below 0x20 as \u00XX in lowercase hex, every
 * other byte (0x7f, UTF-8) as is.  json_esc_len[c] is the escape's length,
 * 0 for a byte copied as is. */
static const uint8_t json_esc_len[256] = {
    6,6,6,6,6,6,6,6,2,2,2,6,2,2,6,6, 6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,6,
    0,0,2,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0,0,0,0,0,2,0,0,0,
};

void *march_json_quote_string(void *s) {
    march_string *ss = (march_string *)s;
    const unsigned char *src = (const unsigned char *)ss->data;
    int64_t n = ss->len, extra = 0;
    for (int64_t i = 0; i < n; i++) {
        uint8_t e = json_esc_len[src[i]];
        if (e) extra += e - 1;
    }
    march_string *r = march_string_alloc(n + extra + 2);
    char *out = r->data;
    *out++ = '"';
    if (extra == 0) {
        memcpy(out, src, (size_t)n);
        out += n;
    } else {
        static const char hex[] = "0123456789abcdef";
        int64_t run = 0;   /* start of the bytes not yet copied */
        for (int64_t i = 0; i < n; i++) {
            unsigned char c = src[i];
            if (!json_esc_len[c]) continue;
            memcpy(out, src + run, (size_t)(i - run));
            out += i - run;
            run = i + 1;
            *out++ = '\\';
            switch (c) {
            case '"':  *out++ = '"';  break;
            case '\\': *out++ = '\\'; break;
            case '\n': *out++ = 'n';  break;
            case '\r': *out++ = 'r';  break;
            case '\t': *out++ = 't';  break;
            case '\b': *out++ = 'b';  break;
            case '\f': *out++ = 'f';  break;
            default:
                *out++ = 'u'; *out++ = '0'; *out++ = '0';
                *out++ = hex[c >> 4]; *out++ = hex[c & 15];
                break;
            }
        }
        memcpy(out, src + run, (size_t)(n - run));
        out += n - run;
    }
    *out++ = '"';
    *out = '\0';
    str_stats_copied(n + 2);
    return r;
}

/* ── json_parse_fast: Json.parse's native fast path ──────────────────────────
 *
 * json_parse_fast(s, max_depth) parses the whole of s as one JSON document
 * and returns [value] (a one-element List), or [] for ANY input it does not
 * accept: a syntax error, nesting deeper than max_depth, trailing bytes.
 * stdlib Json.parse_with_max_depth then runs the March parser, which finds
 * the same error and words the message.  So this only has to agree with the
 * March parser on what it ACCEPTS and on the value built, never on errors.
 * The interpreter and the JS backend always return [] (the March parser does
 * all the work there); test_codegen compares the two.
 *
 * What it accepts is exactly the March parser's grammar (stdlib/json.march):
 *   - whitespace is space, tab, LF, CR;
 *   - numbers follow RFC 8259 (no leading zeros, no "+", no "1.", no ".5");
 *   - a string byte below 0x20 must be escaped; escapes are \" \\ \/ \b \f
 *     \n \r \t and \uXXXX, where a high surrogate must be followed by a
 *     \uXXXX low surrogate and a lone low surrogate is refused; other bytes,
 *     including invalid UTF-8, pass through unchanged;
 *   - an object keeps every key in order, duplicates included;
 *   - opening an array or object with max_depth already open is refused.
 *
 * Two passes over the bytes: json_validate allocates nothing and decides;
 * json_build then cannot fail, so no half-built value ever has to be freed
 * (march_decrc does not free a cell's children; compiled code does).  Both
 * are iterative, with an explicit stack: they run on green threads whose
 * stacks are small, and nesting depth is the caller's to choose.
 *
 * Layout written (stdlib/json.march `JsonValue`, tag at +8, field at +16):
 *   0 Null | 1 Bool(i64 0/1) | 2 Number(raw double) | 3 Str(String)
 *   4 Array(List(JsonValue)) | 5 Object(List((String, JsonValue)))
 * the same one march_json_encode_value reads.  THE TAGS MUST MATCH THE
 * CONSTRUCTOR ORDER IN stdlib/json.march. */

static int32_t json_value_type_id(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "Json.JsonValue");
}

static inline void *jp_cell(int32_t tag, int nfields) {
    void *c = march_alloc(16 + 8 * (int64_t)nfields);
    ((march_hdr *)c)->tag = tag;
    ((march_hdr *)c)->pad = json_value_type_id();
    return c;
}

static inline const unsigned char *jp_ws(const unsigned char *p, const unsigned char *e) {
    while (p < e && (*p == ' ' || *p == '\n' || *p == '\r' || *p == '\t')) p++;
    return p;
}

static inline int jp_digit(unsigned char c) { return c >= '0' && c <= '9'; }

static inline int jp_hex(unsigned char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/* The four hex digits at p, or -1. */
static inline int jp_hex4(const unsigned char *p, const unsigned char *e) {
    if (e - p < 4) return -1;
    int a = jp_hex(p[0]), b = jp_hex(p[1]), c = jp_hex(p[2]), d = jp_hex(p[3]);
    if ((a | b | c | d) < 0) return -1;
    return (a << 12) | (b << 8) | (c << 4) | d;
}

/* First byte at or after p that is '"', '\\' or below 0x20 (or e). */
static inline const unsigned char *jp_plain(const unsigned char *p, const unsigned char *e) {
#if defined(__aarch64__) || defined(__ARM_NEON)
    const uint8x16_t k20 = vdupq_n_u8(0x20), kq = vdupq_n_u8('"'), kb = vdupq_n_u8('\\');
    while (e - p >= 16) {
        uint8x16_t v = vld1q_u8(p);
        uint8x16_t m = vorrq_u8(vcltq_u8(v, k20), vorrq_u8(vceqq_u8(v, kq), vceqq_u8(v, kb)));
        if (vmaxvq_u8(m) != 0) break;
        p += 16;
    }
#elif defined(__SSE2__)
    const __m128i k1f = _mm_set1_epi8(0x1f), kq = _mm_set1_epi8('"'), kb = _mm_set1_epi8('\\');
    while (e - p >= 16) {
        __m128i v = _mm_loadu_si128((const __m128i *)p);
        __m128i ctrl = _mm_cmpeq_epi8(_mm_max_epu8(v, k1f), k1f);
        __m128i m = _mm_or_si128(ctrl, _mm_or_si128(_mm_cmpeq_epi8(v, kq), _mm_cmpeq_epi8(v, kb)));
        if (_mm_movemask_epi8(m) != 0) break;
        p += 16;
    }
#endif
    while (p < e && *p != '"' && *p != '\\' && *p >= 0x20) p++;
    return p;
}

/* p is just after the opening quote.  Returns the byte after the closing
 * quote, or NULL if the string is not one the March parser accepts.  *len
 * gets the decoded length in bytes. */
static const unsigned char *jp_check_string(const unsigned char *p, const unsigned char *e,
                                            size_t *len) {
    size_t n = 0;
    for (;;) {
        const unsigned char *q = jp_plain(p, e);
        n += (size_t)(q - p);
        p = q;
        if (p >= e || *p < 0x20) return NULL;
        if (*p == '"') { *len = n; return p + 1; }
        /* a backslash */
        if (e - p < 2) return NULL;
        unsigned char c = p[1];
        if (c == '"' || c == '\\' || c == '/' || c == 'b' || c == 'f'
            || c == 'n' || c == 'r' || c == 't') { n += 1; p += 2; continue; }
        if (c != 'u') return NULL;
        int u = jp_hex4(p + 2, e);
        if (u < 0) return NULL;
        if (u >= 0xD800 && u <= 0xDBFF) {
            if (e - p < 8 || p[6] != '\\' || p[7] != 'u') return NULL;
            int lo = jp_hex4(p + 8, e);
            if (lo < 0xDC00 || lo > 0xDFFF) return NULL;
            n += 4; p += 12;
        } else if (u >= 0xDC00 && u <= 0xDFFF) {
            return NULL;
        } else {
            n += u < 0x80 ? 1 : u < 0x800 ? 2 : 3;
            p += 6;
        }
    }
}

/* p is at '-' or a digit.  Returns the byte after the number, or NULL. */
static const unsigned char *jp_check_number(const unsigned char *p, const unsigned char *e) {
    if (*p == '-') p++;
    if (p >= e) return NULL;
    if (*p == '0') {
        p++;
        if (p < e && jp_digit(*p)) return NULL;
    } else if (jp_digit(*p)) {
        while (p < e && jp_digit(*p)) p++;
    } else return NULL;
    if (p < e && *p == '.') {
        const unsigned char *d = ++p;
        while (p < e && jp_digit(*p)) p++;
        if (p == d) return NULL;
    }
    if (p < e && (*p == 'e' || *p == 'E')) {
        p++;
        if (p < e && (*p == '+' || *p == '-')) p++;
        const unsigned char *d = p;
        while (p < e && jp_digit(*p)) p++;
        if (p == d) return NULL;
    }
    return p;
}

static inline int jp_lit(const unsigned char *p, const unsigned char *e, const char *lit, size_t n) {
    return (size_t)(e - p) >= n && memcmp(p, lit, n) == 0;
}

/* A growable stack of bytes ('[' / '{') with a small inline start. */
typedef struct { unsigned char *p; size_t n, cap; unsigned char local[64]; } jp_kinds;

static inline void jp_kinds_push(jp_kinds *k, unsigned char c) {
    if (k->n == k->cap) {
        size_t cap = k->cap * 2;
        unsigned char *np = k->p == k->local ? malloc(cap) : realloc(k->p, cap);
        if (!np) { fputs("march: out of memory (json parse)\n", stderr); exit(1); }
        if (k->p == k->local) memcpy(np, k->local, k->n);
        k->p = np; k->cap = cap;
    }
    k->p[k->n++] = c;
}

/* The decoded length of every string (keys included), in document order:
 * json_validate writes it, json_build reads it, so a string is checked once. */
typedef struct { size_t *p; size_t n, cap, at; size_t local[64]; } jp_lens;

static inline void jp_lens_push(jp_lens *l, size_t len) {
    if (l->n == l->cap) {
        size_t cap = l->cap * 2;
        size_t *np = l->p == l->local ? malloc(cap * sizeof *np) : realloc(l->p, cap * sizeof *np);
        if (!np) { fputs("march: out of memory (json parse)\n", stderr); exit(1); }
        if (l->p == l->local) memcpy(np, l->local, l->n * sizeof *np);
        l->p = np; l->cap = cap;
    }
    l->p[l->n++] = len;
}

/* Does s[0..n) hold exactly one JSON value the March parser accepts, with
 * at most max_depth arrays and objects open at once?  Records each string's
 * decoded length in *lens. */
static int json_validate(const unsigned char *s, size_t n, int64_t max_depth, jp_lens *lens) {
    const unsigned char *p = s, *e = s + n;
    jp_kinds k;
    k.p = k.local; k.n = 0; k.cap = sizeof k.local;
    int ok = 0;
    size_t len;
    p = jp_ws(p, e);
value:
    if (p >= e) goto done;
    switch (*p) {
    case 'n': if (!jp_lit(p, e, "null", 4)) goto done; p += 4; break;
    case 't': if (!jp_lit(p, e, "true", 4)) goto done; p += 4; break;
    case 'f': if (!jp_lit(p, e, "false", 5)) goto done; p += 5; break;
    case '"':
        if (!(p = jp_check_string(p + 1, e, &len))) goto done;
        jp_lens_push(lens, len);
        break;
    case '[':
        if ((int64_t)k.n >= max_depth) goto done;
        jp_kinds_push(&k, '[');
        p = jp_ws(p + 1, e);
        if (p < e && *p == ']') { p++; k.n--; break; }
        goto value;
    case '{':
        if ((int64_t)k.n >= max_depth) goto done;
        jp_kinds_push(&k, '{');
        p = jp_ws(p + 1, e);
        if (p < e && *p == '}') { p++; k.n--; break; }
        goto key;
    default:
        if (*p == '-' || jp_digit(*p)) {
            if (!(p = jp_check_number(p, e))) goto done;
            break;
        }
        goto done;
    }
after:
    p = jp_ws(p, e);
    if (k.n == 0) { ok = p == e; goto done; }
    if (p >= e) goto done;
    if (*p == ',') {
        p = jp_ws(p + 1, e);
        if (k.p[k.n - 1] == '[') goto value;
        goto key;
    }
    if (*p == (k.p[k.n - 1] == '[' ? ']' : '}')) { p++; k.n--; goto after; }
    goto done;
key:
    if (p >= e || *p != '"') goto done;
    if (!(p = jp_check_string(p + 1, e, &len))) goto done;
    jp_lens_push(lens, len);
    p = jp_ws(p, e);
    if (p >= e || *p != ':') goto done;
    p = jp_ws(p + 1, e);
    goto value;
done:
    if (k.p != k.local) free(k.p);
    return ok;
}

/* A string json_validate accepted: p is after the opening quote, len its
 * decoded length.  Returns the String; *end gets the byte after the quote. */
static void *jp_build_string(const unsigned char *p, const unsigned char *e, size_t len,
                             const unsigned char **end) {
    march_string *r = (march_string *)march_string_alloc((int64_t)len);
    unsigned char *o = (unsigned char *)r->data;
    for (;;) {
        const unsigned char *q = jp_plain(p, e);
        memcpy(o, p, (size_t)(q - p));
        o += q - p;
        p = q;
        if (*p == '"') break;
        unsigned char c = p[1];
        if (c != 'u') {
            switch (c) {
            case 'b': *o++ = '\b'; break;
            case 'f': *o++ = '\f'; break;
            case 'n': *o++ = '\n'; break;
            case 'r': *o++ = '\r'; break;
            case 't': *o++ = '\t'; break;
            default:  *o++ = c;    break;   /* " \ / */
            }
            p += 2;
            continue;
        }
        unsigned cp = (unsigned)jp_hex4(p + 2, e);
        p += 6;
        if (cp >= 0xD800 && cp <= 0xDBFF) {
            unsigned lo = (unsigned)jp_hex4(p + 2, e);
            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
            p += 6;
        }
        if (cp < 0x80) *o++ = (unsigned char)cp;
        else if (cp < 0x800) {
            *o++ = (unsigned char)(0xC0 | (cp >> 6));
            *o++ = (unsigned char)(0x80 | (cp & 0x3F));
        } else if (cp < 0x10000) {
            *o++ = (unsigned char)(0xE0 | (cp >> 12));
            *o++ = (unsigned char)(0x80 | ((cp >> 6) & 0x3F));
            *o++ = (unsigned char)(0x80 | (cp & 0x3F));
        } else {
            *o++ = (unsigned char)(0xF0 | (cp >> 18));
            *o++ = (unsigned char)(0x80 | ((cp >> 12) & 0x3F));
            *o++ = (unsigned char)(0x80 | ((cp >> 6) & 0x3F));
            *o++ = (unsigned char)(0x80 | (cp & 0x3F));
        }
    }
    *o = '\0';
    str_stats_copied((int64_t)len);
    *end = p + 1;
    return r;
}

static const double jp_pow10[23] = {
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22 };

/* The double for the validated number at p (*end gets the byte after it):
 * what strtod gives, as Json's string_to_float does.  A number of at most 15 significant digits
 * with a decimal exponent within +-22 is exact as m * 10^k or m / 10^k
 * (both operands exact doubles, one correctly rounded operation); anything
 * else goes to strtod. */
static double jp_number(const unsigned char *p, const unsigned char *e,
                        const unsigned char **end) {
    const unsigned char *s = p;
    int neg = 0;
    if (*p == '-') { neg = 1; p++; }
    uint64_t m = 0;
    int sig = 0, exp10 = 0;
    for (; p < e && jp_digit(*p); p++) {
        if (m == 0 && *p == '0') continue;
        if (sig < 19) { m = m * 10 + (uint64_t)(*p - '0'); sig++; } else { sig++; exp10++; }
    }
    if (p < e && *p == '.') {
        for (p++; p < e && jp_digit(*p); p++) {
            if (m == 0 && *p == '0') { exp10--; continue; }
            if (sig < 19) { m = m * 10 + (uint64_t)(*p - '0'); sig++; exp10--; } else sig++;
        }
    }
    if (p < e && (*p == 'e' || *p == 'E')) {
        p++;
        int eneg = 0;
        if (*p == '+' || *p == '-') { eneg = *p == '-'; p++; }
        int64_t ex = 0;
        for (; p < e && jp_digit(*p); p++) { if (ex < 100000) ex = ex * 10 + (*p - '0'); }
        exp10 += (int)(eneg ? -ex : ex);
    }
    const unsigned char *q = p;
    *end = q;
    if (m == 0) return neg ? -0.0 : 0.0;
    if (sig <= 15 && exp10 >= -22 && exp10 <= 22) {
        double d = (double)m;
        d = exp10 < 0 ? d / jp_pow10[-exp10] : d * jp_pow10[exp10];
        return neg ? -d : d;
    }
    char tmp[64];
    size_t n = (size_t)(q - s);
    char *buf = n < sizeof tmp ? tmp : (char *)malloc(n + 1);
    if (!buf) { fputs("march: out of memory (json parse)\n", stderr); exit(1); }
    memcpy(buf, s, n);
    buf[n] = '\0';
    double d = strtod(buf, NULL);
    if (buf != tmp) free(buf);
    return d;
}

typedef struct { void *head, *last, *key; int is_obj; } jp_frame;

static inline void jp_set_tail(void *cons, void *tail) {
    ((void **)((char *)cons + 16))[1] = tail;
}

/* Builds the value json_validate accepted; cannot fail. */
static void *json_build(const unsigned char *s, size_t n, jp_lens *lens) {
    const unsigned char *p = s, *e = s + n;
    jp_frame local[16];
    jp_frame *stk = local;
    size_t sp = 0, cap = 16;
    void *v = NULL;
    p = jp_ws(p, e);
    for (;;) {
        /* Parse one value at p into v, or open a container. */
        switch (*p) {
        case 'n': v = jp_cell(0, 0); p += 4; break;
        case 't': v = jp_cell(1, 1); *(int64_t *)((char *)v + 16) = 1; p += 4; break;
        case 'f': v = jp_cell(1, 1); *(int64_t *)((char *)v + 16) = 0; p += 5; break;
        case '"': {
            void *str = jp_build_string(p + 1, e, lens->p[lens->at++], &p);
            v = jp_cell(3, 1);
            *(void **)((char *)v + 16) = str;
            break;
        }
        case '[': case '{': {
            int is_obj = *p == '{';
            if (sp == cap) {
                jp_frame *ns = (jp_frame *)malloc(cap * 2 * sizeof *ns);
                if (!ns) { fputs("march: out of memory (json parse)\n", stderr); exit(1); }
                memcpy(ns, stk, sp * sizeof *ns);
                if (stk != local) free(stk);
                stk = ns; cap *= 2;
            }
            stk[sp++] = (jp_frame){ NULL, NULL, NULL, is_obj };
            p = jp_ws(p + 1, e);
            if (*p == (is_obj ? '}' : ']')) { p++; v = NULL; goto close; }
            if (is_obj) goto key;
            continue;
        }
        default: {
            v = jp_cell(2, 1);
            *(double *)((char *)v + 16) = jp_number(p, e, &p);
            break;
        }
        }
    append:
        if (sp == 0) break;
        {
            jp_frame *f = &stk[sp - 1];
            void *elem = v;
            if (f->is_obj) { elem = make_tuple2(f->key, v); f->key = NULL; }
            void *cell = make_cons(elem, NULL);
            if (f->last) jp_set_tail(f->last, cell); else f->head = cell;
            f->last = cell;
            p = jp_ws(p, e);
            if (*p == ',') {
                p = jp_ws(p + 1, e);
                if (f->is_obj) goto key;
                continue;
            }
            p++;   /* ']' or '}' */
        }
    close:
        {
            jp_frame *f = &stk[--sp];
            void *list;
            if (f->last) { jp_set_tail(f->last, make_nil()); list = f->head; }
            else list = make_nil();
            v = jp_cell(f->is_obj ? 5 : 4, 1);
            *(void **)((char *)v + 16) = list;
        }
        goto append;
    key:
        {
            stk[sp - 1].key = jp_build_string(p + 1, e, lens->p[lens->at++], &p);
            p = jp_ws(p, e);
            p = jp_ws(p + 1, e);   /* past ':' */
        }
    }
    if (stk != local) free(stk);
    return v;
}

void *march_json_parse_fast(void *s, int64_t max_depth) {
    march_string *str = (march_string *)s;
    const unsigned char *d = (const unsigned char *)str->data;
    size_t n = (size_t)str->len;
    jp_lens lens;
    lens.p = lens.local; lens.n = 0; lens.at = 0; lens.cap = sizeof lens.local / sizeof lens.local[0];
    void *r;
    if (!json_validate(d, n, max_depth, &lens)) r = make_nil();
    else r = make_cons(json_build(d, n, &lens), make_nil());
    if (lens.p != lens.local) free(lens.p);
    return r;
}

/* ── Shortest round-trip double formatting (JSON numbers) ────────────────────
 *
 * march_format_double_js(buf, v) writes the text JavaScript's
 * Number.prototype.toString (and so JSON.stringify) writes for a finite v:
 * the SHORTEST decimal that reads back as exactly v, closest to v when
 * several are that short, laid out by the ECMAScript rules (digits up to
 * 1e21, "0.000001" down to 1e-6, "1e-7" / "1.5e+21" beyond).
 *
 * The digits come from Schubfach (R. Giulietti, "The Schubfach way to render
 * doubles", 2020; the algorithm behind Java 19's Double.toString): one
 * 128-bit multiply by a precomputed power of ten for each of the value and
 * the two ends of its rounding interval, then a choice between at most four
 * candidates.  schubfach_g[k - K_MIN] = floor(10^-k / 2^r) + 1 scaled into
 * [2^125, 2^126), split into 63-bit halves; it was generated with exact
 * rational arithmetic by scripts/gen_schubfach_table.py. */

#include "march_schubfach_table.h"

static inline int64_t sf_flog10pow2(int64_t q) { return (q * 661971961083LL) >> 41; }
static inline int64_t sf_flog10threequarterspow2(int64_t q) {
    return (q * 661971961083LL - 274743187321LL) >> 41;
}
static inline int64_t sf_flog2pow10(int64_t e) { return (e * 913124641741LL) >> 38; }

static inline uint64_t sf_rop(uint64_t g1, uint64_t g0, uint64_t cp) {
    const uint64_t MASK63 = 0x7fffffffffffffffULL;
    uint64_t x1 = (uint64_t)(((unsigned __int128)g0 * cp) >> 64);
    unsigned __int128 y = (unsigned __int128)g1 * cp;
    uint64_t y0 = (uint64_t)y, y1 = (uint64_t)(y >> 64);
    uint64_t z = (y0 >> 1) + x1;
    uint64_t vbp = y1 + (z >> 63);
    return vbp | (((z & MASK63) + MASK63) >> 63);
}

/* v = c * 2^q (c > 0).  Writes the decimal f * 10^e, f with no trailing
 * zeros. */
static void sf_to_decimal(int64_t q, uint64_t c, int dk, uint64_t *f_out, int *e_out) {
    const uint64_t C_MIN = 1ULL << 52;
    const int64_t Q_MIN = -1074;
    uint64_t out = c & 1;
    uint64_t cb = c << 2, cbr = cb + 2, cbl;
    int64_t k;
    if (c != C_MIN || q == Q_MIN) { cbl = cb - 2; k = sf_flog10pow2(q); }
    else                          { cbl = cb - 1; k = sf_flog10threequarterspow2(q); }
    int64_t h = q + sf_flog2pow10(-k) + 2;
    const uint64_t *g = schubfach_g[k - SCHUBFACH_K_MIN];
    uint64_t vb  = sf_rop(g[0], g[1], cb  << h);
    uint64_t vbl = sf_rop(g[0], g[1], cbl << h);
    uint64_t vbr = sf_rop(g[0], g[1], cbr << h);
    uint64_t s = vb >> 2, f;
    int e;
    if (s >= 100) {
        uint64_t sp10 = 10 * (s / 10), tp10 = sp10 + 10;
        int upin = vbl + out <= sp10 << 2;
        int wpin = (tp10 << 2) + out <= vbr;
        if (upin != wpin) { f = upin ? sp10 : tp10; e = (int)k; goto done; }
    }
    {
        uint64_t t = s + 1;
        int uin = vbl + out <= s << 2;
        int win = (t << 2) + out <= vbr;
        if (uin != win) { f = uin ? s : t; e = (int)(k + dk); goto done; }
        int64_t cmp = (int64_t)(vb - ((s + t) << 1));
        f = (cmp < 0 || (cmp == 0 && (s & 1) == 0)) ? s : t;
        e = (int)(k + dk);
    }
done:
    while (f >= 10 && f % 10 == 0) { f /= 10; e++; }
    *f_out = f; *e_out = e;
}

/* The shortest decimal of a finite v > 0 as f * 10^e. */
static void sf_shortest(double v, uint64_t *f, int *e) {
    uint64_t bits;
    memcpy(&bits, &v, 8);
    uint64_t t = bits & ((1ULL << 52) - 1);
    int bq = (int)((bits >> 52) & 0x7ff);
    if (bq != 0) {
        int mq = 1075 - bq;              /* -Q_MIN + 1 - bq */
        uint64_t c = (1ULL << 52) | t;
        if (mq > 0 && mq < 53) {         /* an integer below 2^53: exact */
            uint64_t fi = c >> mq;
            if (fi << mq == c) {
                int ee = 0;
                while (fi >= 10 && fi % 10 == 0) { fi /= 10; ee++; }
                *f = fi; *e = ee; return;
            }
        }
        sf_to_decimal(-mq, c, 0, f, e);
    } else {
        /* Subnormal.  Schubfach (as Java uses it) only guarantees the
         * shortest form among forms of two or more digits, and Java scales
         * the tiniest subnormals up to get two (4.9e-324); JavaScript wants
         * the true shortest (5e-324).  Subnormals are rare, so take the
         * plain route: the fewest digits whose correctly rounded form reads
         * back as v.  Their spacing is uniform, so the correctly rounded
         * p-digit form is in the rounding interval whenever any p-digit
         * form is. */
        char tmp[40];
        for (int p = 1; p <= 17; p++) {
            snprintf(tmp, sizeof tmp, "%.*e", p - 1, v);
            if (strtod(tmp, NULL) != v) continue;
            uint64_t fi = 0;
            const char *c = tmp;
            for (; *c && *c != 'e'; c++) if (*c >= '0' && *c <= '9') fi = fi * 10 + (uint64_t)(*c - '0');
            int ee = atoi(c + 1) - (p - 1);
            while (fi >= 10 && fi % 10 == 0) { fi /= 10; ee++; }
            *f = fi; *e = ee; return;
        }
        sf_to_decimal(-1074, t, 0, f, e);   /* unreachable: 17 digits always round-trip */
    }
}

/* ECMAScript Number::toString(v) for finite v.  buf holds 32 bytes (the
 * longest is "-1.2345678901234567e-308", 24). Returns the length. */
static int march_format_double_js(char *buf, double v) {
    char *o = buf;
    if (v == 0) { *o++ = '0'; return 1; }          /* also -0 */
    if (v < 0) { *o++ = '-'; v = -v; }
    uint64_t f; int e;
    sf_shortest(v, &f, &e);
    char d[20];
    int k = 0;
    { char tmp[20]; int m = 0; while (f) { tmp[m++] = (char)('0' + f % 10); f /= 10; }
      while (m) d[k++] = tmp[--m]; }
    int n = e + k;                                  /* v = 0.d1d2..dk * 10^n */
    if (k <= n && n <= 21) {
        memcpy(o, d, (size_t)k); o += k;
        memset(o, '0', (size_t)(n - k)); o += n - k;
    } else if (0 < n && n <= 21) {
        memcpy(o, d, (size_t)n); o += n;
        *o++ = '.';
        memcpy(o, d + n, (size_t)(k - n)); o += k - n;
    } else if (-6 < n && n <= 0) {
        *o++ = '0'; *o++ = '.';
        memset(o, '0', (size_t)(-n)); o += -n;
        memcpy(o, d, (size_t)k); o += k;
    } else {
        int x = n - 1;
        *o++ = d[0];
        if (k > 1) { *o++ = '.'; memcpy(o, d + 1, (size_t)(k - 1)); o += k - 1; }
        *o++ = 'e';
        *o++ = x < 0 ? '-' : '+';
        if (x < 0) x = -x;
        if (x >= 100) { *o++ = (char)('0' + x / 100); x %= 100; *o++ = (char)('0' + x / 10); *o++ = (char)('0' + x % 10); }
        else if (x >= 10) { *o++ = (char)('0' + x / 10); *o++ = (char)('0' + x % 10); }
        else *o++ = (char)('0' + x);
    }
    return (int)(o - buf);
}

/* ── json_encode_value: Json.to_string in one C pass ─────────────────────────
 *
 * Json.to_string used to build a list of string pieces (one quoted string,
 * one "," / ":" literal, one number string per value), reverse it and join it:
 * a few allocations and refcount operations per value plus a second copy of
 * every byte.  This walks the JsonValue once, writing into a per-thread
 * scratch buffer, and makes ONE string of the exact size at the end.
 *
 * Layout it reads (stdlib/json.march `JsonValue`, tag at +8, field at +16):
 *   0 Null | 1 Bool(i64 0/1) | 2 Number(raw double) | 3 Str(String)
 *   4 Array(List(JsonValue)) | 5 Object(List((String, JsonValue)))
 * List: 0 Nil | 1 Cons(head @+16, tail @+24).  Tuple: +16 key, +24 value.
 * Nullary constructors are static heap objects, so every node is a pointer.
 * THE TAGS MUST MATCH THE CONSTRUCTOR ORDER IN stdlib/json.march.
 *
 * Strings are written as march_json_quote_string writes them, numbers as
 * march_json_number_text does (Json.number_string's builtin).
 *
 * The walk is iterative (an explicit stack), not recursive: it runs on green
 * threads whose C stacks are small. */

typedef struct { char *p; size_t len, cap; } jenc_buf;

static _Thread_local jenc_buf jenc_tls;

static inline void jenc_reserve(jenc_buf *b, size_t extra) {
    if (b->len + extra <= b->cap) return;
    size_t cap = b->cap ? b->cap : 4096;
    while (cap < b->len + extra) cap *= 2;
    char *np = (char *)realloc(b->p, cap);
    if (!np) { fputs("march: out of memory (json encode)\n", stderr); exit(1); }
    b->p = np; b->cap = cap;
}

static inline void jenc_put(jenc_buf *b, const char *s, size_t n) {
    jenc_reserve(b, n);
    memcpy(b->p + b->len, s, n);
    b->len += n;
}

static inline void jenc_byte(jenc_buf *b, char c) {
    jenc_reserve(b, 1);
    b->p[b->len++] = c;
}

/* Write src[0..n) escaped (no quotes) to out; returns bytes written.  out
 * must hold 6*n.  Clean 16-byte chunks are found with one vector compare and
 * copied whole; only a chunk holding a byte to escape goes byte by byte. */
static size_t json_escape_body(char *out, const unsigned char *src, size_t n) {
    static const char hex[] = "0123456789abcdef";
    char *o = out;
    size_t i = 0;
#if defined(__aarch64__) || defined(__ARM_NEON)
    const uint8x16_t k20 = vdupq_n_u8(0x20), kq = vdupq_n_u8('"'), kb = vdupq_n_u8('\\');
    while (i + 16 <= n) {
        uint8x16_t v = vld1q_u8(src + i);
        uint8x16_t m = vorrq_u8(vcltq_u8(v, k20), vorrq_u8(vceqq_u8(v, kq), vceqq_u8(v, kb)));
        if (vmaxvq_u8(m) == 0) { vst1q_u8((uint8_t *)o, v); o += 16; i += 16; continue; }
        break;
    }
#elif defined(__SSE2__)
    const __m128i k1f = _mm_set1_epi8(0x1f), kq = _mm_set1_epi8('"'), kb = _mm_set1_epi8('\\');
    while (i + 16 <= n) {
        __m128i v = _mm_loadu_si128((const __m128i *)(src + i));
        /* v <= 0x1f unsigned  <=>  max(v, 0x1f) == 0x1f */
        __m128i ctrl = _mm_cmpeq_epi8(_mm_max_epu8(v, k1f), k1f);
        __m128i m = _mm_or_si128(ctrl, _mm_or_si128(_mm_cmpeq_epi8(v, kq), _mm_cmpeq_epi8(v, kb)));
        if (_mm_movemask_epi8(m) == 0) { _mm_storeu_si128((__m128i *)o, v); o += 16; i += 16; continue; }
        break;
    }
#endif
    for (; i < n; i++) {
        unsigned char c = src[i];
        if (!json_esc_len[c]) { *o++ = (char)c; continue; }
        *o++ = '\\';
        switch (c) {
        case '"':  *o++ = '"';  break;
        case '\\': *o++ = '\\'; break;
        case '\n': *o++ = 'n';  break;
        case '\r': *o++ = 'r';  break;
        case '\t': *o++ = 't';  break;
        case '\b': *o++ = 'b';  break;
        case '\f': *o++ = 'f';  break;
        default:
            *o++ = 'u'; *o++ = '0'; *o++ = '0';
            *o++ = hex[c >> 4]; *o++ = hex[c & 15];
            break;
        }
#if defined(__aarch64__) || defined(__ARM_NEON) || defined(__SSE2__)
        /* Back to whole chunks once the next 16 bytes are clean. */
        if (((i + 1) & 15) == 0) {
            while (i + 1 + 16 <= n) {
                const unsigned char *s = src + i + 1;
#  if defined(__aarch64__) || defined(__ARM_NEON)
                uint8x16_t v = vld1q_u8(s);
                uint8x16_t m = vorrq_u8(vcltq_u8(v, k20), vorrq_u8(vceqq_u8(v, kq), vceqq_u8(v, kb)));
                if (vmaxvq_u8(m) != 0) break;
                vst1q_u8((uint8_t *)o, v);
#  else
                __m128i v = _mm_loadu_si128((const __m128i *)s);
                __m128i ctrl = _mm_cmpeq_epi8(_mm_max_epu8(v, k1f), k1f);
                __m128i m = _mm_or_si128(ctrl, _mm_or_si128(_mm_cmpeq_epi8(v, kq), _mm_cmpeq_epi8(v, kb)));
                if (_mm_movemask_epi8(m) != 0) break;
                _mm_storeu_si128((__m128i *)o, v);
#  endif
                o += 16; i += 16;
            }
        }
#endif
    }
    return (size_t)(o - out);
}

static inline void jenc_string(jenc_buf *b, const march_string *s) {
    size_t n = (size_t)s->len;
    jenc_reserve(b, 6 * n + 2);
    char *o = b->p + b->len;
    *o++ = '"';
    o += json_escape_body(o, (const unsigned char *)s->data, n);
    *o++ = '"';
    b->len = (size_t)(o - b->p);
}

/* A JSON number's text: any finite f as JavaScript writes it (the shortest
 * decimal that reads back as exactly f), NaN and the infinities -- which
 * JSON cannot represent -- as null.  An integral |f| < 2^53 takes a direct
 * path: its exact digits ARE its shortest form.  (Above 2^53 they are not:
 * JavaScript writes 2^62 + 1024 as 4611686018427389000, not ...904.)
 * Writes at most 32 bytes to buf; returns the length. */
static int march_json_number_text(char *buf, double f) {
    if (f > -9007199254740992.0 && f < 9007199254740992.0) {
        int64_t fi = (int64_t)trunc(f);
        if ((double)fi == f) {
            uint64_t u = fi < 0 ? (uint64_t)0 - (uint64_t)fi : (uint64_t)fi;
            char tmp[24];
            char *e = tmp + sizeof tmp, *p = e;
            while (u >= 100) {
                unsigned r = (unsigned)(u % 100);
                u /= 100;
                p -= 2; memcpy(p, march_dec_pairs + 2 * r, 2);
            }
            if (u >= 10) { p -= 2; memcpy(p, march_dec_pairs + 2 * u, 2); }
            else         { *--p = (char)('0' + u); }
            if (fi < 0) *--p = '-';
            memcpy(buf, p, (size_t)(e - p));
            return (int)(e - p);
        }
    }
    if (!(f == f && f - f == 0.0)) { memcpy(buf, "null", 4); return 4; }
    return march_format_double_js(buf, f);
}

/* json_number_string(f): Json.number_string's text for f, as a String. */
void *march_json_number_string(double f) {
    char buf[40];
    int n = march_json_number_text(buf, f);
    return march_string_lit(buf, n);
}

static void jenc_number(jenc_buf *b, double f) {
    jenc_reserve(b, 40);
    b->len += (size_t)march_json_number_text(b->p + b->len, f);
}


#define JV_TAG(p)    (*(const int32_t *)((const char *)(p) + 8))
#define JV_F0(p)     (*(void *const *)((const char *)(p) + 16))
#define JV_F1(p)     (*(void *const *)((const char *)(p) + 24))

typedef struct { const void *cell; int is_obj; int first; } jenc_frame;

/* Writes a scalar, or opens a container and pushes its frame. */
static inline void jenc_value(jenc_buf *b, const void *v,
                              jenc_frame **stk, size_t *sp, size_t *scap) {
    switch (JV_TAG(v)) {
    case 0: jenc_put(b, "null", 4); break;
    case 1:
        if (*(const int64_t *)((const char *)v + 16)) jenc_put(b, "true", 4);
        else jenc_put(b, "false", 5);
        break;
    case 2: jenc_number(b, *(const double *)((const char *)v + 16)); break;
    case 3: jenc_string(b, (const march_string *)JV_F0(v)); break;
    case 4: case 5: {
        int is_obj = JV_TAG(v) == 5;
        jenc_byte(b, is_obj ? '{' : '[');
        if (*sp == *scap) {
            *scap *= 2;
            jenc_frame *ns = (jenc_frame *)realloc(*stk, *scap * sizeof **stk);
            if (!ns) { fputs("march: out of memory (json encode)\n", stderr); exit(1); }
            *stk = ns;
        }
        (*stk)[(*sp)++] = (jenc_frame){ JV_F0(v), is_obj, 1 };
        break;
    }
    default:
        fprintf(stderr, "march: json_encode_value: not a JsonValue (tag %d)\n", JV_TAG(v));
        exit(1);
    }
}

void *march_json_encode_value(void *v) {
    jenc_buf *b = &jenc_tls;
    b->len = 0;
    jenc_frame local[32];
    jenc_frame *stk = local;
    size_t sp = 0, scap = 32;
    int heap_stk = 0;

    jenc_value(b, v, &stk, &sp, &scap);
    while (sp > 0) {
        jenc_frame *f = &stk[sp - 1];
        const void *cell = f->cell;
        if (!cell || JV_TAG(cell) == 0) {
            jenc_byte(b, f->is_obj ? '}' : ']');
            sp--;
            continue;
        }
        const void *head = JV_F0(cell);
        f->cell = JV_F1(cell);
        if (!f->first) jenc_byte(b, ',');
        f->first = 0;
        if (f->is_obj) {
            jenc_string(b, (const march_string *)JV_F0(head));
            jenc_byte(b, ':');
            head = JV_F1(head);
        }
        if (stk == local && sp == scap) {
            /* Leaving the on-stack array: move to the heap before growing. */
            jenc_frame *hs = (jenc_frame *)malloc(scap * 2 * sizeof *hs);
            if (!hs) { fputs("march: out of memory (json encode)\n", stderr); exit(1); }
            memcpy(hs, local, sp * sizeof *hs);
            stk = hs; scap *= 2; heap_stk = 1;
        }
        jenc_value(b, head, &stk, &sp, &scap);
    }
    if (heap_stk) free(stk);

    march_string *r = march_string_alloc((int64_t)b->len);
    memcpy(r->data, b->p, b->len);
    r->data[b->len] = '\0';
    str_stats_copied((int64_t)b->len);
    /* Do not let one huge response pin a huge scratch buffer per thread. */
    if (b->cap > (1u << 20)) { free(b->p); b->p = NULL; b->cap = 0; }
    return r;
}

void *march_string_pad_left(void *s, int64_t width, void *fill) {
    march_string *ss = (march_string *)s;
    march_string *sf = (march_string *)fill;
    if (ss->len >= width) return march_string_lit(ss->data, ss->len);
    int64_t pad = width - ss->len;
    int64_t total = width;
    march_string *r = march_string_alloc(total);
    char fc = (sf->len > 0) ? sf->data[0] : ' ';
    memset(r->data, fc, (size_t)pad);
    march_str_copy(r->data + pad, ss->data, (size_t)ss->len);
    r->data[total] = '\0';
    return r;
}

void *march_string_pad_right(void *s, int64_t width, void *fill) {
    march_string *ss = (march_string *)s;
    march_string *sf = (march_string *)fill;
    if (ss->len >= width) return march_string_lit(ss->data, ss->len);
    int64_t pad = width - ss->len;
    int64_t total = width;
    march_string *r = march_string_alloc(total);
    march_str_copy(r->data, ss->data, (size_t)ss->len);
    char fc = (sf->len > 0) ? sf->data[0] : ' ';
    memset(r->data + ss->len, fc, (size_t)pad);
    r->data[total] = '\0';
    return r;
}

int64_t march_string_grapheme_count(void *s) {
    march_string *ss = (march_string *)s;
    int64_t count = 0;
    for (int64_t i = 0; i < ss->len; i++) {
        /* UTF-8 continuation bytes are 0x80..0xBF; skip them. */
        if ((ss->data[i] & 0xC0) != 0x80) count++;
    }
    return count;
}

/* Returns Option(Int). */
void *march_string_index_of(void *s, void *sub) {
    march_string *ss = (march_string *)s;
    march_string *su = (march_string *)sub;
    if (su->len == 0) return make_some_i64(0);
    const char *hit = march_memmem(ss->data, ss->len, su->data, su->len);
    return hit ? make_some_i64(hit - ss->data) : make_none();
}

/* index_of starting at a byte offset.  Returns Option(Int).
 *
 * The index is in S's OWN coordinates, not relative to [start], so a caller can
 * feed the result straight back in as the next start when tokenizing.  Without
 * this entry point the only way to find the next separator is to slice off the
 * tail and search that, which re-copies the remaining bytes at every step and
 * makes a full tokenize O(n^2) — bench/string_slice_walk and
 * bench/string_parallel_scan both had to be written around exactly that.
 *
 * Clamping mirrors march_string_index_of: an empty needle matches immediately
 * (here, at the clamped start), a negative start is treated as 0, and a start
 * past the end finds nothing. */
void *march_string_index_of_from(void *s, void *sub, int64_t start) {
    march_string *ss = (march_string *)s;
    march_string *su = (march_string *)sub;
    if (start < 0) start = 0;
    if (start > ss->len) return make_none();
    if (su->len == 0) return make_some_i64(start);
    if (su->len > ss->len - start) return make_none();
    const char *hit = march_memmem(ss->data + start, ss->len - start,
                                   su->data, su->len);
    return hit ? make_some_i64(hit - ss->data) : make_none();
}

/* Returns Option(Int). */
void *march_string_last_index_of(void *s, void *sub) {
    march_string *ss = (march_string *)s;
    march_string *su = (march_string *)sub;
    if (su->len == 0) return make_some_i64(ss->len);
    if (su->len > ss->len) return make_none();
    for (int64_t i = ss->len - su->len; i >= 0; i--) {
        if (memcmp(ss->data + i, su->data, (size_t)su->len) == 0) {
            return make_some_i64(i);
        }
    }
    return make_none();
}

/* The string_to_float grammar (#1178): exactly what C99 strtod accepts in the
 * "C" locale, with the WHOLE string consumed. The interpreter
 * (lib/eval/eval_builtins.ml, march_float_of_string) and the JS runtime
 * (runtime/march_runtime.mjs, march_string_to_float) implement the same
 * grammar; test/native/string_to_float_grammar.march pins all three.
 *
 *   ws* [+-]? ( dec | hex | "inf" | "infinity" | "nan" ( "(" [0-9A-Za-z_]* ")" )? )
 *   dec = ( digit+ ("." digit*)? | "." digit+ ) ( [eE] [+-]? digit+ )?
 *   hex = "0" [xX] ( xdigit+ ("." xdigit*)? | "." xdigit+ ) ( [pP] [+-]? digit+ )?
 *   ws  = one of " \t\n\v\f\r" (leading only; trailing whitespace is rejected)
 *
 * inf/infinity/nan are case-insensitive. strtod is still what computes the
 * value; this check exists so the ACCEPTED set doesn't depend on the libc:
 * macOS's strtod also takes "nan(1 )" (glibc and musl do not), and a plain
 * strtod stops at an embedded NUL, so "1.5\0x" parsed as 1.5. */
static int march_ascii_ieq(const char *p, const char *word, int64_t n) {
    for (int64_t i = 0; i < n; i++)
        if (march_ascii_lower(p[i]) != word[i]) return 0;
    return 1;
}

static int march_float_syntax_ok(const char *p, int64_t n) {
    const char *e = p + n;
    while (p < e && (*p == ' ' || (*p >= '\t' && *p <= '\r'))) p++;
    if (p < e && (*p == '+' || *p == '-')) p++;
    if (p == e) return 0;
    if (*p == 'i' || *p == 'I') {
        int64_t r = e - p;
        if (r == 3) return march_ascii_ieq(p, "inf", 3);
        if (r == 8) return march_ascii_ieq(p, "infinity", 8);
        return 0;
    }
    if (*p == 'n' || *p == 'N') {
        if (e - p < 3 || !march_ascii_ieq(p, "nan", 3)) return 0;
        p += 3;
        if (p == e) return 1;
        if (*p++ != '(') return 0;
        while (p < e && ((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'z')
                         || (*p >= 'A' && *p <= 'Z') || *p == '_')) p++;
        return p + 1 == e && *p == ')';
    }
    int hex = 0;
    if (e - p >= 2 && p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) { hex = 1; p += 2; }
#define MARCH_FLT_DIGIT(c) (((c) >= '0' && (c) <= '9') || \
    (hex && (((c) >= 'a' && (c) <= 'f') || ((c) >= 'A' && (c) <= 'F'))))
    int digits = 0;
    while (p < e && MARCH_FLT_DIGIT(*p)) { p++; digits++; }
    if (p < e && *p == '.') {
        p++;
        while (p < e && MARCH_FLT_DIGIT(*p)) { p++; digits++; }
    }
#undef MARCH_FLT_DIGIT
    if (digits == 0) return 0;
    if (p < e && (hex ? (*p == 'p' || *p == 'P') : (*p == 'e' || *p == 'E'))) {
        p++;
        if (p < e && (*p == '+' || *p == '-')) p++;
        int ed = 0;
        while (p < e && *p >= '0' && *p <= '9') { p++; ed++; }
        if (ed == 0) return 0;
    }
    return p == e;
}

/* Returns Option(Float). Option(Float) stays BOXED (0.0 == raw 0, not niche-safe).
 * None is a heap cell with tag=0; cannot use make_none() which returns raw 0. */
void *march_string_to_float(void *s) {
    march_string *str = (march_string *)s;
    char *end;
    if (!march_float_syntax_ok(str->data, str->len)) {
        return march_alloc(16);  /* boxed None: tag stays 0 */
    }
    double f = strtod(str->data, &end);
    if (end != str->data + str->len) {
        return march_alloc(16);  /* boxed None: tag stays 0 */
    }
    /* Some(f): tag=1, one ptr field at offset 16 holding a march_alloc_float
     * box — NOT the raw double. The compiler's generic Boxed-ADT ctor
     * convention treats every ctor field slot as pointer-width and, for a
     * Float field, loads it as `ptr` then calls march_unbox_float(ptr) to
     * recover the double (see native_float_arr_to_list's identical
     * float-boxing convention above and the compiled `List(Float)` fix this
     * mirrors). Storing the raw double bits here instead made
     * march_unbox_float dereference the float's own bit pattern as a heap
     * pointer — SIGSEGV. */
    void *some = march_alloc(16 + 8);
    int32_t *tp = (int32_t *)((char *)some + 8);
    tp[0] = 1;
    void **fp = (void **)((char *)some + 16);
    fp[0] = march_alloc_float(f);
    return some;
}

/* ── List builtins ───────────────────────────────────────────────────── */

/* list_append(a, b): append list b to list a. Returns new List. */
void *march_list_append(void *a, void *b) {
    int32_t tag = *(int32_t *)((char *)a + 8);
    if (tag == 0) return b;  /* Nil ++ b = b */
    /* Cons: head at offset 16, tail at offset 24. */
    void *head = *(void **)((char *)a + 16);
    void *tail = *(void **)((char *)a + 24);
    void *new_tail = march_list_append(tail, b);
    return make_cons(head, new_tail);
}

/* list_concat(list_of_lists): flatten List(List(a)) into List(a). */
void *march_list_concat(void *lists) {
    int32_t tag = *(int32_t *)((char *)lists + 8);
    if (tag == 0) return make_nil();  /* Nil */
    void *head = *(void **)((char *)lists + 16);
    void *tail = *(void **)((char *)lists + 24);
    void *rest = march_list_concat(tail);
    return march_list_append(head, rest);
}

/* ── File/Dir builtins ───────────────────────────────────────────────── */

/* ── Path scopes hold at the system call ───────────────────────────────
 * The stdlib checks a path with Authority.check and then calls one of the
 * builtins below, which used to open the path by name: a symbolic link
 * swapped in between the two calls took the operation out of the scope.
 * march_authority.c installs march_auth_pin_hook (pin_path there).  Each path
 * builtin resolves its target through mfp_open: as given (AT_FDCWD and the
 * path, links followed as always) when no path scope is in force, else beneath
 * the real parent directory, reached by a walk that follows no link
 * (march_pin_parent), with O_NOFOLLOW / AT_SYMLINK_NOFOLLOW on the last
 * component.  A link swapped in after the check then fails the operation
 * with EACCES (PermissionDenied) instead of escaping.
 * specs/progress/2026-12-13-ocap-path-scope-toctou-compiled.md. */
#include "march_pin_walk.h"
char *(*march_auth_pin_hook)(const char *kind, const char *path, int entry, int *refused) = NULL;

typedef struct { int dirfd; const char *name; int nofollow; char *own; } mfp;
#define MFP_FOLLOW 0   /* the last component followed: read, write, open, stat */
#define MFP_ENTRY  1   /* the directory entry itself: delete, rename, rmdir */

/* Under a path scope a link met on the way (ELOOP) is a refusal. */
static int pin_errno(int e) { return e == ELOOP ? EACCES : e; }

static int mfp_open(mfp *fp, const char *kind, const char *path, int entry) {
    fp->dirfd = AT_FDCWD;
    fp->name = path;
    fp->nofollow = 0;
    fp->own = NULL;
    if (march_auth_pin_hook == NULL) return 0;
    int refused = 0;
    char *real = march_auth_pin_hook(kind, path, entry, &refused);
    if (real == NULL) {
        if (refused) { errno = EACCES; return -1; }
        return 0;
    }
    const char *leaf = NULL;
    int d = march_pin_parent(real, &leaf);
    if (d < 0) { free(real); errno = pin_errno(-d); return -1; }
    fp->dirfd = d;
    fp->name = leaf;
    fp->nofollow = 1;
    fp->own = real;
    return 0;
}

static void mfp_close(mfp *fp) {
    int saved = errno;
    if (fp->dirfd != AT_FDCWD) close(fp->dirfd);
    free(fp->own);
    fp->dirfd = AT_FDCWD;
    fp->own = NULL;
    errno = saved;
}

/* After a failed *at call on a pinned target: a link there is a refusal. */
static void mfp_fail(const mfp *fp) { if (fp->nofollow) errno = pin_errno(errno); }
static int mfp_atflags(const mfp *fp) { return fp->nofollow ? AT_SYMLINK_NOFOLLOW : 0; }

/* open(2) of [path] for a [kind] operation, its last component followed.
 * The fd, or -1 with errno set.  Exported for march_file_beneath.c. */
int march_pin_openat(const char *kind, const char *path, int flags, int mode) {
    mfp fp;
    if (mfp_open(&fp, kind, path, MFP_FOLLOW) != 0) return -1;
    int fd;
    do { fd = openat(fp.dirfd, fp.name, flags | (fp.nofollow ? O_NOFOLLOW : 0), mode); }
    while (fd < 0 && errno == EINTR);
    if (fd < 0) mfp_fail(&fp);
    mfp_close(&fp);
    return fd;
}

/* fopen through march_pin_openat: "rb", "wb" or "ab". */
static FILE *pin_fopen(const char *kind, const char *path, const char *how) {
    int flags = how[0] == 'r' ? O_RDONLY
              : (O_WRONLY | O_CREAT | (how[0] == 'a' ? O_APPEND : O_TRUNC));
    int fd = march_pin_openat(kind, path, flags, 0666);
    if (fd < 0) return NULL;
    FILE *f = fdopen(fd, how);
    if (!f) { int e = errno; close(fd); errno = e; }
    return f;
}

static int pin_stat(const char *path, struct stat *st) {
    mfp fp;
    if (mfp_open(&fp, "IO.FileRead", path, MFP_FOLLOW) != 0) return -1;
    int r = fstatat(fp.dirfd, fp.name, st, mfp_atflags(&fp));
    if (r != 0) mfp_fail(&fp);
    mfp_close(&fp);
    return r;
}

/* Any filesystem entry, directories included, as File.exists documents and
 * as the interpreter's Sys.file_exists answers.  This used to test S_ISREG,
 * so a compiled File.exists("/tmp") was false where the interpreter said
 * true.  Dir.exists is the directory-only test. */
int64_t march_file_exists(void *s) {
    march_string *ss = (march_string *)s;
    struct stat st;
    return pin_stat(ss->data, &st) == 0 ? 1 : 0;
}

int64_t march_dir_exists(void *s) {
    march_string *ss = (march_string *)s;
    struct stat st;
    if (pin_stat(ss->data, &st) != 0) return 0;
    return S_ISDIR(st.st_mode) ? 1 : 0;
}

/* ── File/Dir/CSV I/O helpers ────────────────────────────────────────── */

/* Create Result(Ok=0,Err=1) values; all file/dir/csv fns return Result. */
static void *mk_ok(void *value) {
    void *r = march_alloc(24); /* tag=0 by default */
    ((march_hdr *)r)->pad = result_type_id();
    MARCH_FIELD(r, 0) = (int64_t)value;
    return r;
}
static void *mk_ok_unit(void) {
    /* Ok(()) — unit value is null/0 */
    void *r = march_alloc(24);
    ((march_hdr *)r)->pad = result_type_id();
    MARCH_FIELD(r, 0) = 0;
    return r;
}
static void *mk_err(void *msg_str) {
    void *r = march_alloc(24);
    MARCH_SET_TAG(r, 1);
    ((march_hdr *)r)->pad = result_type_id();
    MARCH_FIELD(r, 0) = (int64_t)msg_str;
    return r;
}
static void *mk_err_cstr(const char *msg) {
    return mk_err(march_string_lit(msg, (int64_t)strlen(msg)));
}

/* FileError tags (must match stdlib/file.march ptype declaration order):
   NotFound=0, Permission=1, IsDirectory=2, NotEmpty=3, IoError=4, Closed=5,
   Escapes=6.
   Build a real FileError ctor cell (not a bare string) so compiled code
   matching e.g. Err(NotFound(path)) reads a well-formed tagged cell instead
   of misinterpreting a march_string header as one. */
/* FILEERR_* tags: march_runtime.h (march_file_beneath.c builds them too). */

/* File.FileError's header type id (see the march_hdr comment in
 * march_runtime.h).  Cells the C runtime builds carry no type id by default,
 * which is why compiled `to_string` of a file error printed "#<tag:0>" while
 * the interpreter printed NotFound("..."): the value's STATIC type is the
 * bare `FileError` (that is the canonical spelling every builtin signature
 * uses) but the descriptor is keyed on the name the ptype LOWERS to,
 * `File.FileError`, so the static lookup missed and the renderer had only a
 * tag to go on.
 *
 * Stamping the cell answers it from the value instead of from the name.
 * Resolving the bare name to the qualified descriptor at compile time was
 * tried and is NOT sound: `Pid` is a builtin runtime handle and also the
 * short name of stdlib's `GlobalPid.Pid`, so a bare-name alias handed an
 * actor handle a constructor descriptor and the renderer read it as a cell
 * (deterministic SIGSEGV in native_actor_monitor_down_reason, 40/40; see
 * specs/progress/2026-09-12-compiled-to-string-module-declared-type.md).
 * A header id cannot make that mistake: it is written by whoever built the
 * cell. */
static int32_t file_error_type_id(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "File.FileError");
}
static void *mk_file_error(int tag, void *payload_str) {
    void *cell = march_alloc(24); /* header(16) + 1 field(8) */
    MARCH_SET_TAG(cell, tag);
    ((march_hdr *)cell)->pad = file_error_type_id();
    MARCH_FIELD(cell, 0) = (int64_t)payload_str;
    return cell;
}

static void *mk_err_file(int tag, void *payload_str) {
    return mk_err(mk_file_error(tag, payload_str));
}

/* ── errno → FileError mappings ──────────────────────────────────────
   The interpreter does NOT use one mapping for every file_ / dir_
   builtin: each builtin in lib/eval/eval_builtins.ml classifies only the
   errnos its own syscall can actually produce and falls back to IoError.
   The helpers below mirror that split one-for-one.  Routing every site
   through a single mapping would fix the representation bug while still
   reporting the wrong error *kind*, which is harder to spot than the
   original defect.  Reference: lib/eval/eval_net.ml's
   file_error_of_unix / file_error_of_sys, plus the per-builtin `with`
   arms in lib/eval/eval_builtins.ml. */

/* IoError(<msg>) from a C string literal — for failures with no errno. */
static void *mk_err_file_cstr(int tag, const char *msg) {
    return mk_err_file(tag, march_string_lit(msg, (int64_t)strlen(msg)));
}

/* IoError(strerror(errno)) — mirrors `IoError(Unix.error_message err)`. */
static void *mk_err_errno_io(void) {
    return mk_err_file_cstr(FILEERR_IO_ERROR, strerror(errno));
}

/* IoError("<path>: <strerror>") — mirrors the interpreter's Sys_error
   fallback, whose OCaml-formatted message carries the path. */
static void *mk_err_errno_io_path(const char *path) {
    char buf[1024];
    snprintf(buf, sizeof(buf), "%s: %s", path, strerror(errno));
    return mk_err_file_cstr(FILEERR_IO_ERROR, buf);
}

/* Map the current errno to a FileError, mirroring the interpreter's
   unix_error_to_file_error (lib/eval/eval.ml) for file_open: ENOENT ->
   NotFound(path), EACCES -> Permission(path), everything else ->
   IoError(strerror(errno)). */
static void *mk_err_errno_file(const char *path) {
    switch (errno) {
    case ENOENT:
        return mk_err_file(FILEERR_NOT_FOUND, march_string_lit(path, (int64_t)strlen(path)));
    case EACCES:
        return mk_err_file(FILEERR_PERMISSION, march_string_lit(path, (int64_t)strlen(path)));
    default: {
        const char *msg = strerror(errno);
        return mk_err_file(FILEERR_IO_ERROR, march_string_lit(msg, (int64_t)strlen(msg)));
    }
    }
}

/* Full file_error_of_unix / file_error_of_sys mapping, used by the
   read/write/append/delete family: ENOENT -> NotFound, EACCES|EPERM ->
   Permission, EISDIR -> IsDirectory, ENOTEMPTY -> NotEmpty, else
   IoError("<path>: <strerror>"). */
static void *mk_err_errno_file_rw(const char *path) {
    void *p = march_string_lit(path, (int64_t)strlen(path));
    switch (errno) {
    case ENOENT:    return mk_err_file(FILEERR_NOT_FOUND,    p);
    case EACCES:
    case EPERM:     return mk_err_file(FILEERR_PERMISSION,   p);
    case EISDIR:    return mk_err_file(FILEERR_IS_DIRECTORY, p);
    case ENOTEMPTY: return mk_err_file(FILEERR_NOT_EMPTY,    p);
    default:        return mk_err_errno_io_path(path);
    }
}

/* file_stat: ENOENT -> NotFound(path), else IoError(strerror). */
static void *mk_err_errno_stat(const char *path) {
    if (errno == ENOENT)
        return mk_err_file(FILEERR_NOT_FOUND, march_string_lit(path, (int64_t)strlen(path)));
    return mk_err_errno_io();
}

/* dir_list: ENOENT -> NotFound, EACCES -> Permission, ENOTDIR ->
   IsDirectory, else IoError(strerror).  Note ENOTDIR (not EISDIR) maps to
   IsDirectory here, matching the interpreter's dir_list arms. */
static void *mk_err_errno_dir_list(const char *path) {
    void *p = march_string_lit(path, (int64_t)strlen(path));
    switch (errno) {
    case ENOENT:  return mk_err_file(FILEERR_NOT_FOUND,    p);
    case EACCES:  return mk_err_file(FILEERR_PERMISSION,   p);
    case ENOTDIR: return mk_err_file(FILEERR_IS_DIRECTORY, p);
    default:      return mk_err_errno_io();
    }
}

/* dir_rmdir: ENOTEMPTY -> NotEmpty, ENOENT -> NotFound, else IoError. */
static void *mk_err_errno_rmdir(const char *path) {
    void *p = march_string_lit(path, (int64_t)strlen(path));
    switch (errno) {
    case ENOTEMPTY: return mk_err_file(FILEERR_NOT_EMPTY, p);
    case ENOENT:    return mk_err_file(FILEERR_NOT_FOUND, p);
    default:        return mk_err_errno_io();
    }
}

/* Build a March List(String) from an array of strings. */
static void *build_string_list(char **strs, int n) {
    /* Nil = alloc 16 bytes, tag=0 */
    void *lst = march_alloc(16); /* Nil */
    for (int i = n - 1; i >= 0; i--) {
        void *s = march_string_lit(strs[i], (int64_t)strlen(strs[i]));
        void *cons = march_alloc(32); /* Cons: header(16)+head(8)+tail(8) */
        MARCH_SET_TAG(cons, 1);
        MARCH_FIELD(cons, 0) = (int64_t)s;
        MARCH_FIELD(cons, 1) = (int64_t)lst;
        lst = cons;
    }
    return lst;
}

/* ── File I/O builtins ───────────────────────────────────────────────── */

void *march_file_read(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    FILE *f = pin_fopen("IO.FileRead", ps->data, "rb");
    if (!f) return mk_err_errno_file_rw(ps->data);
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (len < 0) { fclose(f); return mk_err_file_cstr(FILEERR_IO_ERROR, "ftell failed"); }
    char *buf = (char *)malloc((size_t)len + 1);
    if (!buf) { fclose(f); return mk_err_file_cstr(FILEERR_IO_ERROR, "out of memory"); }
    size_t n = fread(buf, 1, (size_t)len, f);
    fclose(f);
    buf[n] = '\0';
    void *s = march_string_lit(buf, (int64_t)n);
    free(buf);
    return mk_ok(s);
}

/* Write `len` bytes to `path` through one open(2)/write(2)/close(2), checking
   every step.  The whole payload goes to the kernel in ONE write() call (the
   loop only continues after a short write or EINTR), so with O_APPEND two
   processes appending lines to the same file cannot interleave within a line;
   stdio would split a payload larger than its buffer into several writes.
   close(2) is checked too: on NFS and some other filesystems a deferred write
   error (ENOSPC, EIO, EDQUOT) is first reported there.  `durable` forces the
   data to stable storage before returning: fsync(2), or F_FULLFSYNC on Apple
   platforms, where fsync only reaches the drive's volatile cache (falling
   back to fsync where the filesystem rejects F_FULLFSYNC, as SQLite does).
   When a durable call CREATES the file, the new directory entry lives in the
   parent directory, so that is synced too (after the file is closed);
   otherwise a crash could lose the whole file, and the line in it, after Ok.
   Every failure maps errno the way the interpreter's file_error_of_unix does.
   Returns 0 on success, -1 with errno set on failure. */

/* fsync an open fd: F_FULLFSYNC on Apple platforms, fsync where the
   filesystem rejects it (or elsewhere). */
static int march_full_fsync(int fd) {
#ifdef F_FULLFSYNC
    if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
#endif
    return fsync(fd);
}

/* Sync the directory holding `path`, making a just-created entry durable.
   EINVAL / ENOTSUP mean this filesystem cannot sync a directory (some network
   and FUSE filesystems), not that data was lost, so they are not errors. */
static int march_fsync_parent_dir(const char *path) {
    size_t n = strlen(path);
    char *dir = (char *)malloc(n + 2);
    if (!dir) { errno = ENOMEM; return -1; }
    memcpy(dir, path, n + 1);
    /* dirname: drop trailing slashes, then the last component. */
    while (n > 1 && dir[n - 1] == '/') dir[--n] = '\0';
    char *slash = strrchr(dir, '/');
    if (!slash)              { dir[0] = '.'; dir[1] = '\0'; }
    else if (slash == dir)   { dir[1] = '\0'; }
    else                     { *slash = '\0'; }
    int dfd;
    do { dfd = open(dir, O_RDONLY | O_CLOEXEC); } while (dfd < 0 && errno == EINTR);
    free(dir);
    if (dfd < 0) return -1;
    int rc = march_full_fsync(dfd);
    if (rc != 0 && (errno == EINVAL || errno == ENOTSUP)) rc = 0;
    int saved = errno;
    close(dfd);
    errno = saved;
    return rc;
}

static int march_file_put(const char *path, const char *data, int64_t len,
                          int flags, int durable) {
    int fd;
    int created = 0;
    if (durable) {
        /* Learn whether this call creates the file: O_EXCL first, then the
           existing file.  If it vanished in between (or `path` is a dangling
           symlink, which O_EXCL refuses), fall back to a plain O_CREAT open
           and sync the directory anyway; an extra sync is only a cost. */
        do { fd = march_pin_openat("IO.FileWrite", path, flags | O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666); }
        while (fd < 0 && errno == EINTR);
        if (fd >= 0) created = 1;
        else if (errno == EEXIST) {
            do { fd = march_pin_openat("IO.FileWrite", path, flags | O_WRONLY | O_CLOEXEC, 0); }
            while (fd < 0 && errno == EINTR);
            if (fd < 0 && errno == ENOENT) {
                do { fd = march_pin_openat("IO.FileWrite", path, flags | O_WRONLY | O_CREAT | O_CLOEXEC, 0666); }
                while (fd < 0 && errno == EINTR);
                created = 1;
            }
        }
    } else {
        do { fd = march_pin_openat("IO.FileWrite", path, flags | O_WRONLY | O_CREAT | O_CLOEXEC, 0666); }
        while (fd < 0 && errno == EINTR);
    }
    if (fd < 0) return -1;
    int64_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, (size_t)(len - off));
        if (w < 0) {
            if (errno == EINTR) continue;
            goto fail;
        }
        if (w == 0) { errno = EIO; goto fail; }
        off += (int64_t)w;
    }
    if (durable && march_full_fsync(fd) != 0) goto fail;
    /* No EINTR retry on close: POSIX leaves the fd state unspecified after
       EINTR, and on Linux/macOS it is already closed, so a retry could close
       an fd another thread just opened.  EINTR from close is not a data loss. */
    if (close(fd) != 0 && errno != EINTR) return -1;
    if (created && march_fsync_parent_dir(path) != 0) return -1;
    return 0;
fail: {
        int saved = errno;
        close(fd);
        errno = saved;
        return -1;
    }
}

void *march_file_write(void *path_ptr, void *data_ptr) {
    march_string *ps = (march_string *)path_ptr;
    march_string *ds = (march_string *)data_ptr;
    if (march_file_put(ps->data, ds->data, ds->len, O_TRUNC, 0) != 0)
        return mk_err_errno_file_rw(ps->data);
    return mk_ok_unit();
}

void *march_file_append(void *path_ptr, void *data_ptr) {
    march_string *ps = (march_string *)path_ptr;
    march_string *ds = (march_string *)data_ptr;
    if (march_file_put(ps->data, ds->data, ds->len, O_APPEND, 0) != 0)
        return mk_err_errno_file_rw(ps->data);
    return mk_ok_unit();
}

/* file_append_sync: file_append, then force the data to stable storage
   before reporting Ok.  For logs whose loss after a reported success matters
   (audit trails); costs a device flush per call. */
void *march_file_append_sync(void *path_ptr, void *data_ptr) {
    march_string *ps = (march_string *)path_ptr;
    march_string *ds = (march_string *)data_ptr;
    if (march_file_put(ps->data, ds->data, ds->len, O_APPEND, 1) != 0)
        return mk_err_errno_file_rw(ps->data);
    return mk_ok_unit();
}

void *march_file_delete(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    mfp fp;
    if (mfp_open(&fp, "IO.FileWrite", ps->data, MFP_ENTRY) != 0)
        return mk_err_errno_file_rw(ps->data);
    int r;
    if (!fp.nofollow) r = remove(ps->data);
    else {
        /* remove(3) beneath the pinned directory: unlink, or rmdir a directory. */
        r = unlinkat(fp.dirfd, fp.name, 0);
        if (r != 0 && (errno == EISDIR || errno == EPERM)) {
            int e = errno;
            struct stat st;
            if (fstatat(fp.dirfd, fp.name, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISDIR(st.st_mode))
                r = unlinkat(fp.dirfd, fp.name, AT_REMOVEDIR);
            else errno = e;
        }
        if (r != 0) mfp_fail(&fp);
    }
    mfp_close(&fp);
    if (r != 0) return mk_err_errno_file_rw(ps->data);
    return mk_ok_unit();
}

/* file_symlink(target, path): make [path] a symbolic link whose text is
 * [target].  The link is an entry of path's directory, so it is pinned as an
 * entry; the target is not opened. */
void *march_file_symlink(void *target_ptr, void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    march_string *ts = (march_string *)target_ptr;
    mfp fp;
    if (mfp_open(&fp, "IO.FileWrite", ps->data, MFP_ENTRY) != 0)
        return mk_err_errno_file_rw(ps->data);
    int r = symlinkat(ts->data, fp.dirfd, fp.name);
    if (r != 0) mfp_fail(&fp);
    mfp_close(&fp);
    if (r != 0) return mk_err_errno_file_rw(ps->data);
    return mk_ok_unit();
}

/* file_read_link(path): the text of the symbolic link at [path].  The entry
 * itself is read, never followed. */
void *march_file_read_link(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    mfp fp;
    if (mfp_open(&fp, "IO.FileRead", ps->data, MFP_ENTRY) != 0)
        return mk_err_errno_file_rw(ps->data);
    char buf[4097];
    ssize_t n = readlinkat(fp.dirfd, fp.name, buf, sizeof(buf));
    if (n >= (ssize_t)sizeof(buf)) { n = -1; errno = ENAMETOOLONG; }
    int e = errno;
    mfp_close(&fp);
    errno = e;
    if (n < 0) return mk_err_errno_file_rw(ps->data);
    return mk_ok(march_string_lit(buf, (int64_t)n));
}

/* file_real_path(path): [path] with every symbolic link resolved, as
 * realpath(3) gives it.
 *
 * Under a path scope the pin hook has already resolved the path and asked
 * every layer whether that real location is admitted for IO.FileRead: a path
 * whose real location is outside the scope is refused here exactly as a read
 * of it is, so the answer never names a place the caller may not read.  The
 * pinned parent is then used to confirm the last component is there and is
 * not a link that was swapped in after the check. */
void *march_file_real_path(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    mfp fp;
    if (mfp_open(&fp, "IO.FileRead", ps->data, MFP_FOLLOW) != 0)
        return mk_err_errno_file_rw(ps->data);
    if (!fp.nofollow) {
        char *real = realpath(ps->data, NULL);
        if (!real) return mk_err_errno_file_rw(ps->data);
        void *out = march_string_lit(real, (int64_t)strlen(real));
        free(real);
        return mk_ok(out);
    }
    struct stat st;
    int r = fstatat(fp.dirfd, fp.name, &st, AT_SYMLINK_NOFOLLOW);
    if (r == 0 && S_ISLNK(st.st_mode)) { r = -1; errno = EACCES; }
    void *out = r == 0 ? march_string_lit(fp.own, (int64_t)strlen(fp.own)) : NULL;
    mfp_close(&fp);
    if (r != 0) return mk_err_errno_file_rw(ps->data);
    return mk_ok(out);
}

void *march_file_copy(void *src_ptr, void *dst_ptr) {
    march_string *src = (march_string *)src_ptr;
    march_string *dst = (march_string *)dst_ptr;
    FILE *in = pin_fopen("IO.FileRead", src->data, "rb");
    if (!in) return mk_err_errno_io_path(src->data);
    FILE *out = pin_fopen("IO.FileWrite", dst->data, "wb");
    /* fclose() may clobber errno, so classify before closing the source. */
    if (!out) { void *e = mk_err_errno_io_path(dst->data); fclose(in); return e; }
    char buf[8192];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), in)) > 0)
        fwrite(buf, 1, n, out);
    fclose(in);
    fclose(out);
    return mk_ok_unit();
}

void *march_file_rename(void *src_ptr, void *dst_ptr) {
    march_string *src = (march_string *)src_ptr;
    march_string *dst = (march_string *)dst_ptr;
    mfp s, d;
    if (mfp_open(&s, "IO.FileWrite", src->data, MFP_ENTRY) != 0)
        return mk_err_errno_io_path(src->data);
    if (mfp_open(&d, "IO.FileWrite", dst->data, MFP_ENTRY) != 0) {
        mfp_close(&s);
        return mk_err_errno_io_path(src->data);
    }
    int r = renameat(s.dirfd, s.name, d.dirfd, d.name);
    if (r != 0) mfp_fail(&s);
    mfp_close(&d);
    mfp_close(&s);
    if (r != 0) return mk_err_errno_io_path(src->data);
    return mk_ok_unit();
}

/* FileKind tags: RegularFile=0, Directory=1, Symlink=2, OtherKind=3 */
void *march_file_stat(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    struct stat st;
    if (pin_stat(ps->data, &st) != 0) return mk_err_errno_stat(ps->data);
    int kind_tag = S_ISREG(st.st_mode) ? 0 :
                   S_ISDIR(st.st_mode) ? 1 :
                   S_ISLNK(st.st_mode) ? 2 : 3;
    void *kind = march_alloc(16); /* FileKind variant, no fields */
    MARCH_SET_TAG(kind, kind_tag);
    /* FileStat(size, kind, modified, accessed) — 4 fields, 48 bytes total */
    void *fs = march_alloc(48);
    MARCH_FIELD(fs, 0) = (int64_t)st.st_size;
    MARCH_FIELD(fs, 1) = (int64_t)kind;
    MARCH_FIELD(fs, 2) = (int64_t)st.st_mtime;
    MARCH_FIELD(fs, 3) = (int64_t)st.st_atime;
    return mk_ok(fs);
}

/* ── File and CSV handles ─────────────────────────────────────────────
 * file_open / csv_open hand the program an `Int`, so nothing in compiled code
 * counts or releases it.  The handle used to be a heap cell (field 0 the
 * FILE*) passed around as that Int, and no one could free it: the close
 * builtins zero field 0 so that a second close is a no-op, which means the
 * cell must outlive every close.  Every open leaked one cell (24 bytes for a
 * file, 40 for a CSV reader; LSan, close_returns_ok_atom and csv_niche_row).
 *
 * A handle is now an index into this table plus a generation, so close frees
 * the slot and bumps its generation, and a stale handle (closed, or closed
 * and its slot reused) finds nothing: a second close is still a no-op, a read
 * after close still reads as end of stream, and nothing is left to leak.
 * The encoding is a NEGATIVE EVEN number: even, so the compiled conditional
 * untag of a generic slot (ashr iff odd) leaves it alone whichever slot
 * convention the Ok payload is read with, exactly as it left the old raw
 * pointer alone; negative, so IS_HEAP_PTR rejects it and no RC op can ever
 * mistake it for a cell.  Magnitude < 2^56, well inside a 63-bit Int.
 * specs/progress/2026-10-12-file-csv-handle-cell-leak.md */
typedef struct {
    FILE    *f;          /* NULL: free, or closed */
    char     delim;      /* CSV only */
    int      rfc4180;    /* CSV only */
    uint32_t gen;        /* bumped on every close */
    int32_t  next_free;  /* free list link, -1 = end */
} march_fh_slot;

#define MARCH_FH_SLOT_BITS 24
#define MARCH_FH_GEN_MASK  0x3FFFFFFFu

static march_fh_slot *fh_tab = NULL;
static int32_t fh_len = 0, fh_cap = 0, fh_free = -1;
static pthread_mutex_t fh_mu = PTHREAD_MUTEX_INITIALIZER;

static int64_t fh_encode(int32_t slot, uint32_t gen) {
    int64_t u = (int64_t)slot | ((int64_t)(gen & MARCH_FH_GEN_MASK) << MARCH_FH_SLOT_BITS);
    return -2 * (u + 1);
}

/* Register an open stream; returns its handle, or 0 when the table is full. */
static int64_t fh_open(FILE *f, char delim, int rfc4180) {
    pthread_mutex_lock(&fh_mu);
    int32_t slot;
    if (fh_free >= 0) {
        slot = fh_free;
        fh_free = fh_tab[slot].next_free;
    } else {
        if (fh_len == fh_cap) {
            int32_t cap = fh_cap ? fh_cap * 2 : 16;
            if (cap > (1 << MARCH_FH_SLOT_BITS)) { pthread_mutex_unlock(&fh_mu); return 0; }
            march_fh_slot *t = realloc(fh_tab, (size_t)cap * sizeof *t);
            if (!t) { pthread_mutex_unlock(&fh_mu); return 0; }
            fh_tab = t;
            fh_cap = cap;
        }
        slot = fh_len++;
        fh_tab[slot].gen = 0;
    }
    fh_tab[slot].f = f;
    fh_tab[slot].delim = delim;
    fh_tab[slot].rfc4180 = rfc4180;
    fh_tab[slot].next_free = -1;
    int64_t h = fh_encode(slot, fh_tab[slot].gen);
    pthread_mutex_unlock(&fh_mu);
    return h;
}

/* The slot a live handle names, or -1.  Caller holds fh_mu. */
static int32_t fh_slot_locked(void *handle_ptr) {
    int64_t h = (int64_t)(intptr_t)handle_ptr;
    if (h >= 0 || (h & 1)) return -1;
    int64_t u = -(h / 2) - 1;
    int32_t slot = (int32_t)(u & ((1 << MARCH_FH_SLOT_BITS) - 1));
    uint32_t gen = (uint32_t)(u >> MARCH_FH_SLOT_BITS);
    if (slot >= fh_len || fh_tab[slot].f == NULL || fh_tab[slot].gen != gen) return -1;
    return slot;
}

/* The stream a handle names (and its CSV settings), or NULL when the handle
 * is closed, stale or not a handle at all. */
static FILE *fh_lookup(void *handle_ptr, char *delim, int *rfc4180) {
    pthread_mutex_lock(&fh_mu);
    FILE *f = NULL;
    int32_t slot = fh_slot_locked(handle_ptr);
    if (slot >= 0) {
        f = fh_tab[slot].f;
        if (delim) *delim = fh_tab[slot].delim;
        if (rfc4180) *rfc4180 = fh_tab[slot].rfc4180;
    }
    pthread_mutex_unlock(&fh_mu);
    return f;
}

/* Close the stream a live handle names and free its slot; a closed or stale
 * handle is a no-op. */
static void fh_close(void *handle_ptr) {
    pthread_mutex_lock(&fh_mu);
    FILE *f = NULL;
    int32_t slot = fh_slot_locked(handle_ptr);
    if (slot >= 0) {
        f = fh_tab[slot].f;
        fh_tab[slot].f = NULL;
        fh_tab[slot].gen = (fh_tab[slot].gen + 1) & MARCH_FH_GEN_MASK;
        fh_tab[slot].next_free = fh_free;
        fh_free = slot;
    }
    pthread_mutex_unlock(&fh_mu);
    if (f) fclose(f);
}

void *march_file_open(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    FILE *f = pin_fopen("IO.FileRead", ps->data, "rb");
    if (!f) return mk_err_errno_file(ps->data);
    int64_t h = fh_open(f, 0, 0);
    if (h == 0) { fclose(f); errno = EMFILE; return mk_err_errno_file(ps->data); }
    return mk_ok((void *)(intptr_t)h);
}

/* file_close / csv_close return the `:ok` atom (an i64), matching the
 * typechecker's `Int -> Atom` and the interpreter.  They used to return a
 * heap `Ok(())` Result cell, so a compiled `csv_close(h) == :ok` compared a
 * pointer against an atom (false) and rendered as `:<atom>`.  The "Int"
 * handle is a handle-table entry (fh_open above); closing frees the entry, and
 * a second close finds a stale generation and is a no-op, not a double
 * fclose. */
static int64_t march_atom_of_name(const char *name);

void *march_file_close(void *handle_ptr) {
    fh_close(handle_ptr);
    return (void *)(intptr_t)march_atom_of_name("ok");
}

/* file_read_line / file_read_chunk : Int -> Option(String).
 *
 * Option(String) is NICHE-encoded in compiled March (Some's payload is the
 * value itself, None is raw NULL — see the csv_next_row note in
 * lib/typecheck/typecheck.ml for the same convention), so these MUST return
 * the march_string directly or NULL.  They historically returned mk_ok /
 * mk_err Result cells like the rest of the file family — under the niche
 * read, every return (including the EOF Err) looked like Some(<Result
 * cell>), so a compiled read-to-EOF loop never terminated and any use of
 * the "line" crashed on the misread cell.  Unreachable until try_finally
 * gained a native implementation (nothing fd-based would link), which is
 * why it survived: the interpreter (lib/eval/eval.ml) always had the
 * Some/None contract these now match.  Non-EOF read errors fold into None
 * (end of stream), mirroring the interpreter's End_of_file handling — the
 * Option type has no error channel. */
void *march_file_read_line(void *handle_ptr) {
    FILE *f = fh_lookup(handle_ptr, NULL, NULL);
    if (!f) return NULL;                                   /* None */
    /* getline, not fgets into a fixed buffer: a 4096-byte fgets returned a
     * longer line in pieces (and a line of exactly 4095 bytes followed by a
     * spurious empty one), and strlen cut a line at an embedded NUL. */
    char *buf = NULL;
    size_t cap = 0;
    ssize_t n = getline(&buf, &cap, f);
    if (n < 0) { free(buf); return NULL; }                 /* None: EOF/error */
    size_t len = (size_t)n;
    /* Strip the line terminator: "\n" or "\r\n". */
    if (len > 0 && buf[len-1] == '\n') { buf[--len] = '\0'; }
    if (len > 0 && buf[len-1] == '\r') { buf[--len] = '\0'; }
    void *r = march_string_lit(buf, (int64_t)len);         /* Some(line) */
    free(buf);
    return r;
}

void *march_file_read_chunk(void *handle_ptr, int64_t size) {
    FILE *f = fh_lookup(handle_ptr, NULL, NULL);
    if (!f || size <= 0) return NULL;                      /* None */
    char *buf = (char *)malloc((size_t)size);
    if (!buf) return NULL;                                 /* None */
    size_t n = fread(buf, 1, (size_t)size, f);
    if (n == 0) { free(buf); return NULL; }                /* None: EOF/error */
    void *s = march_string_lit(buf, (int64_t)n);
    free(buf);
    return s;                                              /* Some(chunk) */
}

/* file_open_write(path, mode) : Result(Int, FileError).  Mode 0 truncates,
 * 1 appends; the file is created (0644, less the umask) when missing.  The
 * stream goes into the same handle table as file_open, so file_close and the
 * File.Handle box's FILE release (march_handle.c) close it. */
void *march_file_open_write(void *path_ptr, int64_t mode) {
    march_string *ps = (march_string *)path_ptr;
    FILE *f = pin_fopen("IO.FileWrite", ps->data, mode == 1 ? "ab" : "wb");
    if (!f) return mk_err_errno_file_rw(ps->data);
    int64_t h = fh_open(f, 0, 0);
    if (h == 0) { fclose(f); errno = EMFILE; return mk_err_errno_file_rw(ps->data); }
    return mk_ok((void *)(intptr_t)h);
}

/* file_write_handle(handle, data) : Result((), FileError).  Buffered: the
 * bytes reach the file by the time the stream is closed (fclose flushes),
 * whether by file_close or by the handle box's release. */
void *march_file_write_handle(int64_t handle, void *data_ptr) {
    march_string *ds = (march_string *)data_ptr;
    FILE *f = fh_lookup((void *)(intptr_t)handle, NULL, NULL);
    if (!f) return mk_err_file_cstr(FILEERR_IO_ERROR, "write to a closed file");
    size_t w = fwrite(ds->data, 1, (size_t)ds->len, f);
    if ((int64_t)w != ds->len) return mk_err_errno_io();
    return mk_ok_unit();
}

/* file_seek(handle, offset) : Result(Int, FileError).  Seeks to an absolute
 * offset and returns the new offset. */
void *march_file_seek(int64_t handle, int64_t offset) {
    FILE *f = fh_lookup((void *)(intptr_t)handle, NULL, NULL);
    if (!f) return mk_err_file_cstr(FILEERR_IO_ERROR, "seek on a closed file");
    if (fseeko(f, (off_t)offset, SEEK_SET) != 0) return mk_err_errno_io();
    off_t pos = ftello(f);
    if (pos < 0) return mk_err_errno_io();
    /* An Int in a Result payload is tagged (n<<1)|1, as tcp_connect's fd
     * is (march_http.c): the compiled read untags it.  The file handles
     * above need no tag only because they are even (see fh_encode). */
    return mk_ok((void *)(intptr_t)(((int64_t)pos << 1) | 1));
}

/* file_flush(handle) : Result((), FileError).  Writes a write stream's
 * buffered bytes out, so a failure only the final write reports (ENOSPC,
 * EDQUOT, EFBIG, an NFS error) reaches File.close instead of being lost in
 * the release's fclose.  A read stream has nothing to flush: Ok(()). */
void *march_file_flush(int64_t handle) {
    FILE *f = fh_lookup((void *)(intptr_t)handle, NULL, NULL);
    if (!f) return mk_err_file_cstr(FILEERR_IO_ERROR, "flush of a closed file");
    int acc = fcntl(fileno(f), F_GETFL);
    if (acc != -1 && (acc & O_ACCMODE) == O_RDONLY) return mk_ok_unit();
    if (fflush(f) != 0) return mk_err_errno_io();
    return mk_ok_unit();
}

/* ── Directory builtins ─────────────────────────────────────────────── */

void *march_dir_list(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    int dfd = march_pin_openat("IO.FileRead", ps->data, O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
    DIR *dir = dfd >= 0 ? fdopendir(dfd) : NULL;
    if (!dir) {
        if (dfd >= 0) { int e = errno; close(dfd); errno = e; }
        return mk_err_errno_dir_list(ps->data);
    }
    /* Collect entries into a dynamic array */
    char **names = NULL;
    int n = 0, cap = 0;
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        if (n >= cap) {
            cap = cap ? cap * 2 : 16;
            names = (char **)realloc(names, (size_t)cap * sizeof(char *));
        }
        names[n++] = strdup(ent->d_name);
    }
    closedir(dir);
    void *lst = build_string_list(names, n);
    for (int i = 0; i < n; i++) free(names[i]);
    free(names);
    return mk_ok(lst);
}

/* Exported for runtime/march_file_beneath.c (File.Dir), which builds its
 * Results through the same cells as the file family above. */
int64_t march_fh_register(void *f) { return fh_open((FILE *)f, 0, 0); }
void *march_file_ok(void *value) { return mk_ok(value); }
void *march_file_err(int64_t tag, const char *payload, int64_t len) {
    return mk_err_file((int)tag, march_string_lit(payload, len));
}
void *march_file_string_list(char **names, int64_t n) {
    return build_string_list(names, (int)n);
}

static int mkdir_p(const char *path) {
    char *p = strdup(path);
    for (char *s = p + 1; *s; s++) {
        if (*s == '/') {
            *s = '\0';
            mkdir(p, 0755);
            *s = '/';
        }
    }
    int r = mkdir(p, 0755);
    free(p);
    return r;
}

void *march_dir_mkdir(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    mfp fp;
    if (mfp_open(&fp, "IO.FileWrite", ps->data, MFP_ENTRY) != 0) return mk_err_errno_io();
    int r = mkdirat(fp.dirfd, fp.name, 0755);
    if (r != 0) mfp_fail(&fp);
    mfp_close(&fp);
    if (r != 0 && errno != EEXIST) return mk_err_errno_io();
    return mk_ok_unit();
}

void *march_dir_mkdir_p(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    if (march_auth_pin_hook != NULL) {
        int refused = 0;
        char *real = march_auth_pin_hook("IO.FileWrite", ps->data, 0, &refused);
        if (real != NULL) {
            int r = march_pin_mkdir_p(real, 0755);
            free(real);
            if (r < 0) { errno = pin_errno(-r); return mk_err_errno_io(); }
            return mk_ok_unit();
        }
        if (refused) { errno = EACCES; return mk_err_errno_io(); }
    }
    if (mkdir_p(ps->data) != 0 && errno != EEXIST) return mk_err_errno_io();
    return mk_ok_unit();
}

void *march_dir_rmdir(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    mfp fp;
    if (mfp_open(&fp, "IO.FileWrite", ps->data, MFP_ENTRY) != 0) return mk_err_errno_rmdir(ps->data);
    int r = unlinkat(fp.dirfd, fp.name, AT_REMOVEDIR);
    if (r != 0) mfp_fail(&fp);
    mfp_close(&fp);
    if (r != 0) return mk_err_errno_rmdir(ps->data);
    return mk_ok_unit();
}

/* Remove [name] beneath [at] (AT_FDCWD: a path) and everything under it,
 * never following a symbolic link: a link is removed, not what it points at.
 * Children are reached through the directory's fd, not by re-walking a path. */
static int rm_rf_at(int at, const char *name) {
    struct stat st;
    if (fstatat(at, name, &st, AT_SYMLINK_NOFOLLOW) != 0) return -1;
    if (!S_ISDIR(st.st_mode)) return unlinkat(at, name, 0);
    int fd = openat(at, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return -1;
    DIR *dir = fdopendir(fd);
    if (!dir) { int e = errno; close(fd); errno = e; return -1; }
    struct dirent *ent;
    while ((ent = readdir(dir)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        rm_rf_at(dirfd(dir), ent->d_name);
    }
    closedir(dir);
    return unlinkat(at, name, AT_REMOVEDIR);
}

void *march_dir_rm_rf(void *path_ptr) {
    march_string *ps = (march_string *)path_ptr;
    mfp fp;
    if (mfp_open(&fp, "IO.FileWrite", ps->data, MFP_ENTRY) != 0) return mk_err_errno_io();
    int r = rm_rf_at(fp.dirfd, fp.name);
    if (r != 0) mfp_fail(&fp);
    mfp_close(&fp);
    if (r != 0) return mk_err_errno_io();
    return mk_ok_unit();
}

/* ── Process builtins ──────────────────────────────────────────────── */

static int    g_argc = 0;
static char **g_argv = NULL;

void march_process_argv_init(int argc, char **argv) {
    g_argc = argc;
    g_argv = argv;
    /* Register GC trace flush once — safe to call multiple times (atexit dedup). */
    if (gc_trace_on()) atexit(gc_trace_atexit);
}

/* Returns List(String) of argv entries. */
void *march_process_argv(void) {
    void *list = make_nil();
    for (int i = g_argc - 1; i >= 0; i--) {
        void *s = march_string_lit(g_argv[i], (int64_t)strlen(g_argv[i]));
        list = make_cons(s, list);
    }
    return list;
}

/* ── Process builtins ──────────────────────────────────────────────── */

/* process_env(name) → Option(String) */
void *march_process_env(void *name_obj) {
    march_string *s = (march_string *)name_obj;
    char key[4096];
    size_t klen = s->len < (int64_t)sizeof(key) - 1 ? (size_t)s->len : sizeof(key) - 1;
    memcpy(key, s->data, klen);
    key[klen] = '\0';
    char *val = getenv(key);
    if (val == NULL) {
        return make_none();
    }
    void *str = march_string_lit(val, (int64_t)strlen(val));
    return make_some_ptr(str);
}

/* process_set_env(name, value) → Unit (returns i64 0) */
int64_t march_process_set_env(void *name_obj, void *value_obj) {
    march_string *n = (march_string *)name_obj;
    march_string *v = (march_string *)value_obj;
    char key[4096], val[65536];
    size_t kl = n->len < (int64_t)sizeof(key)-1 ? (size_t)n->len : sizeof(key)-1;
    size_t vl = v->len < (int64_t)sizeof(val)-1 ? (size_t)v->len : sizeof(val)-1;
    memcpy(key, n->data, kl); key[kl] = '\0';
    memcpy(val, v->data, vl); val[vl] = '\0';
    setenv(key, val, 1);
    return 0; /* Unit = i64 0 */
}

/* process_cwd() → String */
void *march_process_cwd(void) {
    char buf[4096];
    if (getcwd(buf, sizeof(buf)) == NULL) {
        return march_string_lit("", 0);
    }
    return march_string_lit(buf, (int64_t)strlen(buf));
}

/* process_exit(code) → Unit */
int64_t march_process_exit(int64_t code) {
    exit((int)code);
    return 0; /* unreachable */
}

/* process_pid() → Int */
int64_t march_process_pid(void) {
    return (int64_t)getpid();
}

/* march_dns_resolve(host) → Result(List(String), String).  Borrows host.

   Contract (shared with the interpreter's dns_resolve in
   lib/eval/eval_builtins.ml, and documented on stdlib/dns.march):
     - IPv4 only.  Every tcp_connect / http path in both backends opens an
       AF_INET socket, so an IPv6 answer would be an address nothing can dial.
     - One entry per ADDRESS, in resolver order: SOCK_STREAM pins one addrinfo
       per address, and any address the resolver repeats is dropped.
     - "cannot resolve <host>" when the host has no IPv4 address (Dns.resolve
       reads that prefix as NotFound); any other resolver failure (EAI_AGAIN,
       EAI_FAIL, ...) is passed through as gai_strerror's text. */
void *march_dns_resolve(void *host_ptr) {
    march_string *hs = (march_string *)host_ptr;
    char hostname[1024];
    size_t copy_len = (size_t)hs->len < sizeof(hostname) - 1 ? (size_t)hs->len : sizeof(hostname) - 1;
    memcpy(hostname, hs->data, copy_len);
    hostname[copy_len] = '\0';

    char not_found[1100];
    snprintf(not_found, sizeof(not_found), "cannot resolve %s", hostname);

    struct addrinfo hints, *res, *rp;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family   = AF_INET;
    hints.ai_socktype = SOCK_STREAM;

    int rc = getaddrinfo(hostname, NULL, &hints, &res);
    if (rc != 0) {
        int no_address = rc == EAI_NONAME || rc == EAI_FAMILY
#ifdef EAI_NODATA
            || rc == EAI_NODATA
#endif
#ifdef EAI_ADDRFAMILY
            || rc == EAI_ADDRFAMILY
#endif
            ;
        return mk_err_cstr(no_address ? not_found : gai_strerror(rc));
    }

    /* Collect unique IPv4 strings, in resolver order. */
    char addrs[64][INET_ADDRSTRLEN];
    int n = 0;
    for (rp = res; rp != NULL && n < 64; rp = rp->ai_next) {
        if (rp->ai_family != AF_INET) continue;
        char buf[INET_ADDRSTRLEN];
        if (!inet_ntop(AF_INET, &((struct sockaddr_in *)rp->ai_addr)->sin_addr,
                       buf, sizeof(buf))) continue;
        int dup = 0;
        for (int i = 0; i < n; i++) if (strcmp(addrs[i], buf) == 0) { dup = 1; break; }
        if (!dup) { memcpy(addrs[n], buf, sizeof(buf)); n++; }
    }
    freeaddrinfo(res);
    if (n == 0) return mk_err_cstr(not_found);

    char *ptrs[64];
    for (int i = 0; i < n; i++) ptrs[i] = addrs[i];
    void *list = build_string_list(ptrs, n);
    return mk_ok(list);
}

/* ── Child-process spawning (posix_spawnp) ──────────────────────────────

   Every Process.* builtin that starts a child goes through spawn_child.
   It used to fork() and then close/dup2/execvp in the child.  In a
   multi-threaded process only async-signal-safe calls are allowed between
   fork and exec (execvp's PATH search is not one of them), and under TSAN on
   Darwin each fork cost ~0.4 s and could deadlock in TSAN's fork interceptor
   against a thread inside snprintf.  posix_spawnp has none of those
   problems and is faster in every build.

   It also changes what a missing or unexecutable program looks like: the
   exec failure comes back as posix_spawnp's return value, and the builtin
   returns Err("cannot execute <cmd>: <strerror>").  Before, the fork
   succeeded and the caller got Ok with exit code 127.  The interpreter
   (lib/eval/eval_builtins.ml) reports the same Err.

   The child gets a clean signal state: an empty signal mask and every
   signal at its default disposition.  The runtime uses SIGUSR1 for
   preemption and some threads block it; a forked child inherited the
   calling thread's mask and any SIG_IGN, which exec keeps.

   The child inherits the parent's working directory and current environ
   (Process.set_env is visible to it), as it did under fork.  The Process API
   has no per-child cwd or environment, so no chdir file action is needed.
   On Darwin a child inherits only its stdin/stdout/stderr; a descriptor
   the parent opened without close-on-exec no longer leaks into it.
   specs/progress/2026-10-12-process-spawn-posix-spawn.md */
#include <spawn.h>
#ifdef __APPLE__
#include <crt_externs.h>
#define MARCH_ENVIRON (*_NSGetEnviron())
#else
extern char **environ;
#define MARCH_ENVIRON environ
#endif

#if defined(__linux__)
/* glibc declares pipe2 only under _GNU_SOURCE, which the runtime does not
   define; glibc (>= 2.9) and musl both provide it. */
extern int pipe2(int pipefd[2], int flags);
#endif

/* Move [fd] to a descriptor >= 3 (close-on-exec), so a dup2 file action
   onto 0/1/2 is never a same-fd no-op that would leave FD_CLOEXEC set. */
static int spawn_fd_above_stdio(int fd) {
    if (fd > STDERR_FILENO) return fd;
    int nfd = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
    if (nfd < 0) return -1;
    close(fd);
    return nfd;
}

/* pipe() whose two ends are close-on-exec and above stdio.  0 or -1.
   On Linux pipe2 sets the flag atomically, so a child another thread spawns
   meanwhile never inherits these ends (a child holding another child's
   stdin write end keeps it from ever seeing EOF).  Darwin has no pipe2;
   there spawn_child uses POSIX_SPAWN_CLOEXEC_DEFAULT, so the window between
   pipe() and the fcntl leaks nothing into our children either. */
static int spawn_pipe_cloexec(int p[2]) {
    int rc;
#if defined(__linux__)
    rc = pipe2(p, O_CLOEXEC);
#else
    rc = pipe(p);
    if (rc == 0) {
        fcntl(p[0], F_SETFD, FD_CLOEXEC);
        fcntl(p[1], F_SETFD, FD_CLOEXEC);
    }
#endif
    if (rc != 0) return -1;
    int a = spawn_fd_above_stdio(p[0]);
    int b = spawn_fd_above_stdio(p[1]);
    if (a < 0 || b < 0) {
        if (a >= 0) close(a); else close(p[0]);
        if (b >= 0) close(b); else close(p[1]);
        return -1;
    }
    p[0] = a; p[1] = b;
    return 0;
}

/* argv for [cmd] + the March List(String) [args]; free with spawn_argv_free. */
static char **spawn_argv_build(march_string *cmd_s, void *args_list) {
    int extra = 0;
    void *tmp = args_list;
    while (((march_hdr *)tmp)->tag == 1) { extra++; tmp = MARCH_FIELD_PTR(tmp, 1); }
    char **argv = (char **)calloc((size_t)extra + 2, sizeof(char *));
    argv[0] = (char *)malloc((size_t)cmd_s->len + 1);
    memcpy(argv[0], cmd_s->data, (size_t)cmd_s->len);
    argv[0][cmd_s->len] = '\0';
    int i = 1;
    tmp = args_list;
    while (((march_hdr *)tmp)->tag == 1) {
        march_string *a = (march_string *)MARCH_FIELD_PTR(tmp, 0);
        argv[i] = (char *)malloc((size_t)a->len + 1);
        memcpy(argv[i], a->data, (size_t)a->len);
        argv[i][a->len] = '\0';
        i++;
        tmp = MARCH_FIELD_PTR(tmp, 1);
    }
    argv[i] = NULL;
    return argv;
}

static void spawn_argv_free(char **argv) {
    for (int j = 0; argv[j]; j++) free(argv[j]);
    free(argv);
}

/* The PATH entry [cmd] would run from (malloc'd), or NULL when [cmd] has no
   '/' and no PATH directory holds an executable regular file of that name.
   A [cmd] containing '/' is returned as is.  Searching here instead of
   letting posix_spawnp do it matters on Darwin: libc's posix_spawnp makes
   one posix_spawn SYSCALL per PATH entry until one succeeds, a whole failed
   process creation each (measured with a 28-entry PATH, /usr/bin 15th: 300
   spawns of `true` took 11-13 s against fork+execvp's 6-8 s under the same
   load); access() per entry is a stat. */
static char *spawn_resolve_path(const char *cmd) {
    if (strchr(cmd, '/')) return strdup(cmd);
    if (cmd[0] == '\0') return NULL;
    const char *path = getenv("PATH");
    if (!path || !*path) path = "/usr/bin:/bin";
    size_t clen = strlen(cmd);
    const char *p = path;
    for (;;) {
        const char *end = strchr(p, ':');
        size_t dlen = end ? (size_t)(end - p) : strlen(p);
        /* An empty entry means the current directory. */
        char *cand = (char *)malloc(dlen + clen + 3);
        if (!cand) return NULL;
        if (dlen == 0) { cand[0] = '.'; dlen = 1; }
        else memcpy(cand, p, dlen);
        cand[dlen] = '/';
        memcpy(cand + dlen + 1, cmd, clen + 1);
        struct stat st;
        if (stat(cand, &st) == 0 && S_ISREG(st.st_mode)
            && access(cand, X_OK) == 0)
            return cand;
        free(cand);
        if (!end) return NULL;
        p = end + 1;
    }
}

/* Start argv[0] (searched in PATH) with [in_fd]/[out_fd]/[err_fd] as its
   stdin/stdout/stderr (-1 = inherit the parent's).  The given fds are all
   close-on-exec and above stdio (spawn_pipe_cloexec), so the dup2 actions
   are the only way they reach the child and every other pipe end is closed
   by exec.  On Darwin, POSIX_SPAWN_CLOEXEC_DEFAULT closes every descriptor
   the file actions do not name, so the stdio a child keeps from the parent
   is named with addinherit_np.  (A first version serialised pipe creation
   against spawns with a pthread_rwlock instead; with 8 tasks spawning at 14
   schedulers it deadlocked in 17 of 20 runs, all spawners stuck before
   posix_spawnp returned.)  Returns 0 and sets *pid, or an errno value. */
static int spawn_child(char **argv, int in_fd, int out_fd, int err_fd,
                       pid_t *pid) {
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    int rc = posix_spawn_file_actions_init(&fa);
    if (rc != 0) return rc;
    rc = posix_spawnattr_init(&attr);
    if (rc != 0) { posix_spawn_file_actions_destroy(&fa); return rc; }
    if (in_fd  >= 0 && rc == 0) rc = posix_spawn_file_actions_adddup2(&fa, in_fd,  STDIN_FILENO);
    if (out_fd >= 0 && rc == 0) rc = posix_spawn_file_actions_adddup2(&fa, out_fd, STDOUT_FILENO);
    if (err_fd >= 0 && rc == 0) rc = posix_spawn_file_actions_adddup2(&fa, err_fd, STDERR_FILENO);
    short flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF;
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
    const int stdio_fd[3] = { in_fd, out_fd, err_fd };
    for (int k = 0; k < 3 && rc == 0; k++)
        if (stdio_fd[k] < 0 && fcntl(k, F_GETFD) != -1)
            rc = posix_spawn_file_actions_addinherit_np(&fa, k);
#endif
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    if (rc == 0) rc = posix_spawnattr_setsigmask(&attr, &none);
    if (rc == 0) rc = posix_spawnattr_setsigdefault(&attr, &all);
    if (rc == 0) rc = posix_spawnattr_setflags(&attr, flags);
    if (rc == 0) {
        char *path = spawn_resolve_path(argv[0]);
        if (path) {
            rc = posix_spawn(pid, path, &fa, &attr, argv, MARCH_ENVIRON);
            free(path);
        } else {
            /* Nothing executable found: posix_spawnp reports the errno
               execvp would have (ENOENT, EACCES, ...). */
            rc = posix_spawnp(pid, argv[0], &fa, &attr, argv, MARCH_ENVIRON);
        }
    }
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&fa);
    return rc;
}

/* Err("cannot execute <cmd>: <strerror(err)>") */
static void *spawn_err(const char *cmd, int err) {
    char msg[1200];
    snprintf(msg, sizeof(msg), "cannot execute %s: %s", cmd, strerror(err));
    return mk_err_cstr(msg);
}

/* process_spawn_sync(command, args) → Result(ProcessResult, String)
   ProcessResult = ProcessResult(Int, String, String) (exit_code, stdout, stderr)
   Err when the pipes cannot be made or the command cannot be executed. */
static void live_proc_reap_sweep(void);

void *march_process_spawn_sync(void *cmd_obj, void *args_list) {
    live_proc_reap_sweep();
    char **argv = spawn_argv_build((march_string *)cmd_obj, args_list);
    int stdout_pipe[2], stderr_pipe[2];
    if (spawn_pipe_cloexec(stdout_pipe) != 0) {
        spawn_argv_free(argv);
        return mk_err_cstr("pipe failed");
    }
    if (spawn_pipe_cloexec(stderr_pipe) != 0) {
        close(stdout_pipe[0]); close(stdout_pipe[1]);
        spawn_argv_free(argv);
        return mk_err_cstr("pipe failed");
    }
    pid_t pid = -1;
    int rc = spawn_child(argv, -1, stdout_pipe[1], stderr_pipe[1], &pid);
    close(stdout_pipe[1]); close(stderr_pipe[1]);
    if (rc != 0) {
        close(stdout_pipe[0]); close(stderr_pipe[0]);
        void *err = spawn_err(argv[0], rc);
        spawn_argv_free(argv);
        return err;
    }
    spawn_argv_free(argv);
    /* Read stdout and stderr */
    char out_buf[65536]; size_t out_len = 0;
    char err_buf[16384]; size_t err_len = 0;
    ssize_t nr;
    while (out_len < sizeof(out_buf) &&
           (nr = read(stdout_pipe[0], out_buf + out_len, sizeof(out_buf) - out_len)) > 0)
        out_len += (size_t)nr;
    while (err_len < sizeof(err_buf) &&
           (nr = read(stderr_pipe[0], err_buf + err_len, sizeof(err_buf) - err_len)) > 0)
        err_len += (size_t)nr;
    close(stdout_pipe[0]); close(stderr_pipe[0]);
    int status = 0;
    waitpid(pid, &status, 0);
    int exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    /* Build ProcessResult(exit_code, stdout, stderr): tag=0, 3 fields */
    void *out_str = march_string_lit(out_buf, (int64_t)out_len);
    void *err_str = march_string_lit(err_buf, (int64_t)err_len);
    void *pr = march_alloc(16 + 24); /* header(16) + 3 fields * 8 */
    MARCH_FIELD(pr, 0) = exit_code;
    MARCH_FIELD(pr, 1) = (int64_t)out_str;
    MARCH_FIELD(pr, 2) = (int64_t)err_str;
    return mk_ok(pr);
}

/* process_spawn_inherit(command, args) → Result(ProcessResult, String)
   The child's stdin, stdout and stderr are this process's own, so what it
   prints appears as it is printed and it sees a terminal when this process
   does.  ProcessResult(code, "", ""): the exit code, or 128 + n for a child
   that signal n ended, as a shell reports it.  Everything this process has
   buffered on stdio is written out first, so the child's output follows it. */
void *march_process_spawn_inherit(void *cmd_obj, void *args_list) {
    live_proc_reap_sweep();
    char **argv = spawn_argv_build((march_string *)cmd_obj, args_list);
    fflush(NULL);
    pid_t pid = -1;
    int rc = spawn_child(argv, -1, -1, -1, &pid);
    if (rc != 0) {
        void *err = spawn_err(argv[0], rc);
        spawn_argv_free(argv);
        return err;
    }
    spawn_argv_free(argv);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) { }
    int exit_code = WIFEXITED(status) ? WEXITSTATUS(status)
                  : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : -1;
    void *pr = march_alloc(16 + 24);
    MARCH_FIELD(pr, 0) = exit_code;
    MARCH_FIELD(pr, 1) = (int64_t)march_string_lit("", 0);
    MARCH_FIELD(pr, 2) = (int64_t)march_string_lit("", 0);
    return mk_ok(pr);
}

/* process_spawn_lines(command, args) → Result(String, String)

   Returns Ok(stdout) — the whole captured stdout as ONE String; Process.run_stream
   splits it into a Seq(String) in March.  The interpreter returns the same
   shape.  [march_process_spawn_sync] hands back a fresh Ok(ProcessResult(code,
   stdout, stderr)) that this function owns.  march_decrc is SHALLOW (it frees
   the cell and never walks the fields), so the intermediate objects are
   released by hand: the stderr String, the ProcessResult cell and the outer Ok
   cell.  The stdout String is not released; its one reference MOVES from the
   ProcessResult into the Ok returned here.  Before this the three objects
   leaked per call and the returned Ok aliased a String it did not own. */
void *march_process_spawn_lines(void *cmd_obj, void *args_list) {
    void *result = march_process_spawn_sync(cmd_obj, args_list);
    if (((march_hdr *)result)->tag == 0) {
        void *pr = MARCH_FIELD_PTR(result, 0);
        void *out_str = MARCH_FIELD_PTR(pr, 1);
        void *err_str = MARCH_FIELD_PTR(pr, 2);
        march_decrc(err_str);
        march_decrc(pr);      /* shallow: out_str's reference is not touched */
        march_decrc(result);  /* shallow: pr is already released above */
        return mk_ok(out_str);
    }
    return result; /* Err case: pass through */
}

/* ── Async process management ───────────────────────────────────────── */

/* Registry of live child processes started by process_spawn_async.

   A LiveProcess(pid, handle) names its slot by [handle] =
   (generation << LIVE_PROC_SLOT_BITS) | slot.  Every allocation of a slot
   bumps its generation, so a handle kept after wait_proc (or copied before
   it) fails the generation check instead of addressing the slot's next
   owner.

   All slot bookkeeping is under [live_proc_mu]; the blocking I/O itself
   (fgets, fwrite) runs outside it.  A reader or writer marks its stream
   busy while it uses the FILE*, and wait_proc only closes a stream nobody
   is using; a busy stream is closed by its user on the way out.  A slot
   becomes free (reusable) only once both streams are closed, so no slot is
   handed out while a previous owner can still touch its FILE*s.

   Slots are heap-allocated and never freed or moved, so a pointer taken
   under the lock stays valid after it is released; the pointer array
   grows on demand (previously a fixed ring of 64 whose 65th spawn
   silently closed slot 0's pipes). */
#define LIVE_PROC_SLOT_BITS 20
#define LIVE_PROC_SLOT_MASK ((1 << LIVE_PROC_SLOT_BITS) - 1)
typedef struct {
    int      used;       /* allocated to a process, not yet fully released */
    int      closing;    /* wait_proc ran; close each stream when idle */
    int      rbusy;      /* threads inside a read on [fp] */
    int      wbusy;      /* threads inside a write on [write_fp] */
    uint32_t gen;        /* bumped on every allocation */
    pid_t    pid;
    FILE    *fp;         /* child's stdout (we read) */
    FILE    *write_fp;   /* child's stdin (we write) */
} live_proc_slot;
static pthread_mutex_t  live_proc_mu = PTHREAD_MUTEX_INITIALIZER;
static live_proc_slot **live_proc_slots = NULL;
static int              live_proc_len = 0;   /* slots allocated so far */
static int              live_proc_cap = 0;   /* capacity of live_proc_slots */

/* Close whichever streams of a closing slot nobody is using; free the slot
   once both are closed.  Caller holds live_proc_mu. */
static void live_proc_settle_locked(live_proc_slot *s) {
    if (!s->closing) return;
    if (s->rbusy == 0 && s->fp)       { fclose(s->fp);       s->fp = NULL; }
    if (s->wbusy == 0 && s->write_fp) { fclose(s->write_fp); s->write_fp = NULL; }
    if (!s->fp && !s->write_fp) { s->used = 0; s->closing = 0; }
}

/* The slot a handle names, if the handle is current.  Caller holds the lock. */
static live_proc_slot *live_proc_lookup_locked(int64_t handle) {
    if (handle < 0) return NULL;
    int64_t idx = handle & LIVE_PROC_SLOT_MASK;
    uint32_t gen = (uint32_t)(handle >> LIVE_PROC_SLOT_BITS);
    if (idx >= live_proc_len) return NULL;
    live_proc_slot *s = live_proc_slots[idx];
    if (!s->used || s->closing || s->gen != gen) return NULL;
    return s;
}

/* Take a free slot for [pid] and its streams.  Returns the handle, or -1
   when the table cannot grow (the caller closes the streams). */
static int64_t live_proc_register(pid_t pid, FILE *fp, FILE *write_fp) {
    pthread_mutex_lock(&live_proc_mu);
    int idx = -1;
    for (int k = 0; k < live_proc_len; k++)
        if (!live_proc_slots[k]->used) { idx = k; break; }
    if (idx < 0) {
        if (live_proc_len > LIVE_PROC_SLOT_MASK) {
            pthread_mutex_unlock(&live_proc_mu);
            return -1;
        }
        if (live_proc_len == live_proc_cap) {
            int ncap = live_proc_cap ? live_proc_cap * 2 : 64;
            live_proc_slot **ns = (live_proc_slot **)realloc(
                live_proc_slots, (size_t)ncap * sizeof(*ns));
            if (!ns) { pthread_mutex_unlock(&live_proc_mu); return -1; }
            live_proc_slots = ns;
            live_proc_cap = ncap;
        }
        live_proc_slot *s = (live_proc_slot *)calloc(1, sizeof(*s));
        if (!s) { pthread_mutex_unlock(&live_proc_mu); return -1; }
        idx = live_proc_len++;
        live_proc_slots[idx] = s;
    }
    live_proc_slot *s = live_proc_slots[idx];
    s->gen++;
    s->used = 1; s->closing = 0; s->rbusy = 0; s->wbusy = 0;
    s->pid = pid; s->fp = fp; s->write_fp = write_fp;
    int64_t handle = ((int64_t)s->gen << LIVE_PROC_SLOT_BITS) | idx;
    pthread_mutex_unlock(&live_proc_mu);
    return handle;
}

/* process_spawn_async(command, args) → Result(LiveProcess(pid,id), String)
   Err when the pipes cannot be made or the command cannot be executed. */
void *march_process_spawn_async(void *cmd_obj, void *args_list) {
    live_proc_reap_sweep();
    char **argv = spawn_argv_build((march_string *)cmd_obj, args_list);
    /* Pipes for stdin (write) and stdout (read).  Both ends are
       close-on-exec from creation: the parent's ends must not leak into
       later children (a child that inherits another child's stdin write end
       keeps that child from ever seeing EOF); the child's ends reach it only
       through spawn_child's dup2 onto 0/1. */
    int stdin_pfd[2], stdout_pfd[2];
    if (spawn_pipe_cloexec(stdin_pfd) != 0) {
        spawn_argv_free(argv);
        return mk_err_cstr("pipe failed (stdin)");
    }
    if (spawn_pipe_cloexec(stdout_pfd) != 0) {
        close(stdin_pfd[0]); close(stdin_pfd[1]);
        spawn_argv_free(argv);
        return mk_err_cstr("pipe failed (stdout)");
    }
    pid_t pid = -1;
    int rc = spawn_child(argv, stdin_pfd[0], stdout_pfd[1], -1, &pid);
    close(stdin_pfd[0]);   /* parent closes read end of stdin pipe */
    close(stdout_pfd[1]);  /* parent closes write end of stdout pipe */
    if (rc != 0) {
        close(stdin_pfd[1]); close(stdout_pfd[0]);
        void *err = spawn_err(argv[0], rc);
        spawn_argv_free(argv);
        return err;
    }
    spawn_argv_free(argv);
    FILE *rfp = fdopen(stdout_pfd[0], "r");
    FILE *wfp = fdopen(stdin_pfd[1],  "w");
    int64_t handle = (rfp && wfp) ? live_proc_register(pid, rfp, wfp) : -1;
    if (handle < 0) {
        if (rfp) fclose(rfp); else close(stdout_pfd[0]);
        if (wfp) fclose(wfp); else close(stdin_pfd[1]);
        kill(pid, SIGTERM);
        waitpid(pid, NULL, 0);
        return mk_err_cstr("too many live processes");
    }
    /* Build LiveProcess(pid, handle): tag=0, 2 int64 fields */
    void *lp = march_alloc(16 + 16);
    MARCH_FIELD(lp, 0) = (int64_t)pid;
    MARCH_FIELD(lp, 1) = handle;
    return mk_ok(lp);
}

/* process_read_line(lp) → Option(String) */
void *march_process_read_line(void *lp_obj) {
    int64_t handle = MARCH_FIELD(lp_obj, 1);
    pthread_mutex_lock(&live_proc_mu);
    live_proc_slot *s = live_proc_lookup_locked(handle);
    FILE *fp = s ? s->fp : NULL;
    if (fp) s->rbusy++;
    pthread_mutex_unlock(&live_proc_mu);
    if (!fp) return make_none();
    /* getline, not a fixed buffer: fgets into 4096 bytes returned a longer
     * line as several "lines", none marked as cut.  The interpreter's
     * input_line reads whole lines too. */
    char *line = NULL; size_t cap = 0;
    ssize_t n = getline(&line, &cap, fp);
    pthread_mutex_lock(&live_proc_mu);
    s->rbusy--;
    live_proc_settle_locked(s);
    pthread_mutex_unlock(&live_proc_mu);
    if (n < 0) { free(line); return make_none(); }
    size_t len = (size_t)n;
    if (len > 0 && line[len-1] == '\n') len--;  /* strip newline */
    void *r = make_some_ptr(march_string_lit(line, (int64_t)len));
    free(line);
    return r;
}

/* process_write(lp, data) → () — write raw bytes to the process's stdin */
int64_t march_process_write(void *lp_obj, void *data_obj) {
    int64_t handle = MARCH_FIELD(lp_obj, 1);
    pthread_mutex_lock(&live_proc_mu);
    live_proc_slot *s = live_proc_lookup_locked(handle);
    FILE *wfp = s ? s->write_fp : NULL;
    if (wfp) s->wbusy++;
    pthread_mutex_unlock(&live_proc_mu);
    if (!wfp) return 0;
    march_string *str = (march_string *)data_obj;
    fwrite(str->data, 1, (size_t)str->len, wfp);
    fflush(wfp);
    pthread_mutex_lock(&live_proc_mu);
    s->wbusy--;
    live_proc_settle_locked(s);
    pthread_mutex_unlock(&live_proc_mu);
    return 0;
}

/* process_kill_proc(lp) → () */
/* Signal only while the slot is live and not closing, under live_proc_mu:
   wait_proc marks the slot closing before it reaps, so a kill racing a
   wait_proc on another task can never reach a reaped (and possibly reused)
   pid (final review M5 of ocap phase 2b). */
int64_t march_process_kill_proc(void *lp_obj) {
    int64_t pid = MARCH_FIELD(lp_obj, 0);
    int64_t handle = MARCH_FIELD(lp_obj, 1);
    pthread_mutex_lock(&live_proc_mu);
    live_proc_slot *s = live_proc_lookup_locked(handle);
    if (s && (int64_t)s->pid == pid) kill((pid_t)pid, SIGTERM);
    pthread_mutex_unlock(&live_proc_mu);
    return 0;
}

/* Mark the slot a handle names closing and settle it: its streams close now
   (or when the reader/writer inside one leaves) and the slot is freed once
   both are.  Returns the slot's pid, or -1 for a stale or already-released
   handle (a no-op).  Neither waits for nor signals the child: the callers
   (process_wait_proc, march_process_release_handle) decide that. */
static pid_t live_proc_close_slot(int64_t handle) {
    pid_t pid = -1;
    pthread_mutex_lock(&live_proc_mu);
    live_proc_slot *s = live_proc_lookup_locked(handle);
    if (s) {
        pid = s->pid;
        s->closing = 1;
        live_proc_settle_locked(s);
    }
    pthread_mutex_unlock(&live_proc_mu);
    return pid;
}

void march_process_release_slot(int64_t handle) {
    (void)live_proc_close_slot(handle);
}

/* True once [pid] is reaped (or is not our child any more); false while it
   is still running.  waitpid WNOHANG, retried on EINTR (as the sweep keeps
   an interrupted pid), so an interrupted call never counts as "exited". */
static int live_proc_reaped_nohang(pid_t pid) {
    for (;;) {
        pid_t r = waitpid(pid, NULL, WNOHANG);
        if (r == 0) return 0;
        if (r < 0 && errno == EINTR) continue;
        return 1;
    }
}

/* Children whose Process box was dropped (or closed) without wait_proc and
   that had not exited by then.  A child is ours to reap until we reap it, so
   its pid cannot be reused meanwhile; the next spawn or release reaps the
   ones that have exited since (waitpid WNOHANG, never blocking), so a dropped
   child does not stay a zombie for the life of the program.  Its own lock:
   the sweep never runs under live_proc_mu. */
static pthread_mutex_t live_proc_reap_mu = PTHREAD_MUTEX_INITIALIZER;
static pid_t          *live_proc_reap = NULL;
static int             live_proc_reap_len = 0;
static int             live_proc_reap_cap = 0;

static void live_proc_reap_sweep(void) {
    pthread_mutex_lock(&live_proc_reap_mu);
    int keep = 0;
    for (int k = 0; k < live_proc_reap_len; k++) {
        pid_t r = waitpid(live_proc_reap[k], NULL, WNOHANG);
        if (r == 0 || (r < 0 && errno == EINTR))
            live_proc_reap[keep++] = live_proc_reap[k];   /* still running */
    }
    live_proc_reap_len = keep;
    pthread_mutex_unlock(&live_proc_reap_mu);
}

static void live_proc_reap_later(pid_t pid) {
    pthread_mutex_lock(&live_proc_reap_mu);
    if (live_proc_reap_len == live_proc_reap_cap) {
        int ncap = live_proc_reap_cap ? live_proc_reap_cap * 2 : 16;
        pid_t *n = (pid_t *)realloc(live_proc_reap, (size_t)ncap * sizeof(*n));
        if (!n) { pthread_mutex_unlock(&live_proc_reap_mu); return; }  /* stays a zombie */
        live_proc_reap = n;
        live_proc_reap_cap = ncap;
    }
    live_proc_reap[live_proc_reap_len++] = pid;
    pthread_mutex_unlock(&live_proc_reap_mu);
}

/* The release of a Process handle box (march_handle.c, kind PROCESS) whose
   child was never waited on: close its streams as wait_proc does, then make
   sure the child neither keeps running nor stays a zombie, without blocking.
   A child still running is sent SIGTERM (as process_kill_proc) and, if it is
   still running right after, SIGKILL; one that has not exited even then is
   reaped by a later sweep (the next spawn or release).  A handle wait_proc
   already released names no live slot: nothing to do (its pid may since
   belong to another process, so it is never signalled). */
void march_process_release_handle(int64_t handle) {
    pid_t pid = live_proc_close_slot(handle);
    if (pid > 0 && !live_proc_reaped_nohang(pid)) {
        kill(pid, SIGTERM);
        if (!live_proc_reaped_nohang(pid)) {
            kill(pid, SIGKILL);
            if (!live_proc_reaped_nohang(pid)) live_proc_reap_later(pid);
        }
    }
    live_proc_reap_sweep();
}

/* process_wait_proc(lp) → Int.  Closes the streams (a stream a reader or
   writer is still inside is closed when it leaves) and releases the slot;
   the handle is stale afterwards.  Returns the exit status (0..255), -1 for
   a child that did not exit normally (killed by a signal), or
   MARCH_PROCESS_NO_CHILD (-1000, outside both ranges) when waitpid fails:
   the child was already reaped, by a wait_proc that raced this one.
   Process.wait_proc maps that to Err(Closed). */
#define MARCH_PROCESS_NO_CHILD (-1000)
int64_t march_process_wait_proc(void *lp_obj) {
    int64_t pid    = MARCH_FIELD(lp_obj, 0);
    int64_t handle = MARCH_FIELD(lp_obj, 1);
    (void)live_proc_close_slot(handle);
    int status = 0;
    pid_t r;
    do { r = waitpid((pid_t)pid, &status, 0); } while (r < 0 && errno == EINTR);
    if (r < 0) return MARCH_PROCESS_NO_CHILD;
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

/* ── CSV builtins ───────────────────────────────────────────────────── */

/* CSV handle: heap object with fields:
   [0] = FILE* (as int64_t)
   [1] = delimiter char code (int64_t)
   [2] = mode (0=simple, 1=rfc4180) */
typedef struct {
    FILE *f;
    char delim;
    int rfc4180;
} csv_handle;

static void *csv_row_result(void *fields_list) {
    /* csv_next_row's March return type is the niche-shaped ADT
       `CsvRow = CsvEof | Row(List(String))`: one nullary ctor + one
       single-field ctor, whose payload (List(String)) is heap-pointer-shaped
       and therefore niche-safe (see Repr.niche_repr_of_concrete / rc_types).
       The compiler represents this WITHOUT a wrapper box: CsvEof = NULL,
       Row(fields) = the fields-list pointer itself. A separate `march_alloc`
       wrapper here (as an earlier version of this function did) doesn't
       match that representation: the compiled match's non-null branch binds
       the scrutinee pointer directly as the payload, so a wrapper box got
       bound as `fields` instead of the actual list, and Perceus/FBIP treat
       the scrutinee as owning no allocation of its own (niche values have no
       separate header), corrupting the wrapper's memory once it's dec_rc'd. */
    return fields_list;
}

/* Parse one CSV row from f according to delimiter/mode.
   Returns an array of *out_n March Strings, or NULL at EOF.

   The same state machine as the interpreter's csv_scan_row
   (lib/eval/eval_net.ml), so both modes read the same rows: in RFC 4180
   mode a `"` opens a quoted field only at the START of a field, `""` inside
   one is a literal quote, and after the closing quote any other byte is
   literal.  A bare CR ends the row and the byte after it, unless it is LF,
   is given back for the next row.  The field buffer grows on the heap, so a
   field of any size is read whole. */
static void **csv_parse_row_fields(FILE *f, unsigned char delim, int rfc4180,
                                   int *out_n) {
    int cap = 8, n = 0;
    void **fields = (void **)malloc((size_t)cap * sizeof(void *));
    size_t bcap = 256, blen = 0;
    char *buf = (char *)malloc(bcap);
    if (!fields || !buf) march_alloc_oom((int64_t)bcap);
    int row_started = 0, in_quoted = 0, after_close = 0;

    /* A failed malloc/realloc takes the runtime's out-of-memory exit
     * (march_alloc_oom), as every March allocation does. */
#define CSV_PUT(ch) do { \
        if (blen == bcap) { \
            bcap *= 2; \
            char *nb = (char *)realloc(buf, bcap); \
            if (!nb) march_alloc_oom((int64_t)bcap); \
            buf = nb; } \
        buf[blen++] = (char)(ch); } while (0)
#define CSV_EMIT() do { \
        if (n >= cap) { \
            cap *= 2; \
            void **nf = (void **)realloc(fields, (size_t)cap * sizeof(void *)); \
            if (!nf) march_alloc_oom((int64_t)cap * (int64_t)sizeof(void *)); \
            fields = nf; } \
        fields[n++] = march_string_lit(buf, (int64_t)blen); blen = 0; } while (0)

    for (;;) {
        int c = fgetc(f);
        if (c == EOF) {
            if (row_started || (rfc4180 && (blen > 0 || in_quoted))) CSV_EMIT();
            break;
        }
        row_started = 1;
        if (rfc4180) {
            if (after_close) {
                after_close = 0;
                /* `""` inside a quoted field: a literal quote. */
                if (c == '"') { CSV_PUT('"'); in_quoted = 1; continue; }
                /* otherwise the byte is handled as in an unquoted field */
            } else if (in_quoted) {
                if (c == '"') { in_quoted = 0; after_close = 1; }
                else CSV_PUT(c);
                continue;
            } else if (c == '"' && blen == 0) {
                in_quoted = 1;
                continue;
            }
        }
        if (c == delim) { CSV_EMIT(); continue; }
        if (c == '\n') { CSV_EMIT(); break; }
        if (c == '\r') {
            int next = fgetc(f);
            if (next != '\n' && next != EOF) ungetc(next, f);
            CSV_EMIT();
            break;
        }
        CSV_PUT(c);
    }
#undef CSV_PUT
#undef CSV_EMIT

    free(buf);
    if (n == 0) { free(fields); *out_n = 0; return NULL; }
    *out_n = n;
    return fields;
}

/* Csv.CsvError = FileError(String) | CsvParseError(String) (stdlib/csv.march
 * ptype declaration order: FileError = tag 0).  csv_open is typed
 * Result(Int, CsvError), so its Err payload must be a real CsvError cell, not
 * a bare string: an earlier Err(strerror(errno)) here made compiled
 * `Csv.read_all` return Err(<strerror>), which printed without the
 * constructor and never matched a `Csv.FileError(m)` arm.  The header is
 * stamped with Csv.CsvError's type id so compiled `to_string` renders the
 * constructor name (see file_error_type_id above). */
#define CSVERR_FILE_ERROR 0
static int32_t csv_error_type_id(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "Csv.CsvError");
}
/* Err(FileError("<path>: <strerror>")): the interpreter's csv_open_impl
   (lib/eval/eval_net.ml) wraps OCaml's Sys_error message, which open_in
   formats as "<path>: <reason>". */
static void *mk_err_csv_file_error(const char *path) {
    char buf[1024];
    snprintf(buf, sizeof(buf), "%s: %s", path, strerror(errno));
    void *cell = march_alloc(24); /* header(16) + 1 field(8) */
    MARCH_SET_TAG(cell, CSVERR_FILE_ERROR);
    ((march_hdr *)cell)->pad = csv_error_type_id();
    MARCH_FIELD(cell, 0) = (int64_t)march_string_lit(buf, (int64_t)strlen(buf));
    return mk_err(cell);
}

void *march_csv_open(void *path_ptr, void *delim_ptr, void *mode_ptr) {
    /* `mode` is a nullary atom, which compiled code passes as its interned
     * value: `:simple` reads `"` as an ordinary character, as the
     * interpreter's csv_open_impl does; anything else is RFC 4180. */
    int rfc4180 = ((int64_t)(intptr_t)mode_ptr == march_atom_of_name("simple")) ? 0 : 1;
    march_string *ps = (march_string *)path_ptr;
    march_string *ds = (march_string *)delim_ptr;
    FILE *f = pin_fopen("IO.FileRead", ps->data, "rb");
    if (!f) return mk_err_csv_file_error(ps->data);
    char delim = (ds->len > 0) ? ds->data[0] : ',';
    /* A table handle (see fh_open): FILE*, delimiter, rfc4180 mode. */
    int64_t h = fh_open(f, delim, rfc4180);
    if (h == 0) { fclose(f); errno = EMFILE; return mk_err_csv_file_error(ps->data); }
    return mk_ok((void *)(intptr_t)h);
}

void *march_csv_close(void *handle_ptr) {
    fh_close(handle_ptr);
    return (void *)(intptr_t)march_atom_of_name("ok");
}

/* Returns Row(List(String)) or :eof (null) */
void *march_csv_next_row(void *handle_ptr) {
    char delim = ',';
    int rfc4180 = 1;
    FILE *f = fh_lookup(handle_ptr, &delim, &rfc4180);
    if (!f) return NULL; /* eof = null = atom */
    int n = 0;
    void **fields = csv_parse_row_fields(f, (unsigned char)delim, rfc4180, &n);
    if (!fields) return NULL; /* EOF → :eof (null) */
    /* Build List(String) from fields */
    void *lst = march_alloc(16); /* Nil, tag=0 */
    for (int i = n - 1; i >= 0; i--) {
        void *cons = march_alloc(32);
        MARCH_SET_TAG(cons, 1);
        MARCH_FIELD(cons, 0) = (int64_t)fields[i];
        MARCH_FIELD(cons, 1) = (int64_t)lst;
        lst = cons;
    }
    free(fields);
    return csv_row_result(lst);
}

/* ── Capability builtins ─────────────────────────────────────────────── */

/* Capabilities are a NULLABLE POINTER: NULL is the plain sentinel (every
   capability that carries no dictionary, which is all of them unless
   `cap_impl` attached one), and otherwise the pointer IS the dictionary
   record.  The operations below are therefore identity-shaped; the only
   real work is reference counting.
 *
 * OWNERSHIP.  Perceus passes a capability ARGUMENT borrowed and treats a
 * builtin RESULT as owned (it emits a dec for the result and no inc for the
 * argument — visible in `--dump-tir` on any `let d = cap_impl(c, dict)`).  So a
 * shim that hands its argument straight back must INCREMENT, or the result's
 * dec has no matching inc and the count underflows the moment a capability is
 * a real pointer rather than NULL.  march_incrc is a no-op on non-heap
 * pointers, so this costs nothing for the NULL sentinel — i.e. for every
 * capability in every program that predates dictionaries. */

/* mint_cap: a mint produces a NEW capability, so it carries no dictionary:
   it starts as the plain sentinel.  Same rule as eval.ml's mint_cap. */
void *march_mint_cap(void) {
    return NULL;
}

/* cap_impl: attach a dictionary.  The dictionary becomes the capability's
   runtime value; the capability argument carries nothing else. */
void *march_cap_impl(void *cap, void *dict) {
    (void)cap;
    return dict;
}

/* cap_dict: read the dictionary back as an Option.  Option is NICHE-encoded
   (None = 0, Some(x) = x — see lib/tir/repr.ml), and a capability is already
   NULL-or-pointer, so the Option this returns is bit-identical to its
   argument and no encoding step exists. */
void *march_cap_dict(void *cap) {
    return cap;
}

/* ── Monitor/supervision builtins ────────────────────────────────────── */

/* demonitor: cancel a monitor subscription. Removes the entry from the
   target actor's monitor_head list (best-effort; no-op if ref not found). */
void march_demonitor(int64_t ref) {
    /* Scan all actor meta entries looking for the ref. */
    pthread_mutex_lock(&g_tbl_mu);
    for (int b = 0; b < MARCH_SCHED_BUCKETS; b++) {
        march_actor_meta *m = atomic_load_explicit(&g_actor_tbl[b],
                                                   memory_order_relaxed);
        while (m) {
            march_monitor_node **pp = &m->monitor_head;
            while (*pp) {
                if ((*pp)->mon_ref == ref) {
                    march_monitor_node *dead = *pp;
                    *pp = dead->next;
                    void *watcher = dead->watcher;
                    free(dead);
                    pthread_mutex_unlock(&g_tbl_mu);
                    /* Outside the table lock: the last release of an actor
                     * record runs its resource destructors. */
                    march_decrc(watcher);
                    return;
                }
                pp = &(*pp)->next;
            }
            m = atomic_load_explicit(&m->tbl_next, memory_order_relaxed);
        }
    }
    pthread_mutex_unlock(&g_tbl_mu);
}

/* register_supervisor: record supervision metadata for an actor.
   strategy: 0=one_for_one, 1=one_for_all, 2=rest_for_one.
   The actor must already be registered via march_spawn.
   This is a metadata call; actual restart logic is driven by Down events. */
void march_register_supervisor(void *supervisor, int64_t strategy,
                                int64_t max_restarts, int64_t window_secs,
                                int64_t backoff_base_ms,
                                int64_t backoff_cap_ms,
                                int64_t backoff_jitter_pct) {
    if (!IS_HEAP_PTR(supervisor)) return;
    march_reclaim_enter();   /* meta: resolved and used inside */
    march_actor_meta *meta = find_or_create_meta(supervisor);
    if (!meta) { march_reclaim_exit(); return; }
    meta->supervisor_strategy  = (int)strategy;
    meta->supervisor_max_restarts = max_restarts;
    meta->supervisor_window_secs  = window_secs;
    /* The backoff curve. Codegen always emits these three (defaulted by the
     * parser to 25/5000/25, the constants this function's caller used to have
     * hardcoded), but clamp anyway: this is a public C symbol, and a 0 base
     * would make every delay 0 while a negative cap would make the ceiling
     * unreachable. */
    meta->backoff_base_ms = backoff_base_ms > 0 ? backoff_base_ms : 25;
    meta->backoff_cap_ms  = backoff_cap_ms >= meta->backoff_base_ms
                              ? backoff_cap_ms : meta->backoff_base_ms;
    meta->backoff_jitter_pct =
        backoff_jitter_pct < 0 ? 0
      : backoff_jitter_pct > 100 ? 100 : backoff_jitter_pct;
    march_reclaim_exit();
}

/* Called once per declared supervise-block child, from the generated
 * Name_spawn() body, right after BOTH the child and the supervisor itself
 * have been spawned (march_spawn already ran on both). Links parent->child
 * (for the crash trap to find "is this actor supervised, and by whom") and
 * records enough for a later restart: which March closure respawns this
 * child (spawn_clo — a reference to <ActorName>_spawn as a first-class
 * value, NOT a raw C function pointer; see march_sup_child's field
 * comment), and which Int-typed state-field slot of the supervisor holds
 * its encoded pid (word_idx, see march_sup_child above). spawn_clo arrives
 * with ownership transferred from the caller (the normal convention for a
 * non-borrowed argument) and is held here permanently — never decref'd —
 * so it stays valid for every future restart, exactly like a cleanup
 * closure stored on meta->cleanup_head. */
void march_actor_register_child(void *supervisor, void *child,
                                 void *spawn_clo, int64_t word_idx,
                                 int64_t restart_type, int64_t shutdown_ms) {
    /* One critical section: nothing here switches.  Both actors were just
     * spawned by the calling spawn glue, and the child is not activated yet,
     * so neither meta can normally be missing; if one is (an actor already
     * killed), there is nothing to link. */
    march_reclaim_enter();
    march_actor_meta *sup_meta = find_or_create_meta(supervisor);
    march_actor_meta *child_meta = find_or_create_meta(child);
    if (!sup_meta || !child_meta) { march_reclaim_exit(); return; }
    /* The child was prepared by march_spawn_supervised, so no actor loop can
     * observe this metadata halfway through publication. */
    pthread_mutex_lock(&g_tbl_mu);
    __atomic_store_n(&child_meta->sup_child_index, sup_meta->sup_num_children,
                     __ATOMIC_RELAXED);
    __atomic_store_n(&child_meta->sup_pe, sup_meta->pe, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&g_tbl_mu);
    /* sup_slot_lock: the supervisor's loop may already be reading this
     * array (sup_slots_go_idle) while the realloc below moves it. */
    sup_slot_lock(sup_meta);
    int idx = sup_meta->sup_num_children;
    sup_meta->sup_children = realloc(sup_meta->sup_children,
                                      (size_t)(idx + 1) * sizeof(march_sup_child));
    /* The pid the spawn glue just stored in the supervisor's state word
     * (pid_index_of on this same child). */
    __atomic_store_n(&sup_meta->sup_children[idx].cur_pid,
                     pe_pid_or_0(child_meta->pe), __ATOMIC_RELEASE);
    sup_meta->sup_children[idx].spawn_clo = spawn_clo;
    sup_meta->sup_children[idx].word_idx = word_idx;
    sup_meta->sup_children[idx].restart_type = (int32_t)restart_type;
    sup_meta->sup_children[idx].shutdown_ms = shutdown_ms;
    sup_meta->sup_children[idx].crash_streak = 0;
    sup_meta->sup_children[idx].last_crash_ms = 0;
    sup_meta->sup_children[idx].pending_names = NULL;
    sup_meta->sup_children[idx].pending_name_count = 0;
    march_incrc(child_meta->auth);
    sup_meta->sup_children[idx].first_auth = child_meta->auth;
    __atomic_store_n(&sup_meta->sup_num_children, idx + 1, __ATOMIC_RELAXED);
    sup_slot_unlock(sup_meta);
    activate_actor_green_thread(child_meta);
    march_reclaim_exit();
}

/* pid_index_of: the Int a compiled supervisor stores in its own state field
 * to represent a just-spawned child's Pid (see march_pid_of_int for the
 * reverse direction). */
int64_t march_pid_index_of(void *actor) {
    /* Live or dead (a dead record the caller still holds resolves through
     * its tombstone); 0 for a record never spawned, as before. */
    march_reclaim_enter();
    march_pid_entry *pe = pid_entry_of_addr(actor);
    int64_t pid_index = pe_pid_or_0(pe);
    march_reclaim_exit();
    return pid_index;
}

/* The pid index of the actor [p] runs, or -1 when [p] is not an actor's proc
 * (main, a task).  Stored on the proc at activation, before senders can find
 * it, so a just-spawned actor that has not run yet (proc->actor is still
 * NULL) resolves too, and nothing dereferences a meta that may be retired.
 * The caller is in a critical section [p] was resolved in.  Used by
 * march_trace.c. */
int64_t march_trace_proc_pid(march_proc *p) {
    return p ? atomic_load_explicit(&p->actor_pid1, memory_order_relaxed) - 1 : -1;
}

/* Set or clear [set]/[clear] session bits in the trace_mask of the live actor
 * with pid index [pid_index].  0 when it has a running proc, -1 when there is
 * none (unknown, dead, or not started).  Used by march_trace.c to flag the
 * actors a session's pid filter names. */
int march_trace_flag_pid(int64_t pid_index, uint32_t set, uint32_t clear) {
    int rc = -1;
    march_reclaim_enter();
    /* Lock-free: the tombstone table is read with acquire loads, and a meta
     * found through `live` cannot be freed before this section ends. */
    march_pid_entry *pe = pid_entry(pid_index);
    march_actor_meta *live = pe ? atomic_load_explicit(&pe->live, memory_order_acquire)
                                : NULL;
    march_proc *gt = live ? meta_gt(live) : NULL;
    if (gt) {
        if (clear) atomic_fetch_and_explicit(&gt->trace_mask, ~clear, memory_order_relaxed);
        if (set)   atomic_fetch_or_explicit(&gt->trace_mask, set, memory_order_relaxed);
        rc = 0;
    }
    march_reclaim_exit();
    return rc;
}

/* monitor: establish a monitor link from watcher to target. If death already
 * claimed the target, enqueue the stored terminal reason immediately. */
int64_t march_monitor(void *watcher, void *target) {
    int64_t ref = atomic_fetch_add_explicit(&g_next_monitor_ref, 1,
                                             memory_order_relaxed);
    if (!IS_HEAP_PTR(target)) {
        /* Invalid/never-spawned target: interpreter-compatible Normal fallback. */
        deliver_monitor_down(watcher, ref, target, MARCH_DEATH_NORMAL, NULL, 0);
        march_decrc(watcher);   /* the caller's reference: no node keeps it */
        return ref;
    }

    march_monitor_node *node = (march_monitor_node *)malloc(sizeof(march_monitor_node));
    if (!node) {
        fputs("march: out of memory registering actor monitor\n", stderr);
        exit(1);
    }
    node->watcher = watcher;
    node->mon_ref = ref;

    /* Link the node onto the target's live meta, or, if the target has
     * already died, deliver its stored terminal reason from its tombstone.
     * Decided under g_tbl_mu, where the death claim unlinks the meta, so a
     * node is never linked onto a meta whose monitor list has already been
     * detached.  find_or_create_meta also covers a target not spawned yet
     * (a C-level stand-in), and returns NULL for a dead one. */
    march_death_reason terminal_reason = MARCH_DEATH_NORMAL;
    const char *terminal_message = NULL;
    size_t terminal_message_len = 0;
    int deliver_now = 0;
    march_reclaim_enter();   /* tm and the tombstone table: used inside */
    march_actor_meta *tm = find_or_create_meta(target);
    pthread_mutex_lock(&g_tbl_mu);
    if (tm && tm->linked && actor_alive_load(target)) {
        node->next = tm->monitor_head;
        tm->monitor_head = node;
    } else {
        /* Dead: its tombstone, found by address because the caller holds
         * the record (so this address is its newest incarnation's). */
        march_pid_entry *pe = (tm && tm->pe) ? tm->pe : tomb_lookup(target);
        if (pe && atomic_load_explicit(&pe->terminal_set, memory_order_acquire)) {
            terminal_reason = pe->terminal_reason;
            terminal_message = pe->terminal_message;
            terminal_message_len = pe->terminal_message_len;
        }
        deliver_now = 1;
    }
    pthread_mutex_unlock(&g_tbl_mu);
    march_reclaim_exit();

    if (deliver_now) {
        free(node);
        deliver_monitor_down(watcher, ref, target, terminal_reason,
                             terminal_message, terminal_message_len);
        march_decrc(watcher);   /* the caller's reference: no node keeps it */
    }
    return ref;
}

/* mailbox_size: scheduler depth includes both user and reserved control FIFO
 * nodes, so each Down is counted exactly once with no side-band accounting. */
int64_t march_mailbox_size(void *pid) {
    if (!IS_HEAP_PTR(pid)) return 0;
    int64_t depth = 0;
    march_reclaim_enter();   /* meta and gt: resolved and used inside */
    march_actor_meta *meta = find_meta(pid);
    march_proc *gt = meta ? meta_gt(meta) : NULL;
    if (gt) depth = march_sched_mbox_count(gt);
    march_reclaim_exit();
    return depth;
}

/* mailbox_backlog: the work waiting for this actor, which is its mailbox
 * depth (as mailbox_size) plus the user messages an Actor.call it is blocked
 * in has taken off the mailbox to put back after the reply (the proc's
 * `held`). An actor stuck in a slow call with work piling up reads 0 by
 * mailbox_size; this is the count Actor.top_by_mailbox / over_mailbox rank
 * by, as the observe socket's ACTORS mbox / TOP mbox already do. */
int64_t march_mailbox_backlog(void *pid) {
    if (!IS_HEAP_PTR(pid)) return 0;
    int64_t depth = 0;
    march_reclaim_enter();   /* meta and gt: resolved and used inside */
    march_actor_meta *meta = find_meta(pid);
    march_proc *gt = meta ? meta_gt(meta) : NULL;
    if (gt) depth = march_sched_mbox_count(gt) + march_sched_held_count(gt);
    march_reclaim_exit();
    return depth;
}

/* actor_set_mailbox_limit: bind a mailbox capacity + overflow policy to the
   green thread backing this actor. limit <= 0 means unbounded; policy is a
   march_mbox_policy value (0 unbounded, 1 drop_new, 2 drop_old, 3 block).
   No-op if the actor has no meta entry or no running green thread yet. */
void march_actor_set_mbox_limit(void *actor, int64_t limit, int64_t policy) {
    if (!IS_HEAP_PTR(actor)) return;
    march_reclaim_enter();   /* meta and gt: resolved and used inside */
    march_actor_meta *meta = find_meta(actor);
    march_proc *gt = meta ? meta_gt(meta) : NULL;
    if (gt) march_sched_set_mbox_limit(gt, limit, (march_mbox_policy)policy);
    march_reclaim_exit();
}

/* run_until_idle: flush the async message queue.
 *
 * Compiled main() runs as a green thread inside the scheduler
 * (march_spawn_main), so the common case is the in-scheduler one: yield
 * cooperatively until no other proc is runnable and no mailbox is non-empty.
 * The old unconditional march_run_scheduler() call was a silent NO-OP here —
 * its g_in_scheduler re-entrancy guard returned immediately, so pending
 * messages were NOT drained and a following kill() raced the handlers.
 *
 * From outside the scheduler (REPL/JIT main thread with the background
 * scheduler running), fall through to march_run_scheduler, which requests
 * shutdown and joins the background thread. */
void march_run_until_idle(void) {
    if (march_sched_in_scheduler()) {
        march_sched_wait_idle();
        return;
    }
    march_run_scheduler();
}

/* register_resource: register a cleanup callback for an actor.
 * cleanup is a March closure of type Unit -> Unit.
 * Callbacks run in reverse acquisition order when kill() is called.
 *
 * The prepend below takes g_tbl_mu, matching march_monitor/march_demonitor's
 * discipline for monitor_head: do_actor_death detaches
 * meta->cleanup_head under the same lock before walking it (see that
 * function's comment), so an unlocked prepend here could race the detach —
 * losing this node entirely, or linking it onto a head do_actor_death is
 * concurrently nulling out from under us. find_meta above is lock-free and
 * march_incrc is a relaxed atomic RMW on the object header with no
 * destructor path, so neither can re-enter and re-acquire g_tbl_mu; only
 * the two-line link itself needs to be inside the critical section. */
void march_register_resource(void *pid, void *name, void *cleanup) {
    (void)name;  /* Name is for documentation only */
    if (!IS_HEAP_PTR(pid)) return;
    march_cleanup_node *node = (march_cleanup_node *)malloc(sizeof(march_cleanup_node));
    if (!node) return;
    node->cleanup_fn = cleanup;
    /* Retain before publishing: take the reference BEFORE the node becomes
     * visible to do_actor_death's detach-and-walk (i.e. before the lock
     * below), not after. Today's caller convention (the compiled call site
     * holds its own live reference across this builtin call, and the
     * cleanup walk never decrc's the closure) means the old publish-then-
     * retain order never actually raced a concurrent drop — but publishing
     * a node whose payload isn't yet retained is fragile against any future
     * caller that doesn't hold its own reference, so retain first. */
    march_incrc(cleanup);  /* Keep closure alive */
    /* Prepend: most recently registered is at head → LIFO on kill.  The meta
     * is resolved under the same lock as the death claim's detach, so a node
     * is linked only onto a live meta's list.  A dead (or never spawned)
     * actor gets no node: nothing would ever run it. */
    march_reclaim_enter();   /* meta: resolved and used inside */
    pthread_mutex_lock(&g_tbl_mu);
    march_actor_meta *meta = find_meta(pid);
    if (meta) {
        node->next = meta->cleanup_head;
        meta->cleanup_head = node;
    }
    pthread_mutex_unlock(&g_tbl_mu);
    march_reclaim_exit();
    if (!meta) {
        march_decrc(cleanup);
        free(node);
    }
}

/* Intern an atom name to its i64 value: FNV-1a 64-bit of the (colon-less)
 * name, with bit63 forced equal to bit62 so the value survives generic-slot
 * tag round-trips, and bit0 forced to 1 so a nullary atom is always odd (a
 * payload atom is an even heap-cell pointer of the same type; see
 * march_atom_eq).  MUST match the compiler's Llvm_ctx.atom_hash exactly —
 * runtime-produced atoms (:ok / :error from the capability plane) compare
 * equal to the same atom literals in March source only through this hash. */
static int64_t march_atom_of_name(const char *name) {
    uint64_t h = UINT64_C(14695981039346656037);
    for (const char *p = name; *p; p++) {
        h ^= (uint8_t)*p;
        h *= UINT64_C(1099511628211);
    }
    uint64_t bit62 = (h >> 62) & 1;
    h = (h & UINT64_C(0x7FFFFFFFFFFFFFFF)) | (bit62 << 63) | UINT64_C(1);
    return (int64_t)h;
}

/* get_cap: get the capability associated with an actor pid.
 *
 * Option(Cap) is NICHE-encoded (Cap is a heap pointer type): None = NULL,
 * Some(cap) = the cap pointer itself.  The previous stub returned a boxed
 * 16-byte tag-0 cell, which the niche decode read as Some(garbage-cap) for
 * EVERY pid, live or dead — making the whole compiled epoch-Cap plane
 * non-functional (send_checked validated that empty cell's zeroed
 * pid_index/epoch against real metas, failed, and silently dropped).
 *
 * Cap object layout (see march_send_checked below):
 *   word[0..1] = march_hdr (rc/tag, filled by march_alloc)
 *   word[2]    = actor ptr
 *   word[3]    = pid_index
 *   word[4]    = epoch
 */
void *march_get_cap(void *pid) {
    if (!pid || !IS_HEAP_PTR(pid)) return NULL;       /* no actor -> None */
    if (!actor_alive_load(pid)) return NULL;           /* dead actor -> None */
    march_reclaim_enter();   /* meta: resolved and used inside */
    march_actor_meta *meta = find_meta(pid);
    march_pid_entry *pe = meta ? meta->pe : NULL;
    march_reclaim_exit();
    /* Never spawned, or died since the check above. */
    if (!pe || pe_pid(pe) < 0) return NULL;
    void *cap = march_alloc(40);
    int64_t *w = (int64_t *)cap;
    w[2] = (int64_t)(uintptr_t)pid;
    w[3] = pe_pid(pe);
    w[4] = atomic_load_explicit(&pe->epoch, memory_order_acquire);
    return cap;
}

/* ── Capability revocation table ──────────────────────────────────────── */
/* Each revoked capability is stored as a (pid_index, epoch) pair in a
 * singly-linked list protected by a single mutex.  The table is small in
 * practice (revocations are rare) so linear search is acceptable. */

typedef struct march_revoc_entry {
    int64_t                  pid_index;
    int64_t                  epoch;
    struct march_revoc_entry *next;
} march_revoc_entry;

static march_revoc_entry *g_revoc_head = NULL;
static pthread_mutex_t    g_revoc_mu   = PTHREAD_MUTEX_INITIALIZER;

/* Check whether (pid_index, epoch) appears in the revocation table.
 * Caller must NOT hold g_revoc_mu. */
static int revoc_contains(int64_t pid_index, int64_t epoch) {
    pthread_mutex_lock(&g_revoc_mu);
    march_revoc_entry *e = g_revoc_head;
    while (e) {
        if (e->pid_index == pid_index && e->epoch == epoch) {
            pthread_mutex_unlock(&g_revoc_mu);
            return 1;
        }
        e = e->next;
    }
    pthread_mutex_unlock(&g_revoc_mu);
    return 0;
}

/* Add (pid_index, epoch) to the revocation table.  Idempotent. */
static void revoc_add(int64_t pid_index, int64_t epoch) {
    if (revoc_contains(pid_index, epoch)) return;
    march_revoc_entry *e = malloc(sizeof(march_revoc_entry));
    if (!e) return;
    e->pid_index = pid_index;
    e->epoch     = epoch;
    pthread_mutex_lock(&g_revoc_mu);
    e->next      = g_revoc_head;
    g_revoc_head = e;
    pthread_mutex_unlock(&g_revoc_mu);
}

/* revoke_cap(cap): revoke the capability.  Takes the March-level Cap object
 * (layout documented at march_get_cap) and returns the :ok atom, matching the
 * interpreter's `revoke_cap : Cap(a) -> Atom`.  A null/non-heap cap (e.g. the
 * NULL sentinel) is a no-op returning :error. */
void *march_revoke_cap(void *cap) {
    if (!cap || !IS_HEAP_PTR(cap)) return (void *)(intptr_t)march_atom_of_name("error");
    int64_t *w = (int64_t *)cap;
    revoc_add(w[3], w[4]);
    return (void *)(intptr_t)march_atom_of_name("ok");
}

/* Resolve a cap's (pid_index, epoch) to the meta of the incarnation it names,
 * or NULL if the cap no longer validates: revoked, unknown pid index, that
 * incarnation dead, or an epoch mismatch.
 *
 * NEVER dereferences the actor pointer the cap carries (word[2]), and never
 * reads the actor record's alive word: a cap holds no reference on its actor,
 * so once the actor is dead and the program has dropped its last Pid, the
 * record is freed and its memory reused.  Reading the alive word from that
 * reused memory made a cap on a killed actor validate intermittently (is_cap_valid
 * -> true, send_checked -> :ok, and a send into freed memory).  The pid's
 * tombstone, by contrast, is never freed, and its `live` field is cleared by
 * the death claim under g_tbl_mu before the actor thread drops its own
 * reference on the record.
 *
 * Caller must hold g_tbl_mu: that is what makes "live" imply "the actor
 * thread still holds its reference, so meta->actor is live" for as long as
 * the lock is held. */
static march_actor_meta *cap_live_meta_locked(int64_t pid_index, int64_t epoch) {
    march_pid_entry *pe = pid_entry(pid_index);
    if (!pe) return NULL;
    march_actor_meta *m = atomic_load_explicit(&pe->live, memory_order_relaxed);
    if (!m || !m->actor) return NULL;
    if (atomic_load_explicit(&pe->epoch, memory_order_acquire) != epoch) return NULL;
    return m;
}

/* is_cap_valid(cap): return 1 if the capability is valid, 0 otherwise.
 * A capability is invalid if it is in the revocation table, the actor is dead,
 * or the actor's current epoch differs.  Takes the March-level Cap object,
 * matching the interpreter's `is_cap_valid : Cap(a) -> Bool`. */
int64_t march_is_cap_valid(void *cap) {
    if (!cap || !IS_HEAP_PTR(cap)) return 0;
    int64_t *w = (int64_t *)cap;
    int64_t pid_index = w[3];
    int64_t epoch     = w[4];
    if (revoc_contains(pid_index, epoch)) return 0;
    pthread_mutex_lock(&g_tbl_mu);
    int valid = cap_live_meta_locked(pid_index, epoch) != NULL;
    pthread_mutex_unlock(&g_tbl_mu);
    return valid;
}

/* send_checked: send a message to an actor with capability check.
 * Validates revocation, liveness and epoch match, then enqueues.
 *
 * Cap object layout (compiled VCap heap object):
 *   word[0] = rc (int64)
 *   word[1] = tag/pad (int64)
 *   word[2] = actor ptr (NOT a counted reference; not read here, see
 *             cap_live_meta_locked)
 *   word[3] = pid_index (int64)
 *   word[4] = epoch (int64)
 *
 * Returns the :ok atom only when march_send actually accepted the message,
 * :error on any validation failure or when the send itself was refused (the
 * actor died, or started draining, between validation and enqueue).  The
 * validation and the send act on the same record: under g_tbl_mu we take our
 * own reference on the live actor, so it cannot be freed before march_send
 * reads it. */
void *march_send_checked(void *cap, void *msg) {
    if (!cap || !IS_HEAP_PTR(cap)) {
        march_decrc(msg);
        return (void *)(intptr_t)march_atom_of_name("error");
    }
    int64_t *cap_words = (int64_t *)cap;
    int64_t  pidx      = cap_words[3];
    int64_t  epoch     = cap_words[4];
    if (revoc_contains(pidx, epoch)) {
        march_decrc(msg);
        return (void *)(intptr_t)march_atom_of_name("error");
    }
    pthread_mutex_lock(&g_tbl_mu);
    march_actor_meta *meta = cap_live_meta_locked(pidx, epoch);
    void *actor = meta ? meta->actor : NULL;
    if (actor) march_incrc(actor);
    pthread_mutex_unlock(&g_tbl_mu);
    if (!actor) {
        march_decrc(msg);
        return (void *)(intptr_t)march_atom_of_name("error");
    }
    /* march_send returns Option(Unit) as a boxed cell: Some(()) carries tag 1
     * at offset 8, None is a bare tag-0 header.  It consumes msg either way. */
    void *result = march_send(actor, msg);
    int delivered = ((int32_t *)((char *)result + 8))[0] == 1;
    march_decrc(result);
    march_decrc(actor);
    return (void *)(intptr_t)march_atom_of_name(delivered ? "ok" : "error");
}

/* march_pid_of_int(n) is an escape hatch: March code that stores a child's
 * pid as a plain Int (e.g. a supervisor's Int-typed state field, see Task 3)
 * converts it back to a usable Pid via this call. When n does not name any
 * actor this process has spawned (a stale/garbage index), march_send /
 * march_kill / march_is_alive all read their `actor` argument's $e_alive
 * flag (word index 3) UNCONDITIONALLY with no NULL check — returning NULL
 * here would crash every one of them. Instead return a pointer to a static,
 * already-"dead" actor struct: same header/dispatch/alive word layout as a
 * real actor, with $e_alive already 0, so every caller's EXISTING
 * "actor already dead" early-return path (march_kill's `if (!fields[3])
 * return;`, march_send's `if (!a[3]) { ...none...; return; }`,
 * march_is_alive's plain read) handles it exactly like any other actor
 * that was already killed — no new code path, nothing to get wrong.
 * rc starts at a billion: no realistic amount of incrc/decrc traffic on a
 * Pid value approaches that within one process's lifetime, so this static
 * object is never freed. */
static struct { march_hdr hdr; int64_t dispatch; int64_t alive; }
    march_dead_actor_sentinel = { .hdr = { .rc = 1000000000, .tag = 0, .pad = 0 },
                                   .dispatch = 0, .alive = 0 };

/* march_actor_pid_indices() -> List(Int): the pid index of every actor alive
 * right now, ascending.
 *
 * The enumeration primitive the overload-shedding guidance needs. Before it,
 * mailbox_size(pid) could only be asked about a Pid you already held, so
 * monitoring code could watch actors it could name in advance and had no way
 * at all to discover an unknown hot one — the documented polling loop could
 * not be closed. March code turns these back into Pids with pid_of_int, the
 * same round trip a supervisor's Int-typed child fields already make.
 *
 * LOCK-FREE on purpose, walking the bucket heads exactly as find_meta does,
 * inside a critical section (see g_actor_tbl for why the walk is safe against
 * a concurrent unlink, and march_actor_meta for why a meta found this way is
 * valid only inside the section).
 * Task 10 deliberately took find_meta off g_tbl_mu to keep sends lock-free; an
 * enumeration that grabbed that mutex on a monitoring timer would re-serialise
 * the very path that work freed.
 *
 * A snapshot is inherently racy — an actor can die between this call and
 * anything done with the result — which is fine and already the norm: every
 * consumer of a Pid handles a dead one.
 *
 * Sorted ascending, and deduplicated, so the result is deterministic (bucket
 * order is an artifact of heap addresses) and identical to the interpreter's. */
static int pid_index_cmp(const void *a, const void *b) {
    int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
    return x < y ? -1 : x > y ? 1 : 0;
}

void *march_actor_pid_indices(void) {
    int64_t cap = 64, n = 0;
    int64_t *idx = (int64_t *)malloc(sizeof(int64_t) * (size_t)cap);
    if (!idx) return make_nil();
    /* Lock-free, inside one critical section (the metas walked are valid only
     * inside it). */
    march_reclaim_enter();
    for (unsigned int b = 0; b < MARCH_SCHED_BUCKETS; b++) {
        for (march_actor_meta *m = atomic_load_explicit(&g_actor_tbl[b],
                                                        memory_order_acquire);
             m; m = atomic_load_explicit(&m->tbl_next, memory_order_acquire)) {
            /* "Has not died", not "is alive right now". The two differ for a
             * just-spawned actor: march_spawn returns before the new actor's
             * green thread has run. The interpreter, whose ai_alive is true
             * from the moment of spawn, lists it; so does this. A meta is
             * linked in g_actor_tbl exactly from its creation to its death
             * claim, so every meta walked here is one that has not died, and
             * the only filter left is "has been spawned" (a tombstone, which
             * carries the index). A snapshot is inherently racy: an actor that
             * dies microseconds after this walk passes it is still listed,
             * which every Pid consumer already handles. The index needs no
             * dedupe any more (one tombstone per spawn, and a meta is linked
             * once), but it is kept below as cheap defence. */
            int64_t pidx = pe_pid(m->pe);
            if (!m->actor || pidx < 0) continue;
            if (n == cap) {
                cap *= 2;
                int64_t *grown = (int64_t *)realloc(idx, sizeof(int64_t) * (size_t)cap);
                if (!grown) break;
                idx = grown;
            }
            idx[n++] = pidx;
        }
    }
    march_reclaim_exit();
    qsort(idx, (size_t)n, sizeof(int64_t), pid_index_cmp);
    void *list = make_nil();
    /* Descending build (Cons is back-to-front), skipping repeats of the index
     * just emitted — sorted, so equal indices are adjacent. */
    for (int64_t i = n - 1; i >= 0; i--) {
        if (i + 1 < n && idx[i] == idx[i + 1]) continue;
        list = make_cons(make_some_i64(idx[i]), list);
    }
    free(idx);
    return list;
}

/* ── Observe snapshot layer (R1 of the observe plan) ─────────────────────
 * march_obs_actors: one copy-out row per live actor, for the observe socket's
 * ACTORS/ACTOR/TREE/NAMES verbs (march_observe_snapshot.c), called on an
 * observe connection thread.
 *
 * The walk is the march_actor_pid_indices walk: lock-free over the bucket
 * chains, inside ONE critical section, so it never stalls a send.  What each
 * field costs to read safely from a foreign thread:
 *   - atomics (status, mailbox counts, code epoch, draining, the tombstone's
 *     epoch): acquire/relaxed loads, as the preempt daemon reads procs;
 *   - fields whose writers use __atomic stores so that this walk need not
 *     lock (sup_pe, released after sup_child_index; sup_num_children,
 *     dispatch_name_id, reg_name_count; the proc's owner_sched and
 *     mbox_limit/policy): __atomic loads.  Their writers still hold the
 *     locks they always held; only the stores became atomic, which on
 *     arm64 and x86-64 is the same instruction;
 *   - reg_names itself: under g_registry_mu (a strict leaf lock), copied
 *     out, and only for an actor whose count says it holds a name.
 * No per-meta lock for every actor: taking g_tbl_mu and g_registry_mu once
 * per meta made a walk wait SECONDS behind 16 actors spawning and killing
 * (measured 2026-10-02: 3.9 s worst reply, against 22 ms lock-free).
 * A row is a snapshot: an actor spawned during the walk may show a field
 * from just before its spawn glue finished.
 * Never read: crash_message / terminal_message (C7: kind only), the actor
 * record itself (m->actor is used as a key only, never dereferenced).
 * Nothing here parks or sleeps inside the section. */
static void obs_type_of(march_actor_meta *m, char *out, size_t cap) {
    out[0] = '\0';
    uint32_t id = __atomic_load_n(&m->dispatch_name_id, __ATOMIC_RELAXED);
    if (id == 0) return;   /* not a --hot-reload build: no name table */
    const char *name = march_dispatch_id_to_name(id);
    if (!name) return;
    size_t n = strlen(name);
    /* Dispatch functions are named <Actor>_dispatch. */
    static const char sfx[] = "_dispatch";
    if (n > sizeof sfx - 1 && strcmp(name + n - (sizeof sfx - 1), sfx) == 0)
        n -= sizeof sfx - 1;
    if (n >= cap) n = cap - 1;
    memcpy(out, name, n);
    out[n] = '\0';
}

static void obs_row_fill(march_actor_meta *m, int64_t pidx, march_obs_actor *r) {
    memset(r, 0, sizeof *r);
    r->pid = pidx;
    r->cap_epoch = atomic_load_explicit(&m->pe->epoch, memory_order_relaxed);
    obs_type_of(m, r->type, sizeof r->type);
    r->status = -1;
    r->sched = -1;
    march_proc *p = meta_gt(m);
    if (p) {
        r->status = (int)atomic_load_explicit(&p->status, memory_order_relaxed);
        r->mbox = atomic_load_explicit(&p->mbox_count, memory_order_relaxed);
        int64_t user = atomic_load_explicit(&p->user_mbox_count, memory_order_relaxed)
                     - atomic_load_explicit(&p->mbox_markers, memory_order_relaxed);
        r->user_mbox = user < 0 ? 0 : user;
        r->mbox_limit = __atomic_load_n(&p->mbox_limit, __ATOMIC_RELAXED);
        r->mbox_policy = (int)__atomic_load_n(&p->mbox_policy, __ATOMIC_RELAXED);
        r->code_epoch = atomic_load_explicit(&p->code_epoch, memory_order_relaxed);
        r->pinned = __atomic_load_n(&p->pinned, __ATOMIC_RELAXED);
        struct march_scheduler *s = __atomic_load_n(&p->owner_sched, __ATOMIC_RELAXED);
        if (s) r->sched = s->id;
        r->slices = atomic_load_explicit(&p->slices, memory_order_relaxed);
        r->msgs_in = atomic_load_explicit(&p->msgs_in, memory_order_relaxed);
        r->msgs_out = atomic_load_explicit(&p->msgs_out, memory_order_relaxed);
        r->last_run_ms = atomic_load_explicit(&p->last_run_ms, memory_order_relaxed);
        r->held = atomic_load_explicit(&p->held, memory_order_relaxed);
        /* Committed stack = the reservation's top minus the usable bottom the
         * guard-page handler moves down on growth.  Read racily and
         * sanity-clamped: a death between the two loads can pair a cleared
         * base with a live one. */
        char *sb = __atomic_load_n((char **)&p->stack_base, __ATOMIC_RELAXED);
        char *mb = __atomic_load_n((char **)&p->stack_mmap_base, __ATOMIC_RELAXED);
        if (sb && mb) {
            int64_t committed = (int64_t)((mb + p->stack_alloc) - sb);
            if (committed > 0 && committed <= (int64_t)MARCH_STACK_MAX) r->stack_bytes = committed;
        }
    }
    r->draining = atomic_load_explicit(&m->draining, memory_order_relaxed);
    r->spawned_by = __atomic_load_n(&m->spawned_by, __ATOMIC_RELAXED);
    r->num_children = __atomic_load_n(&m->sup_num_children, __ATOMIC_RELAXED);
    r->parent = -1;
    march_pid_entry *sup = __atomic_load_n(&m->sup_pe, __ATOMIC_ACQUIRE);
    if (sup) {
        r->parent = pe_pid(sup);
        r->child_index = __atomic_load_n(&m->sup_child_index, __ATOMIC_RELAXED);
    }
    /* The lock only for an actor that holds a name: a per-meta lock taken
     * for every actor starved this walk behind spawn/death traffic (seconds
     * under 16 churners, against ~20 ms without). */
    if (__atomic_load_n(&m->reg_name_count, __ATOMIC_RELAXED) == 0) return;
    pthread_mutex_lock(&g_registry_mu);
    if (m->reg_name_count > 0) {
        r->names = (char **)calloc((size_t)m->reg_name_count, sizeof(char *));
        if (r->names) {
            for (int i = 0; i < m->reg_name_count; i++) {
                char *c = strdup(m->reg_names[i]);
                if (c) r->names[r->n_names++] = c;   /* compact past a failed copy */
            }
        }
    }
    pthread_mutex_unlock(&g_registry_mu);
}

void march_obs_actors_free(march_obs_actor *rows, size_t n) {
    if (!rows) return;
    for (size_t i = 0; i < n; i++) {
        for (int k = 0; k < rows[i].n_names; k++) free(rows[i].names[k]);
        free(rows[i].names);
    }
    free(rows);
}

int march_obs_actors(march_obs_actor **out_rows, size_t *out_n) {
    size_t cap = 256, n = 0;
    march_obs_actor *rows = (march_obs_actor *)malloc(cap * sizeof *rows);
    if (!rows) return -1;
    int oom = 0;
    march_reclaim_enter();
    for (unsigned int b = 0; b < MARCH_SCHED_BUCKETS && !oom; b++) {
        for (march_actor_meta *m = atomic_load_explicit(&g_actor_tbl[b],
                                                        memory_order_acquire);
             m; m = atomic_load_explicit(&m->tbl_next, memory_order_acquire)) {
            int64_t pidx = pe_pid(m->pe);
            if (!m->actor || pidx < 0) continue;   /* not spawned yet */
            if (n == cap) {
                march_obs_actor *grown =
                    (march_obs_actor *)realloc(rows, 2 * cap * sizeof *rows);
                if (!grown) { oom = 1; break; }
                rows = grown;
                cap *= 2;
            }
            obs_row_fill(m, pidx, &rows[n++]);
        }
    }
    march_reclaim_exit();
    if (oom) { march_obs_actors_free(rows, n); return -1; }
    *out_rows = rows;
    *out_n = n;
    return 0;
}

int march_obs_actor_extra_get(int64_t pid, march_obs_actor_extra *out) {
    memset(out, 0, sizeof *out);
    march_reclaim_enter();
    march_pid_entry *pe = pid_entry(pid);
    if (!pe) { march_reclaim_exit(); return 0; }
    out->known = 1;
    out->cap_epoch = atomic_load_explicit(&pe->epoch, memory_order_relaxed);
    if (atomic_load_explicit(&pe->terminal_set, memory_order_acquire)) {
        out->terminal_set = 1;
        out->terminal_reason = (int)pe->terminal_reason;   /* never the message */
    }
    march_actor_meta *m = atomic_load_explicit(&pe->live, memory_order_acquire);
    if (m) {
        out->alive = 1;
        int64_t base = __atomic_load_n(&m->backoff_base_ms, __ATOMIC_RELAXED);
        if (base > 0) {   /* march_register_supervisor ran (it clamps base > 0) */
            out->supervisor = 1;
            out->strategy = __atomic_load_n(&m->supervisor_strategy, __ATOMIC_RELAXED);
            out->max_restarts = __atomic_load_n(&m->supervisor_max_restarts, __ATOMIC_RELAXED);
            out->window_secs = __atomic_load_n(&m->supervisor_window_secs, __ATOMIC_RELAXED);
            double now = (double)march_now_ms() / 1000.0;
            pthread_mutex_lock(&g_supervise_mu);
            int len = m->sup_restart_len;
            out->n_restarts = len;
            int k = 0;
            for (int i = len - 1; i >= 0 && k < 16; i--, k++)
                out->restart_age_ms[k] =
                    (int64_t)((now - m->sup_restart_ts[i]) * 1000.0);
            pthread_mutex_unlock(&g_supervise_mu);
        }
    }
    march_reclaim_exit();
    return 0;
}

/* Returns an OWNED reference, like every other value-producing builtin: the
 * Pid it hands back is dropped by whatever holds it (a list cell, a closure
 * parameter), and a borrowed alias dropped that way frees a live actor. */
/*
 * A DEAD pid also gets the sentinel.  It used to get the meta's actor
 * pointer, whose record may already have been freed (a meta found by pid
 * index outlived its record: the live actor's own reference is dropped at
 * green-thread exit), and the incrc here was then a use-after-free.  The
 * record is referenced only while the tombstone's `live` still names a meta,
 * checked under g_tbl_mu, where the death claim clears it before the actor
 * thread drops its reference. */
void *march_pid_of_int(int64_t n) {
    void *actor = NULL;
    pthread_mutex_lock(&g_tbl_mu);
    march_pid_entry *pe = pid_entry(n);
    march_actor_meta *live = pe ? atomic_load_explicit(&pe->live, memory_order_relaxed)
                                : NULL;
    if (live && live->actor) { actor = live->actor; march_incrc(actor); }
    pthread_mutex_unlock(&g_tbl_mu);
    return actor ? actor : (void *)&march_dead_actor_sentinel;
}

/* ── Value pretty-printing ───────────────────────────────────────────── */

/* Render a boxed SIMD vector's Show output for [march_value_to_string]'s
 * type-erased path — "F32x4[1., 2., 3., 4.]" etc, lane-for-lane identical
 * to stdlib/simd.march's `impl Show(<Type>)` (`"F32x4[" ++
 * to_string(extract(v,0)) ++ ", " ++ ... ++ "]"`), so a vector reaching
 * this generic path (e.g. `show`/`to_string` on an erased/polymorphic
 * slot) renders the same as a direct `show(v)` call instead of the
 * previous "#<tag:-4>" placeholder. Reuses [march_float_to_string]'s exact
 * %.12g-plus-trailing-dot algorithm for float lanes (byte-for-byte the
 * interpreter's `string_of_float`) and [march_int_to_string]'s %lld for
 * integer lanes (u8 lanes widen to Int first, matching
 * `simd_u8x16_extract`'s zero-extend contract). Builds via repeated
 * [march_string_concat] rather than one big buffer — Show is not a hot
 * path, and this way every piece (literal, float, int) goes through the
 * SAME formatting helper the rest of the runtime already uses, so a future
 * change to float/int formatting can't silently diverge here. */
static void *march_simd_to_string(void *v) {
    int32_t kind = ((march_hdr *)v)->pad;
    const char *pa = (const char *)v + 16;
    static const char *const names[5] = { "F32x4", "F64x2", "I32x4", "I64x2", "U8x16" };
    static const int lane_counts[5] = { 4, 2, 4, 2, 16 };
    if (kind < 0 || kind > 4) {
        char buf[64];
        int n = snprintf(buf, sizeof(buf), "#<tag:%d>", (int)MARCH_SIMD_TAG);
        return march_string_lit(buf, n);
    }
    void *acc = march_string_lit(names[kind], (int64_t)strlen(names[kind]));
    {
        void *bracket = march_string_lit("[", 1);
        void *next = march_string_concat(acc, bracket);
        march_decrc(acc); march_decrc(bracket);
        acc = next;
    }
    int n = lane_counts[kind];
    for (int i = 0; i < n; i++) {
        void *piece;
        switch (kind) {
            case 0: { float f;    memcpy(&f, pa + (size_t)i * 4, 4); piece = march_float_to_string((double)f); break; }
            case 1: { double d;   memcpy(&d, pa + (size_t)i * 8, 8); piece = march_float_to_string(d); break; }
            case 2: { int32_t x;  memcpy(&x, pa + (size_t)i * 4, 4); piece = march_int_to_string((int64_t)x); break; }
            case 3: { int64_t x;  memcpy(&x, pa + (size_t)i * 8, 8); piece = march_int_to_string(x); break; }
            default: { uint8_t x; memcpy(&x, pa + (size_t)i, 1);      piece = march_int_to_string((int64_t)x); break; }
        }
        void *next = march_string_concat(acc, piece);
        march_decrc(acc); march_decrc(piece);
        acc = next;
        if (i + 1 < n) {
            void *sep = march_string_lit(", ", 2);
            next = march_string_concat(acc, sep);
            march_decrc(acc); march_decrc(sep);
            acc = next;
        }
    }
    {
        void *close = march_string_lit("]", 1);
        void *next = march_string_concat(acc, close);
        march_decrc(acc); march_decrc(close);
        acc = next;
    }
    return acc;
}

/* Format a March value as a human-readable string.
   Handles tagged immediates (low bit == 1), actor Pids, and heap objects. */
void *(*march_render_dyn_hook)(void *v, int repr) = NULL;

void *march_value_to_string(void *v) { return march_value_to_string_mode(v, 0); }
void *march_value_to_string_repr(void *v) { return march_value_to_string_mode(v, 1); }

void *march_value_to_string_mode(void *v, int repr) {
    if (!v) return march_string_lit("nil", 3);
    /* Tagged immediate: low bit == 1 → extract integer value via arithmetic
     * right-shift of the raw pointer bits (sign-preserving). */
    if (((uintptr_t)v & 1u) != 0) {
        int64_t n = (intptr_t)v >> 1;
        return march_int_to_string(n);
    }
    /* Inline (SSO) string: bit63 set, low bit clear.  This is a VALUE, not an
     * address, so it MUST be classified before anything dereferences v — and
     * before IS_HEAP_PTR, which the encoding is deliberately built to fail
     * (march_runtime.h's small-string section).  Inline strings are
     * refcount-free, so returning v unchanged already satisfies the +1
     * contract.  Missing this arm made every erased short string fall through
     * to the h->tag load below and SIGSEGV. */
    if (march_str_is_inline(v)) return v;
    /* Not a heap pointer and not one of the immediate encodings: there is no
     * header to read, so print the bits rather than dereferencing them.  This
     * is the last line of defence for a value that reached an erased slot in a
     * non-uniform representation (raw Float bits were the historical source —
     * see rec_box_erased_float in march_extras.c, which now prevents it). */
    if (!IS_HEAP_PTR(v)) {
        char buf[64];
        int n = snprintf(buf, sizeof(buf), "#<value:0x%llx>",
                         (unsigned long long)(uintptr_t)v);
        return march_string_lit(buf, n);
    }
    march_hdr *h = (march_hdr *)v;
    int32_t tag = h->tag;
    /* String heap cell: every march_string carries MARCH_STRING_TAG at the
     * tag word, so to_string on a value whose static type erased to a TVar but
     * actually holds a string returns the string verbatim (identity), matching
     * the interpreter — instead of misreading the layout (len-as-tag) and
     * printing "#<tag:len>".  Result is +1: alias the borrowed input.
     *
     * Tested BEFORE the actor-Pid lookup below: this is the hot case now that
     * Show$String.show routes through here (lib/tir/lower.ml), and an actor's
     * heap cell always carries an ordinary ctor/record tag (>= 0), never one of
     * the reserved negative sentinels — so the reorder cannot change a verdict. */
    if (tag == MARCH_STRING_TAG) { march_incrc(v); return v; }
    /* Boxed float in an erased slot: render the value, not "#<tag:-3>"
     * (float-boxing design; also closes a cousin of the to_string-on-erased
     * divergence). */
    if (tag == MARCH_FLOAT_TAG) return march_float_to_string(march_unbox_float(v));
    /* Boxed SIMD vector in an erased slot: render lane-for-lane like
       impl Show(<Type>), not "#<tag:-4>" — see march_simd_to_string. */
    if (tag == MARCH_SIMD_TAG) return march_simd_to_string(v);
    /* A payload atom (`:ok(7)`) in an erased slot. */
    if (tag == MARCH_ATOM_TAG) return march_atom_value_to_string(v);
    /* A handle box (march_handle.c) in an erased slot: its type by kind, and
     * whether it is closed -- never the descriptor number. */
    if (tag == MARCH_HANDLE_TAG) {
        char buf[64];
        int n = snprintf(buf, sizeof(buf), "#<%s%s>",
                         march_handle_kind_name(march_handle_kind(v)),
                         march_handle_is_closed(v) ? " closed" : "");
        return march_string_lit(buf, n);
    }
    /* Check if this pointer is an actor (live, or dead with its record
     * still held) → display as Pid(n).  A live meta not yet spawned prints
     * Pid(0), as it always did. */
    march_reclaim_enter();
    march_actor_meta *meta = find_meta(v);
    int is_actor = meta != NULL;
    march_pid_entry *pe = meta ? meta->pe : tomb_lookup(v);
    int64_t pid_index = pe_pid_or_0(pe);
    march_reclaim_exit();
    if (is_actor || pe) {
        char buf[64];
        int n = snprintf(buf, sizeof(buf), "Pid(%lld)", (long long)pid_index);
        return march_string_lit(buf, n);
    }
    /* A boxed ADT whose header carries a type id (see march_hdr_type_id):
     * the constructor-name table can render it by name even though no static
     * type reached this call.  Only consulted for an ordinary ctor tag, and
     * only once some compilation unit has registered its descriptor. */
    if (tag >= 0 && march_render_dyn_hook) {
        void *r = march_render_dyn_hook(v, repr);
        if (r) return r;
    }
    char buf[128];
    int n = snprintf(buf, sizeof(buf), "#<tag:%d>", tag);
    return march_string_lit(buf, n);
}

/* ── Resource ownership ──────────────────────────────────────────────── */

/* own(pid, value): register a linear resource with an actor for cleanup.
 * Compiled stub — full implementation requires Drop trait dispatch at runtime. */
void march_own(void *pid, void *value) {
    (void)pid; (void)value;
    /* TODO: look up Drop impl for value's type and call register_resource */
}

/* ── Time builtins ───────────────────────────────────────────────────── */

double march_unix_time(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/* Milliseconds since the Unix epoch.  Deliberately NOT
 * `(int64_t)(march_unix_time() * 1000.0)`: a double carries 53 bits of
 * mantissa, so once the epoch reaches ~2^53 nanoseconds of precision the
 * seconds-as-double round trip starts dropping sub-millisecond bits and two
 * reads a millisecond apart can come back equal.  Compute in integers instead,
 * which is also what the interpreter's `int_of_float (gettimeofday () *. 1000.)`
 * gets right by accident at today's magnitudes. */
int64_t march_unix_time_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

/* Peak resident set size of this process, in BYTES on every platform.
 * getrusage reports ru_maxrss in BYTES on macOS and KILOBYTES on Linux;
 * normalising here means no caller can repeat the 1024x error that
 * bench/run_string_bench.sh documents. */
int64_t march_peak_rss_bytes(void) {
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) != 0) return 0;
#if defined(__APPLE__)
    return (int64_t)ru.ru_maxrss;
#else
    return (int64_t)ru.ru_maxrss * 1024;
#endif
}

/* ── TypedArray builtins ─────────────────────────────────────────────── */
/* TypedArray is a heap object with layout:
 *   [rc:i64][tag:i32][pad:i32][len:i64][cap:i64][elements: void*[]]
 * Each element slot is 8 bytes — can hold i64, double (bitcast), or ptr.
 *
 * SAFETY INVARIANTS (maintained by all functions below):
 *   1. All index arguments must satisfy 0 <= i < len (checked at entry).
 *   2. len*8 must not overflow int64_t (checked in typed_array_alloc).
 *   3. Closure arguments to map/filter/fold must be non-NULL; callers are
 *      responsible for passing a valid March closure object.
 *
 * Closure layout assumed by map/filter/fold:
 *   offset  0: i64  rc / tag word
 *   offset  8: ptr  function pointer (called as fn(closure, arg, ...))
 *   offset 16+: captured environment fields
 * The compiler always emits closures with this layout via lower.ml. */
#define TYPED_ARRAY_HDR_SIZE (16 + 8 + 8)  /* hdr + len + cap */

static void *typed_array_alloc(int64_t len) {
    /* Bug fix: len * 8 can overflow int64_t for len > INT64_MAX/8, producing a
     * tiny allocation whose writes later corrupt adjacent heap objects. */
    int64_t body;
    if (__builtin_mul_overflow(len, (int64_t)8, &body)) {
        fputs("march: runtime error: array too large (allocation overflow)\n", stderr); exit(1);
    }
    size_t sz = (size_t)(TYPED_ARRAY_HDR_SIZE + body);
    void *arr = march_alloc((int64_t)sz);
    /* Its own tag, so a free releases the elements (march_run_resource_dtor).
     * Every caller fills all [len] slots before the array is published. */
    ((march_hdr *)arr)->tag = MARCH_TYPED_ARR_TAG;
    *(int64_t *)((char *)arr + 16) = len;   /* len field */
    *(int64_t *)((char *)arr + 24) = len;   /* cap field */
    return arr;
}

/* Index bounds check shared by get/set.  Aborts with a clear message rather
 * than silently reading or writing adjacent heap memory. */
static void typed_array_check_bounds(int64_t i, int64_t len) {
    if (i < 0 || i >= len) {
        fprintf(stderr,
            "march: runtime error: array index out of bounds (index %lld, length %lld)\n",
            (long long)i, (long long)len);
        exit(1);
    }
}

/* Dispatch a 1-argument closure stored in a March closure object.
 * Layout: fn ptr at byte offset +16 of the closure (field[0]; see
 * march_hdr's 16-byte header ahead of the closure's own fields — the same
 * offset clo_apply_ptr below uses); closure is passed as the first argument
 * so the function can access its captured environment. */
static inline void *call_closure_1(void *clo, void *arg) {
    void *(*fn)(void*, void*) = *(void *(**)(void*, void*))((char *)clo + 16);
    return fn(clo, arg);
}

static inline int64_t call_closure_1_int(void *clo, void *arg) {
    int64_t (*fn)(void*, void*) = *(int64_t (**)(void*, void*))((char *)clo + 16);
    return fn(clo, arg);
}

static inline void *call_closure_2(void *clo, void *a, void *b) {
    void *(*fn)(void*, void*, void*) = *(void *(**)(void*, void*, void*))((char *)clo + 16);
    return fn(clo, a, b);
}

/* ── Signal.watch: deferred signal dispatch (compiled runtime) ──────────
 * One watcher closure per stable signal code 0-4 (Term Int Hup Usr1 Usr2 —
 * see stdlib/signal.march, which translates the `Sig` enum to these codes and
 * wraps the handler in a 1-arg discard thunk, so the watcher is a standard
 * 1-arg closure invoked via call_closure_1 with a dummy argument).
 *
 * The OS handler `march_signal_dispatch` runs in async-signal context and does
 * ONLY atomic flag stores — no allocation, no March code.  A drain point in
 * the scheduler / HTTP loops calls `march_signal_drain`, which runs the March
 * closure inline on a normal stack (the drain runs from the loop body, never
 * from the signal handler).  The OS handler itself is installed SA_ONSTACK —
 * see march_install_async_signal for why that is not optional.
 *
 * The code of the preemption signal -- Usr1 (3) unless MARCH_PREEMPT_SIGNAL
 * moved it (march_preempt_signal, march_scheduler.c) -- is RESERVED and cannot
 * be watched in compiled programs; march_signal_watch refuses it.  Term/Int (0/1) suppress the
 * default graceful shutdown on the first delivery while watched, and escape to
 * shutdown (g_http_shutdown) on the second. */
static void *_Atomic g_signal_handlers[5] = { NULL, NULL, NULL, NULL, NULL };
static _Atomic int   g_signal_pending[5]  = { 0, 0, 0, 0, 0 };
static _Atomic int   g_signal_seen[5]     = { 0, 0, 0, 0, 0 };

/* Graceful-shutdown flag.  The strong definition lives in march_http.c; this
 * WEAK definition provides the symbol for the REPL/JIT runtime-only build, where
 * march_http.c is absent (the JIT compiles march_runtime.c standalone, and the
 * signal dispatcher below references this flag).  When both TUs are linked (the
 * normal full build), march_http.c's strong definition overrides this one — no
 * duplicate symbol.  Set by the unwatched Term/Int path and by the
 * watched-signal second-delivery escape hatch. */
__attribute__((weak)) _Atomic int g_http_shutdown = 0;

static int march_signal_os_of_code(int code) {
    switch (code) {
        case 0: return SIGTERM; case 1: return SIGINT; case 2: return SIGHUP;
        case 3: return SIGUSR1; case 4: return SIGUSR2; default: return -1;
    }
}
static int march_signal_code_of_os(int sig) {
    switch (sig) {
        case SIGTERM: return 0; case SIGINT: return 1; case SIGHUP: return 2;
        case SIGUSR1: return 3; case SIGUSR2: return 4; default: return -1;
    }
}

/* Install [handler] for [sig] so the kernel builds its signal frame on the
 * per-thread alternate stack (SA_ONSTACK), with signal()'s BSD restart
 * semantics (SA_RESTART).  Used for every runtime handler of a signal that can
 * arrive while a green thread is running (Signal.watch, the HTTP server's
 * Term/Int shutdown handler).
 *
 * SA_ONSTACK is load-bearing, not a nicety.  A signal delivered on a scheduler
 * thread lands on whatever stack is current, and that is usually a green
 * thread's: only MARCH_STACK_INITIAL (4 KiB) of it is committed, the rest is
 * PROT_NONE and grows lazily through the SIGSEGV handler.  The kernel cannot
 * take that fault while building the frame, so a frame that does not fit
 * below SP is fatal: Linux force-sends SIGSEGV with si_code SI_KERNEL (128)
 * and si_addr 0, which the growth handler rightly reports as "fault outside
 * its stack".  On linux/aarch64 the rt_sigframe alone is ~4.6 KiB (its
 * uc_mcontext reserves a full 4096-byte __reserved area), so it can NEVER fit
 * in a fresh green stack and test/native/signal_watch.march died 40/40 there;
 * x86_64 and macOS frames are small enough to fit by luck of headroom.
 * Scheduler threads all have a 64 KiB altstack (setup_alt_stack); a thread
 * without one simply gets the frame on its current (ordinary) stack. */
void march_install_async_signal(int sig, void (*handler)(int)) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_ONSTACK | SA_RESTART;
    sigaction(sig, &sa, NULL);
}

/* Async-signal-safe: only atomic stores; no alloc, no March code. */
static void march_signal_dispatch(int sig) {
    int code = march_signal_code_of_os(sig);
    if (code < 0) return;
    if (atomic_load_explicit(&g_signal_handlers[code], memory_order_acquire)) {
        /* Watched: defer to the drain.  Term/Int escape to graceful shutdown
         * only on a second delivery (the Ctrl-C-twice escape hatch). */
        if ((code == 0 || code == 1)
                && atomic_load_explicit(&g_signal_seen[code], memory_order_relaxed))
            atomic_store_explicit(&g_http_shutdown, 1, memory_order_relaxed);
        atomic_store_explicit(&g_signal_pending[code], 1, memory_order_relaxed);
        atomic_store_explicit(&g_signal_seen[code], 1, memory_order_relaxed);
    } else if (code == 0 || code == 1) {
        /* Unwatched Term/Int → graceful shutdown (matches http_signal_handler). */
        atomic_store_explicit(&g_http_shutdown, 1, memory_order_relaxed);
    }
}

/* Run all pending watchers on the current (normal) stack.  Called from the
 * scheduler loop and the HTTP event loops — NEVER from signal context.  The
 * atomic exchange coalesces repeated pre-drain deliveries into one call. */
void march_signal_drain(void) {
    for (int code = 0; code < 5; code++) {
        if (atomic_exchange_explicit(&g_signal_pending[code], 0,
                                     memory_order_acq_rel)) {
            void *clo = atomic_load_explicit(&g_signal_handlers[code],
                                             memory_order_acquire);
            if (clo) {
                /* March closure ABI (see march_thunk_trampoline): the apply fn
                 * ptr lives at byte offset +16 and takes (closure, int64 arg).
                 * The watcher is a 1-arg discard thunk, so the arg is a dummy.
                 * Calling does not consume the closure — the watcher stays
                 * registered for the next delivery.
                 *
                 * RC contract: this is DIFFERENT from the map/fold builtins'
                 * transfer-once-consume-once contract (native_int_arr_map et
                 * al.) — [clo] is a LONG-LIVED reference held in
                 * g_signal_handlers, called an unbounded number of times
                 * (once per delivery, across the program's whole lifetime),
                 * and released only by march_signal_watch's replace/unwatch
                 * decrc, never here. But since insert_apply_fn_clo_drop
                 * (lib/tir/perceus.ml) makes a CAPTURING watcher's apply
                 * function release its $clo reference on every call, this
                 * call would free the closure on the FIRST delivery and the
                 * table would hold a dangling pointer for the second —
                 * reproduced with a watcher closing over a captured value,
                 * raised twice: clean SIGSEGV on delivery 2, every run.
                 * march_incrc balances that per-call drop, leaving the
                 * table's one held reference untouched no matter how many
                 * times this fires. */
                typedef void *(*apply_fn_t)(void *, int64_t);
                apply_fn_t apply = *(apply_fn_t *)((char *)clo + 16);
                march_incrc(clo);
                apply(clo, (int64_t)0);
            }
        }
    }
}

/* Test seam (test/test_signal_watch.c): when non-NULL, called by
 * march_signal_watch immediately after the new watcher is published, i.e. at
 * the point where a concurrent delivery would be deferred to it.  Lets a test
 * land a signal exactly in the registration window.  Never set in programs. */
void (*march_signal_watch_test_hook)(int64_t code) = NULL;

/* Register a watcher.  The closure is passed OWNED (Perceus: the borrow pass
 * marks this call site as consuming), so we keep its reference in the table
 * and release it on replace / unwatch. */
void march_signal_watch(int64_t code, void *clo) {
    if (code < 0 || code > 4) { if (clo) march_decrc(clo); return; }
    /* The code that maps to the preemption signal is reserved: SIGUSR1 (code
     * 3) by default, whichever signal $MARCH_PREEMPT_SIGNAL chose otherwise
     * (none of the five if it chose a real-time signal). */
    if (code == march_signal_code_of_os(march_preempt_signal())) {
        static const char *names[5] = { "Term", "Int", "Hup", "Usr1", "Usr2" };
        fprintf(stderr,
            "march: Signal.watch(%s) is unsupported in compiled programs — "
            "SIG%s is reserved for the scheduler's green-thread preemption "
            "(set MARCH_PREEMPT_SIGNAL to move it); the watcher is ignored.\n",
            names[code], code == 3 ? "USR1" : code == 4 ? "USR2" : names[code]);
        if (clo) march_decrc(clo);
        return;
    }
    /* Reset the per-signal state BEFORE publishing the watcher.  Once the
     * exchange below makes the slot non-NULL, march_signal_dispatch (already
     * the OS handler on a re-watch) defers deliveries to `pending`; a clear
     * AFTER that point would wipe a delivery that landed in between, silently
     * dropping it.  Clearing first means only deliveries that precede this
     * registration are discarded.  Relaxed is enough: the acq_rel exchange
     * orders these stores before the watcher becomes visible, and the handler
     * interrupting this thread observes program order anyway. */
    atomic_store_explicit(&g_signal_seen[code], 0, memory_order_relaxed);
    atomic_store_explicit(&g_signal_pending[code], 0, memory_order_relaxed);
    void *old = atomic_exchange_explicit(&g_signal_handlers[code], clo,
                                         memory_order_acq_rel);
    if (march_signal_watch_test_hook) march_signal_watch_test_hook(code);
    if (old) march_decrc(old);
    /* Overrides any prior Term/Int shutdown handler with the watcher-aware
     * one.  Must be SA_ONSTACK: see march_install_async_signal. */
    march_install_async_signal(march_signal_os_of_code((int)code),
                               march_signal_dispatch);
}

/* Remove a watcher, restoring the signal's default disposition. */
void march_signal_unwatch(int64_t code) {
    if (code < 0 || code > 4
        || code == march_signal_code_of_os(march_preempt_signal())) return;
    void *old = atomic_exchange_explicit(&g_signal_handlers[code], NULL,
                                         memory_order_acq_rel);
    if (old) march_decrc(old);
    atomic_store_explicit(&g_signal_pending[code], 0, memory_order_relaxed);
    atomic_store_explicit(&g_signal_seen[code], 0, memory_order_relaxed);
    signal(march_signal_os_of_code((int)code), SIG_DFL);
}

/* Send a signal to our own process (Signal.raise) — the symmetric trigger,
 * useful for self-scheduled work and for testing watchers. */
void march_signal_raise_self(int64_t code) {
    int os = march_signal_os_of_code((int)code);
    if (os >= 0) kill(getpid(), os);
}

/* RC contract (the typed_array_ builtins, borrow.ml's extern_borrow_table;
 * create, which stores its default value, is the owned exception):
 * the source array / list / mask is BORROWED -- never stored
 * or freed here, the caller drops it after its last use -- and every element
 * copied into a fresh array or list gets its own reference (march_incrc; a
 * no-op on a tagged immediate).  Before 2026-10-07 the sources were owned and
 * never released (one leaked array or list per call), and the copies took no
 * reference, which only stayed safe because nothing released the source. */
void *march_typed_array_from_list(void *list) {
    /* Count list length first */
    int64_t n = 0;
    void *tmp = list;
    while (*(int32_t *)((char *)tmp + 8) == 1) {
        n++;
        tmp = *(void **)((char *)tmp + 24);
    }
    void *arr = typed_array_alloc(n);
    void *cur = list;
    for (int64_t i = 0; i < n; i++) {
        void *elem = *(void **)((char *)cur + 16);
        march_incrc(elem);   /* the list keeps its element */
        *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8) = elem;
        cur = *(void **)((char *)cur + 24);
    }
    return arr;
}

void *march_typed_array_to_list(void *arr) {
    int64_t len = *(int64_t *)((char *)arr + 16);
    /* Build list in reverse order, then it's correct */
    void *lst = make_nil();
    for (int64_t i = len - 1; i >= 0; i--) {
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
        /* The cons cell owns its head and releases it when the list dies;
         * the array still holds the element, so the cell needs its own +1
         * (same reasoning as march_typed_array_get). */
        march_incrc(elem);
        lst = make_cons(elem, lst);
    }
    return lst;
}

int64_t march_typed_array_length(void *arr) {
    return *(int64_t *)((char *)arr + 16);
}

/* Returns an OWNED reference: the element stays in the array, so the caller
 * gets its own +1.  It used to return the bare slot, which only stayed
 * balanced because every consumer that received it was (wrongly) treated as
 * consuming a reference it never released -- `==`, string_length, to_string.
 * Once those borrow (borrow.ml), a borrowed consumer releases its dead-after
 * argument, and a bare slot would be freed under the array.  A tagged
 * immediate needs no reference (march_incrc ignores it). */
void *march_typed_array_get(void *arr, int64_t i) {
    int64_t len = march_typed_array_length(arr);
    typed_array_check_bounds(i, len);
    void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
    march_incrc(elem);
    return elem;
}

void *march_typed_array_set(void *arr, int64_t i, void *val) {
    int64_t len = march_typed_array_length(arr);
    typed_array_check_bounds(i, len);
    void *new_arr = typed_array_alloc(len);
    for (int64_t j = 0; j < len; j++) {
        if (j == i) continue;
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + j * 8);
        march_incrc(elem);   /* [arr] keeps its element */
        *(void **)((char *)new_arr + TYPED_ARRAY_HDR_SIZE + j * 8) = elem;
    }
    /* [val] is owned (consumed): its reference moves into the slot. */
    *(void **)((char *)new_arr + TYPED_ARRAY_HDR_SIZE + i * 8) = val;
    return new_arr;
}

void *march_typed_array_create(int64_t len, void *default_val) {
    void *arr = typed_array_alloc(len);
    /* [default_val] is OWNED (create stays in extern_owned_builtins): the
     * transferred reference fills slot 0 and every other slot takes its own,
     * so each slot owns one.  An empty array stores nothing and releases it. */
    if (len <= 0) { march_decrc(default_val); return arr; }
    for (int64_t i = 0; i < len; i++) {
        if (i > 0) march_incrc(default_val);
        *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8) = default_val;
    }
    return arr;
}

/* typed_array_slice(arr, start, len): a fresh array holding a COPY of the
 * clamped range, never an alias of [arr].
 *
 * Bounds CLAMP, matching the interpreter (eval_builtins.ml) exactly, and never
 * fail:  s = max 0 (min start alen);  e = max s (min (s + len) alen).
 * So a negative start reads from 0, a start at/after the end or a
 * non-positive len gives an empty array, and a len running past the end
 * stops at the end. [s + len] is computed without overflow (the interpreter's
 * 63-bit ints wrap there; a huge len here simply means "to the end").
 *
 * RC contract: [arr] is BORROWED (borrow.ml's extern_borrow_table): this
 * function neither stores nor releases it, and the caller drops it after its
 * last use. Each copied element gets its own reference (march_incrc; a no-op
 * on a tagged immediate), since the slice owns its slots independently of
 * [arr], which may be freed first. */
void *march_typed_array_slice(void *arr, int64_t start, int64_t len) {
    int64_t alen = march_typed_array_length(arr);
    int64_t s = start < 0 ? 0 : (start > alen ? alen : start);
    int64_t avail = alen - s;                       /* >= 0 */
    int64_t n = len <= 0 ? 0 : (len > avail ? avail : len);
    void *out = typed_array_alloc(n);
    for (int64_t i = 0; i < n; i++) {
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + (s + i) * 8);
        march_incrc(elem);
        *(void **)((char *)out + TYPED_ARRAY_HDR_SIZE + i * 8) = elem;
    }
    return out;
}

/* RC contract: [f] arrives as ONE transferred (owned) reference — Perceus
 * inserts an EIncRC at the March call site iff the caller still needs [f]
 * afterward (confirmed via TIR: `inc_rc closure; NativeArray.map_int(a1,
 * closure)` when `closure` is called again later), meaning a last-use call
 * site transfers its only reference here with no extra protection.
 *
 * But [f]'s apply function is called ONCE PER ELEMENT here, and — since
 * lib/tir/perceus.ml's insert_apply_fn_clo_drop — a CAPTURING closure's
 * apply function releases $clo internally on every single call.  Without
 * the march_incrc below, element 0's call already frees [f] (if the
 * caller's reference was the only one) and every subsequent element calls
 * through freed memory: SIGABRT/SIGTRAP, reproduced by
 * test/native/native_arr_map_inline_capture.march.  march_incrc(f) before
 * each call balances that call's internal drop, and the final
 * march_decrc(f) releases the one reference this function was transferred
 * — net effect over the whole loop is identical to the pre-drop behaviour,
 * where calling never touched f's rc at all. */
void *march_typed_array_map(void *arr, void *f) {
    int64_t len = march_typed_array_length(arr);
    void *new_arr = typed_array_alloc(len);
    for (int64_t i = 0; i < len; i++) {
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
        march_incrc(f);
        march_clo_arg_retain(elem);   /* the array keeps its element */
        void *result = call_closure_1(f, elem);
        *(void **)((char *)new_arr + TYPED_ARRAY_HDR_SIZE + i * 8) = result;
    }
    march_decrc(f);
    return new_arr;
}

/* typed_array_filter(arr, mask): keep elements of arr where the parallel
 * TypedArray(Bool) mask is true.  Bool elements are tagged scalars:
 * true=(1<<1)|1=3, false=(0<<1)|1=1; raw >> 1 gives the actual boolean. */
void *march_typed_array_filter(void *arr, void *mask) {
    int64_t len  = march_typed_array_length(arr);
    int64_t mlen = march_typed_array_length(mask);
    if (len != mlen) {
        fprintf(stderr,
            "march: typed_array_filter: array length %lld != mask length %lld\n",
            (long long)len, (long long)mlen); exit(1);
    }
    int64_t body;
    if (__builtin_mul_overflow(len, (int64_t)8, &body)) {
        fputs("march: runtime error: array too large (filter overflow)\n", stderr); exit(1);
    }
    void **temp = malloc((size_t)body);
    if (!temp && len > 0) { fputs("march: out of memory\n", stderr); exit(1); }
    int64_t count = 0;
    for (int64_t i = 0; i < len; i++) {
        int64_t raw_bool = *(int64_t *)((char *)mask + TYPED_ARRAY_HDR_SIZE + i * 8);
        if (raw_bool >> 1) {
            void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
            march_incrc(elem);   /* [arr] keeps its element */
            temp[count++] = elem;
        }
    }
    void *new_arr = typed_array_alloc(count);
    memcpy((char *)new_arr + TYPED_ARRAY_HDR_SIZE, temp, (size_t)(count * 8));
    free(temp);
    return new_arr;
}

/* Release a fold's PREVIOUS accumulator when the closure did not. [prev] is
 * the accumulator just handed to the closure, [acc] the fold's INITIAL
 * accumulator.
 *
 * A closure call consumes its heap arguments (march_clo_arg_retain in
 * march_runtime.h), so a non-Float [prev] is the callee's to release or to
 * hand back as [result]; this loop owns nothing more, and may not even look
 * at it again: the callee may already have freed it. That is why the Float
 * test is taken BEFORE the call ([fold_acc_is_float], passed in as
 * [prev_is_float]) — reading [prev]'s tag afterwards is a use-after-free
 * (caught by ASAN on native_arr_fold_acc_leak_probe).
 *
 * A boxed Float is the exception: a closure callee never spends the caller's
 * reference to it. An apply fn with a Float param unboxes it in its prologue
 * and re-boxes any Float it returns; one whose param is erased (TVar) takes its
 * own reference first (march_clo_param_own), so even handing [prev] straight
 * back as [result] returns a second reference. A Float [prev] is therefore
 * still ours after the call, and released whether or not it is [result]. Until
 * 2026-09-30 this skipped prev == result, on the theory that the callee had
 * handed our own reference back; an erased callee that ignored [prev] freed it
 * instead (specs/progress/2026-09-30-native-float-arr-fold-unused-elem-double-free.md).
 *
 * [acc] used to be excluded here too, on the intuition that the fold's INITIAL
 * accumulator belongs to the caller. It does not: every one of these helpers
 * is classified in [extern_owned_builtins], so the caller TRANSFERS its
 * reference, and the call site's boxed-generic-param coercion
 * (Llvm_builtins.builtin_boxed_generic_params_tbl) makes that box FRESH at
 * every call -- `fold_float(a, 0.0, f)` emits a march_alloc_float whose only
 * owner is the call. Excluding it leaked exactly one box per call, independent
 * of length (4/16/64/256 elements all grew by the same amount over 2,000
 * calls), which is what gave the leak away as a boundary cost rather than a
 * per-element one. Dropping the exclusion makes the helper honour the owned
 * convention it is declared under. A zero-length fold never enters the loop,
 * so [acc] is handed straight back as [result] and the caller releases it
 * once. See
 * specs/todos/2026-09-16-native-float-arr-fold-leaks-two-boxes-per-call.md.
 *
 * Pinned by test/native/native_arr_fold_acc_leak_probe.march: the Float and
 * String accumulator legs (leak direction) and the identity + element-alias
 * legs (double-free direction). */
static inline int fold_acc_is_float(void *prev) {
    return IS_HEAP_PTR(prev) && ((march_hdr *)prev)->tag == MARCH_FLOAT_TAG;
}

static inline void fold_release_prev_acc(void *prev, int prev_is_float) {
    if (!prev_is_float) return;
    march_decrc(prev);
}

/* RC contract identical to march_typed_array_map above: [f] is one
 * transferred reference, called once per element, march_incrc before each
 * call balances that call's internal $clo drop, final march_decrc releases
 * the transferred reference. */
void *march_typed_array_fold(void *arr, void *acc, void *f) {
    int64_t len = march_typed_array_length(arr);
    void *result = acc;
    for (int64_t i = 0; i < len; i++) {
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
        void *prev = result;
        int prev_is_float = fold_acc_is_float(prev);
        march_incrc(f);
        /* Unlike every other fold helper here, [elem] is a pointer the ARRAY
         * owns (the int/i32/u8 helpers wire-tag an immediate; the f64/f32
         * helpers box a fresh one and release it themselves), and the call
         * consumes it, so the callee gets its own reference. That also makes
         * a closure that hands the element straight back (`fn (acc, x) -> x`)
         * return a reference this loop owns. */
        march_clo_arg_retain(elem);
        result = call_closure_2(f, prev, elem);
        fold_release_prev_acc(prev, prev_is_float);
    }
    march_decrc(f);
    return result;
}

/* ── Native int/float arrays ──────────────────────────────────────────── */
/* NATIVE_ARR_HDR / NATIVE_ELEM_* and the layout they describe are declared
 * once in march_runtime.h so march_extras.c can share them without a second
 * #define. */

static void *native_arr_alloc(int64_t len, int64_t elem_size, uint8_t kind) {
    if (len < 0) { fputs("march: native array: negative length\n", stderr); exit(1); }
    int64_t body;
    if (__builtin_mul_overflow(len, elem_size, &body) ||
        body > INT64_MAX - NATIVE_ARR_HDR) {
        fputs("march: native array: array too large\n", stderr); exit(1);
    }
    void *arr = march_alloc(NATIVE_ARR_HDR + body);
    /* march_alloc returns 16-aligned memory and NATIVE_ARR_HDR is a multiple
     * of 16, so data is unconditionally 16-aligned — assert it so a future
     * allocator change fails loudly instead of faulting a vector load. */
    if ((((uintptr_t)arr + NATIVE_ARR_HDR) & 15) != 0) {
        fputs("march: native array: misaligned allocation\n", stderr); exit(1);
    }
    ((march_hdr *)arr)->tag = MARCH_NATIVE_ARR_TAG;
    *(int64_t *)((char *)arr + 16) = len;
    /* Whole kind word: march_alloc does not zero, and only byte 24 carries
     * the kind -- bytes 25..31 are header padding nothing may read as
     * garbage.  The element body (NATIVE_ARR_HDR..) is the caller's to fill;
     * every *_alloc_raw consumer (the inline nmap loops, the SIMD set copy
     * path, Bytes->u8) writes all `len` elements. */
    *(int64_t *)((char *)arr + 24) = 0;
    *(uint8_t *)((char *)arr + 24) = kind;
    return arr;
}

/* Closure calling helpers (fn_ptr at field[0] = offset 16 from object).
 *
 * All March closures — including a bare `fn x -> ...` lambda — present the
 * uniform erased-ptr ABI documented at llvm_calls.ml's clo_wrap_define /
 * is_apply_fn: the fn pointer takes/returns `ptr`, with scalars (Int/Bool)
 * wire-tagged `(n<<1)|1` and Float args/returns boxed via
 * march_alloc_float/march_unbox_float. There is no native-typed variant to
 * call into — a closure is never compiled with a `double(void*,double)` or
 * raw `int64_t(void*,int64_t)` signature.
 *
 * Reinterpreting the fn pointer as such a native signature (the previous
 * implementation here) happened to limp along for ints, because a raw
 * untagged int64 and a tagged wire value both occupy one GPR-width slot at
 * the C ABI level — silently wrong for odd inputs/outputs, since the callee
 * unconditionally treats the low bit as the tag. For doubles it is not even
 * register-compatible: floats pass in FP/vector registers while the wire
 * ABI expects a boxed pointer in a GPR, so the argument and return value are
 * both total garbage — this is what crashed native_float_arr_map. */
static inline void *clo_apply_ptr(void *clo, void *arg) {
    void *(*fn)(void*, void*) = *(void *(**)(void*, void*))((char *)clo + 16);
    return fn(clo, arg);
}
static inline int64_t clo_call_int_int(void *clo, int64_t x) {
    void *wire_arg = (void *)(intptr_t)((x << 1) | 1);
    void *wire_ret = clo_apply_ptr(clo, wire_arg);
    return (int64_t)(intptr_t)wire_ret >> 1;
}
/* Float boxes cross the closure ABI owned by the caller both ways: the
 * callee takes its own reference to an argument box it keeps
 * (march_clo_param_own), and returns a box the caller owns. So the argument
 * box is released after the call and the returned box after it is read --
 * exactly what native_float_arr_fold does. Before 2026-10-06 neither was
 * released: two leaked boxes per element of every runtime Float/f32 map
 * (specs/progress/2026-10-06-nativearray-builtins-leak-their-argument.md).
 * An identity callback returns the argument box itself with its own extra
 * reference, so the two releases are still balanced. */
static inline double clo_call_dbl_dbl(void *clo, double x) {
    void *arg = march_alloc_float(x);
    void *wire_ret = clo_apply_ptr(clo, arg);
    double r = march_unbox_float(wire_ret);
    march_decrc(wire_ret);
    march_decrc(arg);
    return r;
}

/* Two-argument variants for native_{int,float}_arr_map2 (a genuine 2-param
 * March lambda, e.g. `fn (a, b) -> a + b`, compiles to a 3-param apply fn:
 * ($clo, a, b) -- confirmed via -emit-llvm, not a tuple-destructured
 * single param). Same wire-tagged/boxed ABI as the 1-arg helpers above. */
static inline void *clo_apply_ptr2(void *clo, void *arg1, void *arg2) {
    void *(*fn)(void*, void*, void*) = *(void *(**)(void*, void*, void*))((char *)clo + 16);
    return fn(clo, arg1, arg2);
}
static inline int64_t clo_call_int_int_int(void *clo, int64_t x, int64_t y) {
    void *wire_x = (void *)(intptr_t)((x << 1) | 1);
    void *wire_y = (void *)(intptr_t)((y << 1) | 1);
    void *wire_ret = clo_apply_ptr2(clo, wire_x, wire_y);
    return (int64_t)(intptr_t)wire_ret >> 1;
}
static inline double clo_call_dbl_dbl_dbl(void *clo, double x, double y) {
    void *ax = march_alloc_float(x);
    void *ay = march_alloc_float(y);
    void *wire_ret = clo_apply_ptr2(clo, ax, ay);
    double r = march_unbox_float(wire_ret);
    march_decrc(wire_ret);
    march_decrc(ax);
    march_decrc(ay);
    return r;
}

/* ── Stable sort of a List by a comparator: Array.sort_by, RRB.Vec.sort_by ──
 *
 * march_list_stable_sort_by(xs, le) and march_list_sort_by_int_key(xs, key) -- the
 * builtins behind Array.sort_by / sort_by_key and RRB.Vec.sort_by /
 * sort_by_key (specs/progress/2026-09-28-array-sort-by-stable.md).
 *
 * Contract, the same as List.sort_by's: le(a, b) true means a may come
 * before b, and the sort is stable for a `<=`-style le (a total preorder):
 * equal elements keep their input order. With a strict `<` the relative
 * order of equal elements is unspecified, as it is for List.sort_by.
 *
 * The list is BORROWED (march_decrc frees a cell shallowly, so consuming a
 * list here would mean walking it): the elements are read into a flat
 * buffer, sorted, and a fresh list is built holding one new reference to
 * each element. The closure is OWNED: one reference is taken per call (a
 * call consumes the closure it is given) and ours is released at the end,
 * as native_int_arr_map does. Elements are passed to the closure in their
 * wire form, exactly as a List cell holds them (tagged Int/Bool, boxed
 * Float, pointers), each with a reference of its own: a closure call owns
 * its arguments (see ssort_le_closure).
 *
 * The algorithm is an adaptive stable merge sort, chosen because every
 * comparison is a closure call, so comparisons dominate and merging is
 * close to the minimum number of them: natural runs (ascending, or strictly
 * descending and reversed -- reversing a strictly descending run is stable)
 * are found first, runs shorter than a minimum are extended by binary
 * insertion, then adjacent runs are merged bottom-up. Each merge first
 * skips the prefix of the left run and the suffix of the right run that are
 * already in place (binary search), then copies the SMALLER of the two
 * remaining parts to a scratch buffer and merges from the end that makes
 * the merge in place: an already sorted or reversed input costs n - 1
 * comparisons and no merge. This is the run detection, extension and
 * trimmed merge of driftsort / timsort; it omits driftsort's lazy
 * "unsorted chunk + stable quicksort" path, which trades extra comparisons
 * (cheap for Rust's inlined comparators, not for a closure call) for fewer
 * moves.
 *
 * list_sort_by_int_key calls the key closure ONCE per element (not once per
 * comparison), then sorts element indices by key with the same merge sort
 * and an inline `<=` on the keys, so equal keys keep input order. */
#define SSORT_DEFINE(NAME, E, LE)                                              \
static int64_t NAME##_upper(E const *v, int64_t n, E x, void *ctx) {           \
    int64_t lo = 0, hi = n;       /* first i with !LE(v[i], x) */              \
    while (lo < hi) {                                                          \
        int64_t mid = lo + (hi - lo) / 2;                                      \
        if (LE(ctx, v[mid], x)) lo = mid + 1; else hi = mid;                   \
    }                                                                          \
    return lo;                                                                 \
}                                                                              \
static int64_t NAME##_first_ge(E const *v, int64_t n, E x, void *ctx) {        \
    int64_t lo = 0, hi = n;       /* first i with LE(x, v[i]) */               \
    while (lo < hi) {                                                          \
        int64_t mid = lo + (hi - lo) / 2;                                      \
        if (LE(ctx, x, v[mid])) hi = mid; else lo = mid + 1;                   \
    }                                                                          \
    return lo;                                                                 \
}                                                                              \
static void NAME##_insert(E *v, int64_t sorted, int64_t n, void *ctx) {        \
    for (int64_t i = sorted; i < n; i++) {                                     \
        E x = v[i];                                                            \
        int64_t at = NAME##_upper(v, i, x, ctx);                               \
        memmove(v + at + 1, v + at, (size_t)(i - at) * sizeof(E));             \
        v[at] = x;                                                             \
    }                                                                          \
}                                                                              \
/* merge v[a..m) and v[m..b), both sorted; buf holds >= (b - a) / 2 + 1 */     \
static void NAME##_merge(E *v, int64_t a, int64_t m, int64_t b, E *buf,        \
                         void *ctx) {                                          \
    if (LE(ctx, v[m - 1], v[m])) return;          /* already in order */       \
    int64_t i = a + NAME##_upper(v + a, m - a, v[m], ctx);                     \
    int64_t j = m + NAME##_first_ge(v + m, b - m, v[m - 1], ctx);              \
    int64_t la = m - i, lb = j - m;                                            \
    if (la <= lb) {                                                            \
        memcpy(buf, v + i, (size_t)la * sizeof(E));                            \
        int64_t o = i, x = 0, y = m;                                           \
        while (x < la && y < j) {                                              \
            if (LE(ctx, buf[x], v[y])) v[o++] = buf[x++];                      \
            else v[o++] = v[y++];                                              \
        }                                                                      \
        memcpy(v + o, buf + x, (size_t)(la - x) * sizeof(E));                  \
    } else {                                                                   \
        memcpy(buf, v + m, (size_t)lb * sizeof(E));                            \
        int64_t o = j, x = m, y = lb;                                          \
        while (x > i && y > 0) {                                               \
            if (LE(ctx, v[x - 1], buf[y - 1])) v[--o] = buf[--y];              \
            else v[--o] = v[--x];                                              \
        }                                                                      \
        memcpy(v + o - y, buf, (size_t)y * sizeof(E));                         \
    }                                                                          \
}                                                                              \
static int NAME##_sort(E *v, int64_t n, void *ctx) {                           \
    if (n < 2) return 1;                                                       \
    const int64_t minrun = 16;                                                 \
    int64_t cap = 64, r = 0;                                                   \
    int64_t *st = (int64_t *)malloc((size_t)cap * sizeof(int64_t));            \
    if (!st) return 0;                                                         \
    for (int64_t i = 0; i < n;) {                                              \
        int64_t j = i + 1;                                                     \
        if (j < n && !LE(ctx, v[i], v[j])) {                                   \
            while (j < n && !LE(ctx, v[j - 1], v[j])) j++;                     \
            for (int64_t lo = i, hi = j - 1; lo < hi; lo++, hi--) {            \
                E t = v[lo]; v[lo] = v[hi]; v[hi] = t;                         \
            }                                                                  \
        } else {                                                               \
            while (j < n && LE(ctx, v[j - 1], v[j])) j++;                      \
        }                                                                      \
        if (j - i < minrun && j < n) {                                         \
            int64_t e = i + minrun < n ? i + minrun : n;                       \
            NAME##_insert(v + i, j - i, e - i, ctx);                           \
            j = e;                                                             \
        }                                                                      \
        if (r + 2 > cap) {                                                     \
            cap *= 2;                                                          \
            int64_t *ns = (int64_t *)realloc(st, (size_t)cap * sizeof(int64_t)); \
            if (!ns) { free(st); return 0; }                                   \
            st = ns;                                                           \
        }                                                                      \
        st[r++] = i;                                                           \
        i = j;                                                                 \
    }                                                                          \
    if (r > 1) {                                                               \
        E *buf = (E *)malloc((size_t)(n / 2 + 1) * sizeof(E));                 \
        if (!buf) { free(st); return 0; }                                      \
        st[r] = n;                                                             \
        while (r > 1) {                                                        \
            int64_t w = 0;                                                     \
            for (int64_t k = 0; k < r; k += 2) {                               \
                if (k + 1 < r) NAME##_merge(v, st[k], st[k + 1], st[k + 2], buf, ctx); \
                st[w++] = st[k];                                               \
            }                                                                  \
            st[w] = n; r = w;                                                  \
        }                                                                      \
        free(buf);                                                             \
    }                                                                          \
    free(st);                                                                  \
    return 1;                                                                  \
}

/* Every closure call transfers a reference to the closure AND to each
 * argument: an apply function's parameters are all owned (Borrow pins them;
 * see Clo_flags), so a comparator that destructures a tuple releases it. The
 * list cells still hold the elements, so each call gets fresh references. */
static inline int ssort_le_closure(void *clo, void *a, void *b) {
    march_incrc(clo);
    march_incrc(a);
    march_incrc(b);
    return ((int64_t)(intptr_t)clo_apply_ptr2(clo, a, b) >> 1) != 0;
}
#define SSORT_LE_CLO(ctx, a, b) ssort_le_closure((ctx), (a), (b))
#define SSORT_LE_KEY(ctx, a, b) (((const int64_t *)(ctx))[a] <= ((const int64_t *)(ctx))[b])
SSORT_DEFINE(ssort_clo, void *, SSORT_LE_CLO)
SSORT_DEFINE(ssort_key, int64_t, SSORT_LE_KEY)

static int64_t ssort_list_len(void *lst) {
    int64_t n = 0;
    for (void *c = lst; *(int32_t *)((char *)c + 8) == 1; c = *(void **)((char *)c + 24)) n++;
    return n;
}

static void ssort_oom(const char *who) {
    fprintf(stderr, "march: %s: out of memory\n", who);
    exit(1);
}

/* Build a fresh list of v[0..n) (one new reference per element). */
static void *ssort_build_list(void **v, int64_t n) {
    void *lst = make_nil();
    for (int64_t i = n; i-- > 0;) {
        march_incrc(v[i]);
        lst = make_cons(v[i], lst);
    }
    return lst;
}

void *march_list_stable_sort_by(void *lst, void *le) {
    int64_t n = ssort_list_len(lst);
    void **v = (void **)malloc((size_t)(n > 0 ? n : 1) * sizeof(void *));
    if (!v) ssort_oom("list_stable_sort_by");
    int64_t i = 0;
    for (void *c = lst; i < n; c = *(void **)((char *)c + 24)) v[i++] = *(void **)((char *)c + 16);
    if (!ssort_clo_sort(v, n, le)) ssort_oom("list_stable_sort_by");
    void *out = ssort_build_list(v, n);
    free(v);
    march_decrc(le);
    return out;
}

void *march_list_sort_by_int_key(void *lst, void *key) {
    int64_t n = ssort_list_len(lst);
    size_t sz = (size_t)(n > 0 ? n : 1);
    void **v = (void **)malloc(sz * sizeof(void *));
    int64_t *keys = (int64_t *)malloc(sz * sizeof(int64_t));
    int64_t *idx = (int64_t *)malloc(sz * sizeof(int64_t));
    if (!v || !keys || !idx) ssort_oom("list_sort_by_int_key");
    int64_t i = 0;
    for (void *c = lst; i < n; c = *(void **)((char *)c + 24), i++) {
        v[i] = *(void **)((char *)c + 16);
        march_incrc(key);
        march_incrc(v[i]);          /* the call owns its argument */
        keys[i] = (int64_t)(intptr_t)clo_apply_ptr(key, v[i]) >> 1;
        idx[i] = i;
    }
    if (!ssort_key_sort(idx, n, keys)) ssort_oom("list_sort_by_int_key");
    void *out = make_nil();
    for (int64_t k = n; k-- > 0;) {
        march_incrc(v[idx[k]]);
        out = make_cons(v[idx[k]], out);
    }
    free(v); free(keys); free(idx);
    march_decrc(key);
    return out;
}

/* Uninitialized allocation for llvm_emit's inline map loop (native_map_inline.ml):
 * every slot is written by the loop before any read, so leaving them
 * uninitialized (unlike native_int_arr_make/native_float_arr_make, which
 * fill with a default) is safe and avoids a redundant full pass. */
void *native_int_arr_alloc_raw(int64_t len) { return native_arr_alloc(len, 8, NATIVE_ELEM_I64); }
void *native_float_arr_alloc_raw(int64_t len) { return native_arr_alloc(len, 8, NATIVE_ELEM_F64); }

void *native_int_arr_make(int64_t len, int64_t def) {
    void *arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++)
        *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8) = def;
    return arr;
}

/* Index bounds check for the NativeArray element accessors.
 *
 * Every native_*_arr_get/_set used to be a raw load/store at
 * `arr + NATIVE_ARR_HDR + i * sizeof(elem)` with no range test, so an
 * out-of-range index from SAFE March code read or wrote arbitrary heap
 * memory — `_set` worst of all, since both its FBIP in-place path and its
 * copy path stored at the unchecked offset. stdlib/native_array.march has
 * always documented "Panics if out of bounds" and the interpreter has always
 * honoured it (lib/eval/eval.ml), so this was an interp/compiled divergence
 * as well as a memory-safety hole — and one the oracle sweep could not see,
 * because it only compares programs that stay in range.
 *
 * `fn` names the accessor so the message pins WHICH one tripped, and the
 * "<fn>: index N out of bounds (len=M)" tail is byte-identical to the
 * interpreter's wording; test/native/native_arr_bounds_panic.march asserts
 * that substring for all ten accessors, so the two backends cannot drift.
 * The "march: runtime error: " prefix matches the other compiled bounds
 * panics (typed_array_check_bounds, march_simd_bounds_panic) rather than the
 * interpreter's bare form — see simd_bounds_panic.march's note that the two
 * backends deliberately differ in prefix only.
 *
 * Length lives at byte offset 16 for every native array width, which is what
 * the per-width native_*_arr_length accessors read.
 *
 * Scope: the USER-FACING accessors only. The inline map/fold fast paths
 * (llvm_emit's $mapfast$ / nmap_body clones, and the *_fold bodies here)
 * generate their own indices from a length they just read, so they are in
 * range by construction; checking them would add a branch per element to
 * exactly the loops NativeArray exists to make fast. */
static void native_arr_check_bounds(const char *fn, int64_t i, int64_t len) {
    if (i < 0 || i >= len) {
        fprintf(stderr,
            "march: runtime error: %s: index %lld out of bounds (len=%lld)\n",
            fn, (long long)i, (long long)len);
        exit(1);
    }
}

int64_t native_int_arr_length(void *arr) {
    return *(int64_t *)((char *)arr + 16);
}

int64_t native_int_arr_get(void *arr, int64_t i) {
    native_arr_check_bounds("native_int_arr_get", i, native_int_arr_length(arr));
    return *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
}

/* FBIP in-place update at unique ownership.
 *
 * [arr] is passed under the owned/consumed convention — native_int_arr_set is
 * absent from borrow.ml's extern_borrow_table, so Perceus transfers one
 * reference into this call and emits no dec_rc after it. This function
 * therefore owns exactly one reference to [arr] and is responsible for
 * releasing it.
 *
 * When that reference is the ONLY one (march_rc_is_unique: an acquire load of
 * ->rc reading 1, the same unique-ownership predicate LLVM-generated FBIP
 * `reuse … as …` uses; acquire so that a reference another thread dropped a
 * moment ago has its last reads ordered before our write, see the helper's
 * comment in march_runtime.h), we mutate the backing array in place and hand
 * our reference straight to the result: O(1), no allocation, no copy, no free.
 * That is what keeps a threaded-forward set_int accumulator flat in RSS
 * instead of leaking (or churning) a fresh 8-element copy on every call.
 *
 * When the array is SHARED (rc > 1) an alias may still observe it, so
 * copy-on-write MUST be preserved: allocate a fresh array, copy, write the new
 * value, then release our owned reference (march_decrc drops our count; the
 * alias keeps its own). The rc == 1 gate also excludes interned/immortal
 * arrays (rc >= MARCH_RC_IMMORTAL), which are never mutated in place. */
void *native_int_arr_set(void *arr, int64_t i, int64_t val) {
    native_arr_check_bounds("native_int_arr_set", i, native_int_arr_length(arr));
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8) = val;
        return arr;
    }
    int64_t len = native_int_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR, (size_t)(len * 8));
    *(int64_t *)((char *)new_arr + NATIVE_ARR_HDR + i * 8) = val;
    march_decrc(arr);
    return new_arr;
}

int64_t native_int_arr_sum(void *arr) {
    int64_t len = native_int_arr_length(arr), s = 0;
    for (int64_t i = 0; i < len; i++)
        s += *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
    return s;
}

/* Caller (DataFrame.col_native_min_max) guarantees len >= 1; empty arrays
 * never reach this loop. */
int64_t native_int_arr_min(void *arr) {
    int64_t len = native_int_arr_length(arr);
    int64_t m = *(int64_t *)((char *)arr + NATIVE_ARR_HDR);
    for (int64_t i = 1; i < len; i++) {
        int64_t v = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        if (v < m) m = v;
    }
    return m;
}

int64_t native_int_arr_max(void *arr) {
    int64_t len = native_int_arr_length(arr);
    int64_t m = *(int64_t *)((char *)arr + NATIVE_ARR_HDR);
    for (int64_t i = 1; i < len; i++) {
        int64_t v = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        if (v > m) m = v;
    }
    return m;
}

/* ── NativeArray.sort_int: in-place ipnsort-style sort ──────────────────────
 *
 * Design + measurements: specs/progress/2026-09-25-native-array-sort-narrow-widths.md
 * (5-30x libc qsort at n=5M on 7 of 8 input patterns; harness is
 * bench/c/native_sort_bench.c, which verifies every variant against qsort).
 *
 * Unstable, in place, no scratch allocation. Stability is unobservable for
 * bare i64 elements, which is what makes the unstable design free here.
 *
 * Four pieces carry the speed, and each has a regression test that goes red
 * when it is removed (test/native/native_arr_sort.march):
 *   1. a top-level full-run scan      — sorted/reversed input in O(n)
 *   2. equal-partition on a repeated pivot — low-cardinality input in O(n·log k)
 *   3. branchless Lomuto partitioning — clang emits csel, no branch misses
 *   4. an 8-element sorting network   — the small-sort base case
 * Plus a heapsort fallback at depth 2·log2(n) for the O(n log n) bound.
 */

/* The core is written once, as NSORT_DEFINE_CORE(W, T) below, and
 * instantiated for i64 (sort_int, and sort_float on 64-bit totalOrder keys)
 * and i32 (sort_i32, and sort_f32 on 32-bit totalOrder keys). Every helper is
 * suffixed with its width: nsort_heap_i64, nsort_net8_i32, ... The width-free
 * pieces (the xorshift rng and the depth-limit test hook) are shared. u8 does
 * not use the core at all: it is a counting sort (native_u8_arr_sort).
 *
 * Notes on the pieces, since comments inside a multi-line #define are awkward:
 *
 * NSORT_CSWAP_T — branchless compare-exchange. Written as a select on both
 *   slots so clang emits two csel and no branch; an `if (a > b) swap` here
 *   measured slower.
 *
 * nsort_swap_W — parameters are deliberately not named `a`/`b`:
 *   scripts/check-actor-rc-stores.sh is a grep-level guard that treats
 *   `*a = ...` as a refcount store, because an actor alias named `a` is
 *   declared elsewhere in this file.
 *
 * nsort_net8_W — optimal 19-comparator sorting network for 8 elements
 *   (Knuth 5.3.4). Verified by the 0-1 principle (256 cases) in
 *   bench/c/native_sort_bench.c.
 *
 * nsort_small_W — the n <= 32 base case, Rust's small_sort_network layout
 *   (core::slice::sort::shared::smallsort): below 18 elements one region,
 *   otherwise each half is a region; nsort_region_W presorts a region's first
 *   13 / 9 / 8 elements with an optimal network (nsort_net13_W, 45
 *   comparators; nsort_net9_W, 25; nsort_net8_W, 19 -- the last is not in
 *   Rust, whose 8-element region is plain insertion and measured 5.9x slower
 *   than net8 at n = 8) and extends it by insertion; the two halves are then
 *   merged branchlessly from both ends at once into a 32-slot stack buffer
 *   and copied back. Below 8 it is plain insertion. Replaced "net8 on every
 *   aligned block, then one insertion pass" on 2026-09-28: 2.1x faster summed
 *   over n = 2..32 on random input, and 0.74-0.80x of the old time for a
 *   whole random sort at n = 1k / 100k / 5M, with no ordered pattern slower
 *   (bench/c/native_sort_bench.c `small` and default modes; numbers in
 *   specs/progress/2026-09-28-native-sort-rust-small-sort-network.md).
 *   net9 and net13 are verified by the 0-1 principle (512 and 8192 inputs),
 *   and the whole routine by every 0/1 input for n <= 22, in that harness.
 *
 * nsort_pivot_W — pseudo-median of 9 at stride n/8 for n >= 64, median of 3
 *   below.
 *
 * nsort_part_lt_W / nsort_part_le_W — branchless Lomuto. Both slots are
 *   written unconditionally and only the output cursor advances
 *   conditionally, so there is no data-dependent branch in the loop.
 *   Elements satisfying the predicate land in v[0..ret). Do not "simplify"
 *   these into `if (pred) swap`: that reintroduces exactly the branch
 *   misprediction this shape exists to avoid, and measured ~3x slower on
 *   random input.
 *
 * nsort_break_patterns_W — pattern-breaking (pdqsort). Fixed-stride pivot
 *   sampling is defeated by periodic input: when the period divides the
 *   stride, all nine samples read the same value, every pivot is the segment
 *   minimum, and the depth limit dumps the whole array into heapsort.
 *   Measured on `i % 1000` at n=5M: 337ms without this, 38-97ms with it.
 *   Only runs on a partition that actually came out lopsided, so balanced
 *   input never pays for it. The seed is derived from the length rather than
 *   from a clock, so a given input always takes the same path; a
 *   non-reproducible sort is miserable to debug.
 *
 * nsort_rec_W — [ancestor], when non-NULL, points at a pivot that every
 *   element of [v] is known to be >= . If the newly chosen pivot is not
 *   greater than it, the two are equal, and so is every element <= the new
 *   pivot: partition those out and drop them from consideration entirely.
 *   This is what turns a low-cardinality array from O(n log n) into roughly
 *   O(n log k). Recurse left, loop right; depth is bounded by [limit], so the
 *   recursion cannot outrun the stack even on an adversarial input.
 *
 * nsort_W — the entry. Top-level full-run scan first: a wholly sorted or
 *   wholly descending array is finished in one pass. Only at the top level,
 *   as ipnsort does; checking every segment costs more than it saves. Then,
 *   for n >= 1024, two presorted shapes the quicksort handles badly (added
 *   2026-09-28, specs/progress/2026-09-28-native-sort-natural-run-merging.md):
 *     - two runs (the rest after the first run is one more run, ascending or
 *       strictly descending, e.g. organ-pipe input): nsort_merge2_W merges
 *       them in place after trimming the prefix/suffix already in position,
 *       with a malloc'd buffer the size of the smaller trimmed run (<= n/2);
 *     - nearly sorted (at most 4 descents among the first 64 elements):
 *       nsort_outliers_W streams the array once, keeping a sorted main
 *       sequence compacted in place and moving the elements that break it --
 *       evicting up to 8 kept elements when a later one shows they were the
 *       misfits -- into a buffer of at most n/16; it gives up (returns 0) as
 *       soon as the outlier rate passes 1/16 after 256 elements, putting the
 *       moved elements back into the exactly-sized gap they left, so the
 *       array is still a permutation of the input. On success the outliers
 *       are sorted (by nsort_W) and merged back from the end in O(n).
 *   Either step falls through to the quicksort if its allocation fails.
 *   Measured in bench/c/native_sort_bench.c `pre` against the plain core:
 *   nearly-sorted 0.14-0.20x, organ 0.19-0.32x from n = 10k to 5M, every
 *   other pattern 0.97-1.02x at n = 256..5M. The depth limit is
 *   2*floor(log2 n), unless the MARCH_TEST_NSORT_DEPTH_LIMIT
 *   hook (nsort_forced_limit) overrides it, which every width honours. */

static inline uint64_t nsort_rng(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    *s = x;
    return x;
}

/* Test hook: MARCH_TEST_NSORT_DEPTH_LIMIT=<k> replaces the 2·log2(n) depth
 * limit with k, so k = 0 sends every segment above the small-sort cutoff
 * straight to nsort_heap_W. That is the only way to exercise the heapsort
 * fallback directly: the pattern-breaking step makes it practically
 * unreachable from any input. test/dune runs native_arr_sort and
 * native_arr_sort_narrow a second time with this set to 0 and diffs against
 * the same golden. Read once; the benign race on first use stores the same
 * value from every thread. */
static int nsort_forced_limit(void) {
    static int cached = -2;             /* -2 unread, -1 unset, else the limit */
    int c = __atomic_load_n(&cached, __ATOMIC_RELAXED);
    if (c == -2) {
        const char *e = getenv("MARCH_TEST_NSORT_DEPTH_LIMIT");
        c = (e && e[0]) ? atoi(e) : -1;
        if (c < -1) c = -1;
        __atomic_store_n(&cached, c, __ATOMIC_RELAXED);
    }
    return c;
}

#define NSORT_CSWAP_T(T, i, j)                                                 \
    do {                                                                       \
        T _x = v[i], _y = v[j];                                                \
        int _lt = _y < _x;                                                     \
        v[i] = _lt ? _y : _x;                                                  \
        v[j] = _lt ? _x : _y;                                                  \
    } while (0)

#define NSORT_DEFINE_CORE(W, T)                                                \
static inline void nsort_swap_##W(T *lhs, T *rhs) {                            \
    T t = *lhs; *lhs = *rhs; *rhs = t;                                         \
}                                                                              \
                                                                               \
static inline void nsort_net8_##W(T *v) {                                      \
    NSORT_CSWAP_T(T, 0, 2); NSORT_CSWAP_T(T, 1, 3);                            \
    NSORT_CSWAP_T(T, 4, 6); NSORT_CSWAP_T(T, 5, 7);                            \
    NSORT_CSWAP_T(T, 0, 4); NSORT_CSWAP_T(T, 1, 5);                            \
    NSORT_CSWAP_T(T, 2, 6); NSORT_CSWAP_T(T, 3, 7);                            \
    NSORT_CSWAP_T(T, 0, 1); NSORT_CSWAP_T(T, 2, 3);                            \
    NSORT_CSWAP_T(T, 4, 5); NSORT_CSWAP_T(T, 6, 7);                            \
    NSORT_CSWAP_T(T, 2, 4); NSORT_CSWAP_T(T, 3, 5);                            \
    NSORT_CSWAP_T(T, 1, 4); NSORT_CSWAP_T(T, 3, 6);                            \
    NSORT_CSWAP_T(T, 1, 2); NSORT_CSWAP_T(T, 3, 4); NSORT_CSWAP_T(T, 5, 6);    \
}                                                                              \
                                                                               \
static void nsort_insertion_##W(T *v, int64_t n) {                             \
    for (int64_t i = 1; i < n; i++) {                                          \
        T x = v[i]; int64_t j = i;                                             \
        while (j > 0 && v[j - 1] > x) { v[j] = v[j - 1]; j--; }                \
        v[j] = x;                                                              \
    }                                                                          \
}                                                                              \
                                                                               \
static inline void nsort_net9_##W(T *v) {                                      \
    NSORT_CSWAP_T(T, 0, 3); NSORT_CSWAP_T(T, 1, 7);                            \
    NSORT_CSWAP_T(T, 2, 5); NSORT_CSWAP_T(T, 4, 8);                            \
    NSORT_CSWAP_T(T, 0, 7); NSORT_CSWAP_T(T, 2, 4);                            \
    NSORT_CSWAP_T(T, 3, 8); NSORT_CSWAP_T(T, 5, 6);                            \
    NSORT_CSWAP_T(T, 0, 2); NSORT_CSWAP_T(T, 1, 3);                            \
    NSORT_CSWAP_T(T, 4, 5); NSORT_CSWAP_T(T, 7, 8);                            \
    NSORT_CSWAP_T(T, 1, 4); NSORT_CSWAP_T(T, 3, 6); NSORT_CSWAP_T(T, 5, 7);    \
    NSORT_CSWAP_T(T, 0, 1); NSORT_CSWAP_T(T, 2, 4);                            \
    NSORT_CSWAP_T(T, 3, 5); NSORT_CSWAP_T(T, 6, 8);                            \
    NSORT_CSWAP_T(T, 2, 3); NSORT_CSWAP_T(T, 4, 5); NSORT_CSWAP_T(T, 6, 7);    \
    NSORT_CSWAP_T(T, 1, 2); NSORT_CSWAP_T(T, 3, 4); NSORT_CSWAP_T(T, 5, 6);    \
}                                                                              \
                                                                               \
static inline void nsort_net13_##W(T *v) {                                     \
    NSORT_CSWAP_T(T, 0, 12); NSORT_CSWAP_T(T, 1, 10); NSORT_CSWAP_T(T, 2, 9);  \
    NSORT_CSWAP_T(T, 3, 7);  NSORT_CSWAP_T(T, 5, 11); NSORT_CSWAP_T(T, 6, 8);  \
    NSORT_CSWAP_T(T, 1, 6);  NSORT_CSWAP_T(T, 2, 3);  NSORT_CSWAP_T(T, 4, 11); \
    NSORT_CSWAP_T(T, 7, 9);  NSORT_CSWAP_T(T, 8, 10);                          \
    NSORT_CSWAP_T(T, 0, 4);  NSORT_CSWAP_T(T, 1, 2);  NSORT_CSWAP_T(T, 3, 6);  \
    NSORT_CSWAP_T(T, 7, 8);  NSORT_CSWAP_T(T, 9, 10); NSORT_CSWAP_T(T, 11, 12);\
    NSORT_CSWAP_T(T, 4, 6);  NSORT_CSWAP_T(T, 5, 9);  NSORT_CSWAP_T(T, 8, 11); \
    NSORT_CSWAP_T(T, 10, 12);                                                  \
    NSORT_CSWAP_T(T, 0, 5);  NSORT_CSWAP_T(T, 3, 8);  NSORT_CSWAP_T(T, 4, 7);  \
    NSORT_CSWAP_T(T, 6, 11); NSORT_CSWAP_T(T, 9, 10);                          \
    NSORT_CSWAP_T(T, 0, 1);  NSORT_CSWAP_T(T, 2, 5);  NSORT_CSWAP_T(T, 6, 9);  \
    NSORT_CSWAP_T(T, 7, 8);  NSORT_CSWAP_T(T, 10, 11);                         \
    NSORT_CSWAP_T(T, 1, 3);  NSORT_CSWAP_T(T, 2, 4);  NSORT_CSWAP_T(T, 5, 6);  \
    NSORT_CSWAP_T(T, 9, 10);                                                   \
    NSORT_CSWAP_T(T, 1, 2);  NSORT_CSWAP_T(T, 3, 4);  NSORT_CSWAP_T(T, 5, 7);  \
    NSORT_CSWAP_T(T, 6, 8);                                                    \
    NSORT_CSWAP_T(T, 2, 3);  NSORT_CSWAP_T(T, 4, 5);  NSORT_CSWAP_T(T, 6, 7);  \
    NSORT_CSWAP_T(T, 8, 9);                                                    \
    NSORT_CSWAP_T(T, 3, 4);  NSORT_CSWAP_T(T, 5, 6);                           \
}                                                                              \
                                                                               \
static inline void nsort_region_##W(T *v, int64_t n) {                         \
    int64_t pre = 1;                                                           \
    if (n >= 13)     { nsort_net13_##W(v); pre = 13; }                         \
    else if (n >= 9) { nsort_net9_##W(v);  pre = 9;  }                         \
    else if (n >= 8) { nsort_net8_##W(v);  pre = 8;  }                         \
    for (int64_t i = pre; i < n; i++) {                                        \
        T x = v[i]; int64_t j = i;                                             \
        while (j > 0 && v[j - 1] > x) { v[j] = v[j - 1]; j--; }                \
        v[j] = x;                                                              \
    }                                                                          \
}                                                                              \
                                                                               \
static void nsort_small_##W(T *v, int64_t n) {                                 \
    if (n < 8) { nsort_insertion_##W(v, n); return; }                          \
    if (n < 18) { nsort_region_##W(v, n); return; }                            \
    int64_t half = n / 2;                                                      \
    nsort_region_##W(v, half);                                                 \
    nsort_region_##W(v + half, n - half);                                      \
    T buf[32];                                                                 \
    const T *l = v, *r = v + half, *lr = v + half - 1, *rr = v + n - 1;        \
    T *out = buf, *out_rev = buf + n - 1;                                      \
    for (int64_t i = 0; i < half; i++) {                                       \
        int take_l = !(*r < *l);                                               \
        *out++ = take_l ? *l : *r;                                             \
        l += take_l; r += !take_l;                                             \
        int take_lr = *rr < *lr;                                               \
        *out_rev-- = take_lr ? *lr : *rr;                                      \
        lr -= take_lr; rr -= !take_lr;                                         \
    }                                                                          \
    if (n & 1) *out = (l <= lr) ? *l : *r;                                     \
    memcpy(v, buf, (size_t)n * sizeof(T));                                     \
}                                                                              \
                                                                               \
static void nsort_heap_##W(T *v, int64_t n) {                                  \
    for (int64_t start = n / 2; start-- > 0;) {                                \
        int64_t root = start;                                                  \
        for (;;) {                                                             \
            int64_t child = 2 * root + 1;                                      \
            if (child >= n) break;                                             \
            if (child + 1 < n && v[child] < v[child + 1]) child++;             \
            if (v[root] >= v[child]) break;                                    \
            nsort_swap_##W(&v[root], &v[child]);                               \
            root = child;                                                      \
        }                                                                      \
    }                                                                          \
    for (int64_t end = n; end-- > 1;) {                                        \
        nsort_swap_##W(&v[0], &v[end]);                                        \
        int64_t root = 0;                                                      \
        for (;;) {                                                             \
            int64_t child = 2 * root + 1;                                      \
            if (child >= end) break;                                           \
            if (child + 1 < end && v[child] < v[child + 1]) child++;           \
            if (v[root] >= v[child]) break;                                    \
            nsort_swap_##W(&v[root], &v[child]);                               \
            root = child;                                                      \
        }                                                                      \
    }                                                                          \
}                                                                              \
                                                                               \
static inline int64_t nsort_median3_##W(const T *v, int64_t i0, int64_t i1,    \
                                        int64_t i2) {                          \
    int ab = v[i0] < v[i1], ac = v[i0] < v[i2], bc = v[i1] < v[i2];            \
    if (ab == bc) return i1;                                                   \
    if (ab == ac) return i2;                                                   \
    return i0;                                                                 \
}                                                                              \
                                                                               \
static int64_t nsort_pivot_##W(const T *v, int64_t n) {                        \
    if (n >= 64) {                                                             \
        int64_t s = n / 8;                                                     \
        int64_t p0 = nsort_median3_##W(v, 0, s, 2 * s);                        \
        int64_t p1 = nsort_median3_##W(v, 3 * s, 4 * s, 5 * s);                \
        int64_t p2 = nsort_median3_##W(v, 6 * s, 7 * s, n - 1);                \
        return nsort_median3_##W(v, p0, p1, p2);                               \
    }                                                                          \
    return nsort_median3_##W(v, 0, n / 2, n - 1);                              \
}                                                                              \
                                                                               \
static int64_t nsort_part_lt_##W(T *v, int64_t n, T pivot) {                   \
    int64_t j = 0;                                                             \
    for (int64_t i = 0; i < n; i++) {                                          \
        T x = v[i], y = v[j];                                                  \
        v[i] = y; v[j] = x;                                                    \
        j += (x < pivot);                                                      \
    }                                                                          \
    return j;                                                                  \
}                                                                              \
                                                                               \
static int64_t nsort_part_le_##W(T *v, int64_t n, T pivot) {                   \
    int64_t j = 0;                                                             \
    for (int64_t i = 0; i < n; i++) {                                          \
        T x = v[i], y = v[j];                                                  \
        v[i] = y; v[j] = x;                                                    \
        j += (x <= pivot);                                                     \
    }                                                                          \
    return j;                                                                  \
}                                                                              \
                                                                               \
static void nsort_break_patterns_##W(T *v, int64_t n, uint64_t *seed) {        \
    if (n < 8) return;                                                         \
    int64_t q = n / 4;                                                         \
    nsort_swap_##W(&v[0],     &v[nsort_rng(seed) % (uint64_t)n]);              \
    nsort_swap_##W(&v[q],     &v[nsort_rng(seed) % (uint64_t)n]);              \
    nsort_swap_##W(&v[2 * q], &v[nsort_rng(seed) % (uint64_t)n]);              \
    nsort_swap_##W(&v[n - 1], &v[nsort_rng(seed) % (uint64_t)n]);              \
}                                                                              \
                                                                               \
static void nsort_rec_##W(T *v, int64_t n, const T *ancestor,                  \
                          int limit, uint64_t *seed) {                         \
    for (;;) {                                                                 \
        if (n <= 32) { nsort_small_##W(v, n); return; }                        \
        if (limit == 0) { nsort_heap_##W(v, n); return; }                      \
        limit--;                                                               \
                                                                               \
        int64_t pi = nsort_pivot_##W(v, n);                                    \
        T pivot = v[pi];                                                       \
                                                                               \
        if (ancestor != NULL && !(*ancestor < pivot)) {                        \
            int64_t eq = nsort_part_le_##W(v, n, pivot);                       \
            v += eq; n -= eq; ancestor = NULL;                                 \
            continue;                                                          \
        }                                                                      \
                                                                               \
        nsort_swap_##W(&v[0], &v[pi]);                                         \
        int64_t lt = nsort_part_lt_##W(v + 1, n - 1, pivot);                   \
        nsort_swap_##W(&v[0], &v[lt]);  /* pivot comes to rest at v[lt] */     \
                                                                               \
        int64_t rn = n - 1 - lt;                                               \
        if (lt < n / 8 || rn < n / 8) {                                        \
            nsort_break_patterns_##W(v, lt, seed);                             \
            nsort_break_patterns_##W(v + lt + 1, rn, seed);                    \
        }                                                                      \
                                                                               \
        nsort_rec_##W(v, lt, ancestor, limit, seed);                           \
        ancestor = &v[lt];                                                     \
        v += lt + 1; n -= lt + 1;                                              \
    }                                                                          \
}                                                                              \
                                                                               \
static void nsort_##W(T *v, int64_t n);                                        \
                                                                               \
static int64_t nsort_upper_##W(const T *v, int64_t n, T x) {                   \
    int64_t lo = 0, hi = n;                                                    \
    while (lo < hi) {                                                          \
        int64_t mid = lo + (hi - lo) / 2;                                      \
        if (!(x < v[mid])) lo = mid + 1; else hi = mid;                        \
    }                                                                          \
    return lo;                                                                 \
}                                                                              \
                                                                               \
static int64_t nsort_lower_##W(const T *v, int64_t n, T x) {                   \
    int64_t lo = 0, hi = n;                                                    \
    while (lo < hi) {                                                          \
        int64_t mid = lo + (hi - lo) / 2;                                      \
        if (v[mid] < x) lo = mid + 1; else hi = mid;                           \
    }                                                                          \
    return lo;                                                                 \
}                                                                              \
                                                                               \
static int nsort_merge2_##W(T *v, int64_t m, int64_t n) {                      \
    int64_t i = nsort_upper_##W(v, m, v[m]);                                   \
    int64_t j = m + nsort_lower_##W(v + m, n - m, v[m - 1]);                   \
    int64_t la = m - i, lb = j - m;                                            \
    if (la == 0 || lb == 0) return 1;                                          \
    if (la <= lb) {                                                            \
        T *buf = (T *)malloc((size_t)la * sizeof(T));                          \
        if (!buf) return 0;                                                    \
        memcpy(buf, v + i, (size_t)la * sizeof(T));                            \
        int64_t o = i, x = 0, y = m;                                           \
        while (x < la && y < j) {                                              \
            int take_y = v[y] < buf[x];                                        \
            v[o++] = take_y ? v[y] : buf[x];                                   \
            y += take_y; x += !take_y;                                         \
        }                                                                      \
        memcpy(v + o, buf + x, (size_t)(la - x) * sizeof(T));                  \
        free(buf);                                                             \
    } else {                                                                   \
        T *buf = (T *)malloc((size_t)lb * sizeof(T));                          \
        if (!buf) return 0;                                                    \
        memcpy(buf, v + m, (size_t)lb * sizeof(T));                            \
        int64_t o = j, x = m, y = lb;                                          \
        while (x > i && y > 0) {                                               \
            int take_x = buf[y - 1] < v[x - 1];                                \
            v[--o] = take_x ? v[x - 1] : buf[y - 1];                           \
            x -= take_x; y -= !take_x;                                         \
        }                                                                      \
        memcpy(v + o - y, buf, (size_t)y * sizeof(T));                         \
        free(buf);                                                             \
    }                                                                          \
    return 1;                                                                  \
}                                                                              \
                                                                               \
static int nsort_outliers_##W(T *v, int64_t n) {                               \
    int64_t cap = n / 16;                                                      \
    if (cap < 16) return 0;                                                    \
    T *out = (T *)malloc((size_t)cap * sizeof(T));                             \
    if (!out) return 0;                                                        \
    int64_t m = 0, k = 0, i = 0;                                               \
    for (; i < n; i++) {                                                       \
        T x = v[i];                                                            \
        int64_t pop = 0;                                                       \
        if (m > 0 && x < v[m - 1] && (i + 1 >= n || !(v[i + 1] < x))) {       \
            int64_t j = m;                                                     \
            while (j > 0 && m - j < 8 && x < v[j - 1]) j--;                    \
            if (j == 0 || !(x < v[j - 1])) pop = m - j;                        \
        }                                                                      \
        int outlier = pop == 0                                                 \
            && ((m > 0 && x < v[m - 1])                                        \
                || (i + 1 < n && v[i + 1] < x                                  \
                    && (m == 0 || !(v[i + 1] < v[m - 1]))));                   \
        if (pop > 0 || outlier) {                                              \
            if (k + pop + 1 > cap || (i >= 256 && (k + pop) * 16 > i)) {       \
                memcpy(v + m, out, (size_t)k * sizeof(T));                     \
                free(out);                                                     \
                return 0;                                                      \
            }                                                                  \
            if (pop > 0) {                                                     \
                memcpy(out + k, v + m - pop, (size_t)pop * sizeof(T));         \
                k += pop; m -= pop;                                            \
                v[m++] = x;                                                    \
            } else {                                                           \
                out[k++] = x;                                                  \
            }                                                                  \
        } else {                                                               \
            v[m++] = x;                                                        \
        }                                                                      \
    }                                                                          \
    nsort_##W(out, k);                                                         \
    for (int64_t o = n, am = m, b = k; b > 0;) {                               \
        if (am > 0 && out[b - 1] < v[am - 1]) v[--o] = v[--am];                \
        else v[--o] = out[--b];                                                \
    }                                                                          \
    free(out);                                                                 \
    return 1;                                                                  \
}                                                                              \
                                                                               \
static void nsort_##W(T *v, int64_t n) {                                       \
    if (n < 2) return;                                                         \
    if (n <= 32) { nsort_small_##W(v, n); return; }                            \
                                                                               \
    int64_t i = 1;                                                             \
    int first_desc = v[1] < v[0];                                              \
    if (first_desc) {                                                          \
        while (i < n && v[i] < v[i - 1]) i++;                                  \
        if (i == n) {                                                          \
            for (int64_t lo = 0, hi = n - 1; lo < hi; lo++, hi--)              \
                nsort_swap_##W(&v[lo], &v[hi]);                                \
            return;                                                            \
        }                                                                      \
    } else {                                                                   \
        while (i < n && !(v[i] < v[i - 1])) i++;                               \
        if (i == n) return;                                                    \
    }                                                                          \
                                                                               \
    if (n >= 1024) {                                                           \
        int64_t j = i + 1;                                                     \
        int second_desc = j < n && v[j] < v[i];                                \
        if (second_desc) { while (j < n && v[j] < v[j - 1]) j++; }             \
        else { while (j < n && !(v[j] < v[j - 1])) j++; }                      \
        if (j == n) {                                                          \
            if (first_desc)                                                    \
                for (int64_t lo = 0, hi = i - 1; lo < hi; lo++, hi--)          \
                    nsort_swap_##W(&v[lo], &v[hi]);                            \
            if (second_desc)                                                   \
                for (int64_t lo = i, hi = n - 1; lo < hi; lo++, hi--)          \
                    nsort_swap_##W(&v[lo], &v[hi]);                            \
            if (nsort_merge2_##W(v, i, n)) return;                             \
        } else {                                                               \
            int desc = 0;                                                      \
            for (int64_t k = 1; k < 64; k++) desc += v[k] < v[k - 1];          \
            if (desc <= 4 && nsort_outliers_##W(v, n)) return;                 \
        }                                                                      \
    }                                                                          \
                                                                               \
    int limit = 0;                                                             \
    for (int64_t m = n; m > 1; m >>= 1) limit += 2;                            \
    int forced = nsort_forced_limit();                                         \
    if (forced >= 0) limit = forced;                                           \
    uint64_t seed = (uint64_t)n * 0x9E3779B97F4A7C15ULL;                       \
    nsort_rec_##W(v, n, NULL, limit, &seed);                                   \
}

NSORT_DEFINE_CORE(i64, int64_t)
NSORT_DEFINE_CORE(i32, int32_t)

/* FBIP/COW contract identical to native_int_arr_set above: [arr] is owned and
 * consumed, so at rc == 1 we sort in place and hand our reference straight
 * back (no allocation, no copy), and at rc > 1 an alias may still observe the
 * original, so we sort a fresh copy and release our own reference. */
void *native_int_arr_sort(void *arr) {
    int64_t len = native_int_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        nsort_i64((int64_t *)((char *)arr + NATIVE_ARR_HDR), len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,
           (size_t)(len * 8));
    nsort_i64((int64_t *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

/* ── NativeArray.sort_float: the same sort, on IEEE 754 totalOrder keys ────
 *
 * `<` on doubles is not a total order (every comparison with NaN is false),
 * and a quicksort fed an inconsistent comparator can break its own
 * partition invariants. So doubles sort by their totalOrder key:
 *
 *   key(bits) = bits ^ (((int64_t)bits >> 63) & 0x7FFFFFFFFFFFFFFF)
 *
 * compared as a signed i64. Negative doubles get their magnitude bits
 * flipped and keep the sign bit, which yields
 *   -NaN < -Inf < ... < -1 < -0 < +0 < 1 < ... < +Inf < +NaN.
 * Note -0.0 sorts strictly before +0.0, although `compare(-0.0, 0.0)` and
 * `==` treat them as equal.
 *
 * key() leaves the sign bit alone, so it is an involution: applying it twice
 * restores the original bits. That allows "transform in, sort, transform out"
 * with nsort_i64 reused verbatim, which is what this does. The alternative,
 * comparing through key() on every comparison, was measured in
 * bench/c/native_sort_bench.c (`nsb f64`): 10-14% slower on the
 * comparison-bound patterns (random, organ, nearly), 5-14% faster only on
 * the already-O(n) ones (sorted, reversed, equal) where the two extra
 * vectorized passes are the whole cost. Both are bit-identical to qsort
 * with a totalOrder comparator.
 *
 * The interpreter arm (lib/eval/eval_builtins.ml) sorts on the same key; it
 * must not use OCaml's `compare`, which puts every NaN first regardless of
 * sign. */
static inline int64_t nsort_f64_key(int64_t bits) {
    return bits ^ (int64_t)((uint64_t)(bits >> 63) >> 1);
}

static void nsort_f64(double *d, int64_t n) {
    int64_t *v = (int64_t *)d;          /* -fno-strict-aliasing: bit view */
    for (int64_t i = 0; i < n; i++) v[i] = nsort_f64_key(v[i]);
    nsort_i64(v, n);
    for (int64_t i = 0; i < n; i++) v[i] = nsort_f64_key(v[i]);
}
/* native_float_arr_sort itself sits after native_float_arr_set, below, next
 * to the rest of the f64 array entry points. */

/* ── NativeArray.sort_f32: the same decision on 32-bit keys ────────────────
 *
 *   key(bits) = bits ^ (((int32_t)bits >> 31) & 0x7FFFFFFF)
 *
 * compared as a signed i32 is binary32 totalOrder, exactly as the 64-bit key
 * is for binary64, and it is an involution for the same reason. So f32 is
 * transform in / nsort_i32 / transform out. It is deliberately NOT widened to
 * f64: that would double the memory traffic of the sort and need a scratch
 * array, and the i32 core is needed for sort_i32 anyway. (Widening is
 * order-preserving, NaN sign and payload included, so the interpreter arm is
 * free to compute either key; it uses this one.) */
static inline int32_t nsort_f32_key(int32_t bits) {
    return bits ^ (int32_t)((uint32_t)(bits >> 31) >> 1);
}

static void nsort_f32(float *d, int64_t n) {
    int32_t *v = (int32_t *)d;          /* -fno-strict-aliasing: bit view */
    for (int64_t i = 0; i < n; i++) v[i] = nsort_f32_key(v[i]);
    nsort_i32(v, n);
    for (int64_t i = 0; i < n; i++) v[i] = nsort_f32_key(v[i]);
}

/* ── NativeArray.sort_u8: counting sort ─────────────────────────────────────
 *
 * 256 possible values, so a histogram and one fill pass is O(n + 256) with
 * no comparisons, no data-dependent branches and a 2 KiB stack table; no
 * comparison sort can match it at any n that matters. It needs no depth limit
 * and has no heapsort fallback, so MARCH_TEST_NSORT_DEPTH_LIMIT does not
 * apply. [src] and [dst] may be the same buffer (the rc == 1 path): the
 * histogram is complete before the first write. */
static void nsort_u8(const uint8_t *src, uint8_t *dst, int64_t n) {
    int64_t count[256];
    memset(count, 0, sizeof count);
    for (int64_t i = 0; i < n; i++) count[src[i]]++;
    uint8_t *out = dst;
    for (int k = 0; k < 256; k++) {
        if (count[k]) { memset(out, k, (size_t)count[k]); out += count[k]; }
    }
}

/* Sum of squared deviations from a precomputed mean — the stable second pass
 * of the standard two-pass variance algorithm. int elements promote to
 * double for the deviation. */
double native_int_arr_sumsq_dev(void *arr, double mean) {
    int64_t len = native_int_arr_length(arr);
    double s = 0.0;
    for (int64_t i = 0; i < len; i++) {
        double v = (double)(*(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8));
        double d = v - mean;
        s += d * d;
    }
    return s;
}

/* RC contract: see march_typed_array_map's doc comment — [f] is one
 * transferred reference, march_incrc before each per-element call balances
 * that call's internal $clo drop (insert_apply_fn_clo_drop,
 * lib/tir/perceus.ml), final march_decrc releases the transferred
 * reference. Without this, a capturing closure map callback frees itself on
 * the first element and every later element calls through freed memory —
 * reproduced by test/native/native_arr_map_inline_capture.march. */
void *native_int_arr_map(void *arr, void *f) {
    int64_t len = native_int_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++) {
        int64_t x = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        march_incrc(f);
        *(int64_t *)((char *)new_arr + NATIVE_ARR_HDR + i * 8) = clo_call_int_int(f, x);
    }
    march_decrc(f);
    return new_arr;
}

/* Elementwise binary op over two same-length int arrays -- the two-array
 * counterpart to native_int_arr_map, for DataFrame.col_add_col-shaped
 * column-column arithmetic. Caller (stdlib) checks the length match; a
 * mismatch here is a genuine caller bug (both callers already validate),
 * so it's an assert rather than a Result -- matching native_int_arr_min/max's
 * "caller guarantees" convention above, not a new error-handling contract. */
/* RC contract identical to native_int_arr_map above. */
void *native_int_arr_map2(void *arr1, void *arr2, void *f) {
    int64_t len = native_int_arr_length(arr1);
    if (len != native_int_arr_length(arr2)) {
        fputs("march: native_int_arr_map2: array length mismatch\n", stderr); exit(1);
    }
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++) {
        int64_t x = *(int64_t *)((char *)arr1 + NATIVE_ARR_HDR + i * 8);
        int64_t y = *(int64_t *)((char *)arr2 + NATIVE_ARR_HDR + i * 8);
        march_incrc(f);
        *(int64_t *)((char *)new_arr + NATIVE_ARR_HDR + i * 8) = clo_call_int_int_int(f, x, y);
    }
    march_decrc(f);
    return new_arr;
}

/* fold: the accumulator is a GENERIC 'a, so it stays in the erased/boxed
 * representation for the whole loop and the caller's codegen owns boxing it
 * in and out.  RC discipline copied verbatim from march_typed_array_fold
 * (above in this file; grep the name rather than trusting a line number)
 * — incrc(f) per element, one decrc(f) after the loop.
 * ARG ORDER IS (acc, arr, f) — matching the March builtin, NOT
 * march_typed_array_fold's (arr, acc, f). */
void *native_int_arr_fold(void *acc, void *arr, void *f) {
    int64_t len = native_int_arr_length(arr);
    void *result = acc;
    for (int64_t i = 0; i < len; i++) {
        int64_t x = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        void *elem = (void *)(intptr_t)((x << 1) | 1);   /* wire-tag */
        void *prev = result;
        int prev_is_float = fold_acc_is_float(prev);
        march_incrc(f);
        result = call_closure_2(f, prev, elem);
        fold_release_prev_acc(prev, prev_is_float);
    }
    march_decrc(f);
    return result;
}

/* Length-mismatch panic shared by the compiled map2 INLINE loop
 * (lib/tir/native_map_inline.ml / llvm_emit.ml's emit_native_map2_inline_loop).
 * That loop bypasses native_int_arr_map2/native_float_arr_map2 entirely
 * (calls the lifted apply fn directly instead of going through this file),
 * so it needs its own length check to preserve the "panics on length
 * mismatch" contract documented on NativeArray.map2_int/map2_float. */
void native_arr_map2_check_len(int64_t len1, int64_t len2) {
    if (len1 != len2) {
        fputs("march: native_arr_map2: array length mismatch\n", stderr); exit(1);
    }
}

/* Widen an int array to float, elementwise -- used by col_add_col's mixed
 * Int/Float branches to bring both sides to Float before native_float_arr_map2,
 * instead of round-tripping through List(Value). Pure conversion, no
 * closure -- should auto-vectorize (int64->double SIMD convert) same as
 * native_int_arr_sum already does for the reduction case. */
void *native_int_arr_to_float_arr(void *arr) {
    int64_t len = native_int_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++) {
        int64_t x = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        double d = (double)x;
        memcpy((char *)new_arr + NATIVE_ARR_HDR + i * 8, &d, 8);
    }
    return new_arr;
}

void *native_int_arr_from_list(void *lst) {
    int64_t n = 0;
    void *tmp = lst;
    while (*(int32_t *)((char *)tmp + 8) == 1) { n++; tmp = *(void **)((char *)tmp + 24); }
    void *arr = native_arr_alloc(n, 8, NATIVE_ELEM_I64);
    void *cur = lst;
    for (int64_t i = 0; i < n; i++) {
        /* List Cons cells store Int elements as tagged ptrs: (n<<1)|1. Untag. */
        int64_t raw = *(int64_t *)((char *)cur + 16);
        *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8) = (raw & 1) ? (raw >> 1) : raw;
        cur = *(void **)((char *)cur + 24);
    }
    return arr;
}

void *native_int_arr_to_list(void *arr) {
    int64_t len = native_int_arr_length(arr);
    void *lst = make_nil();
    for (int64_t i = len - 1; i >= 0; i--) {
        int64_t v = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        void *cons = march_alloc(32);
        *(int32_t *)((char *)cons + 8) = 1;
        /* Tag as (n<<1)|1 so pattern-match untagging on the March side recovers v. */
        *(int64_t *)((char *)cons + 16) = (v << 1) | 1;
        *(void **)((char *)cons + 24) = lst;
        lst = cons;
    }
    return lst;
}

void *native_float_arr_make(int64_t len, double def) {
    void *arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++)
        memcpy((char *)arr + NATIVE_ARR_HDR + i * 8, &def, 8);
    return arr;
}

int64_t native_float_arr_length(void *arr) {
    return *(int64_t *)((char *)arr + 16);
}

double native_float_arr_get(void *arr, int64_t i) {
    native_arr_check_bounds("native_float_arr_get", i, native_float_arr_length(arr));
    double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8); return v;
}

/* In-place-at-rc==1 FBIP update — see native_int_arr_set above for the full
 * ownership contract (identical: owned/consumed arg, unique-owner mutates in
 * place, shared array copies-on-write then releases our reference). */
void *native_float_arr_set(void *arr, int64_t i, double val) {
    native_arr_check_bounds("native_float_arr_set", i, native_float_arr_length(arr));
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        memcpy((char *)arr + NATIVE_ARR_HDR + i * 8, &val, 8);
        return arr;
    }
    int64_t len = native_float_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR, (size_t)(len * 8));
    memcpy((char *)new_arr + NATIVE_ARR_HDR + i * 8, &val, 8);
    march_decrc(arr);
    return new_arr;
}

/* NativeArray.sort_float — totalOrder ipnsort; see nsort_f64 above. FBIP/COW
 * contract identical to native_int_arr_sort: [arr] is owned and consumed, in
 * place at rc == 1, a sorted fresh copy (our reference released) at rc > 1. */
void *native_float_arr_sort(void *arr) {
    int64_t len = native_float_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        nsort_f64((double *)((char *)arr + NATIVE_ARR_HDR), len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,
           (size_t)(len * 8));
    nsort_f64((double *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

double native_float_arr_sum(void *arr) {
    int64_t len = native_float_arr_length(arr);
    double s = 0.0;
    /* Strict IEEE 754 forbids the compiler from reassociating float adds, which
     * blocks auto-vectorization of this reduction (LLVM emits vector loads but
     * scalar fadds). Scope reassociation to just this loop -- not a blanket
     * -ffast-math -- so it vectorizes to packed NEON/SSE fadds; the multi-lane
     * (effectively pairwise) summation order this produces changes rounding in
     * the last bit vs. strict left-to-right but is no less accurate. */
    {
#pragma clang fp reassociate(on)
        for (int64_t i = 0; i < len; i++) { double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8); s += v; }
    }
    return s;
}

/* Caller (DataFrame.col_native_min_max) guarantees len >= 1; empty arrays
 * never reach this loop. */
double native_float_arr_min(void *arr) {
    int64_t len = native_float_arr_length(arr);
    double m; memcpy(&m, (char *)arr + NATIVE_ARR_HDR, 8);
    for (int64_t i = 1; i < len; i++) {
        double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        if (v < m) m = v;
    }
    return m;
}

double native_float_arr_max(void *arr) {
    int64_t len = native_float_arr_length(arr);
    double m; memcpy(&m, (char *)arr + NATIVE_ARR_HDR, 8);
    for (int64_t i = 1; i < len; i++) {
        double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        if (v > m) m = v;
    }
    return m;
}

/* Sum of squared deviations from a precomputed mean — the stable second pass
 * of the standard two-pass variance algorithm. */
double native_float_arr_sumsq_dev(void *arr, double mean) {
    int64_t len = native_float_arr_length(arr);
    double s = 0.0;
    for (int64_t i = 0; i < len; i++) {
        double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        double d = v - mean;
        s += d * d;
    }
    return s;
}

/* RC contract identical to native_int_arr_map above. */
void *native_float_arr_map(void *arr, void *f) {
    int64_t len = native_float_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++) {
        double x; memcpy(&x, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        march_incrc(f);
        double r = clo_call_dbl_dbl(f, x);
        memcpy((char *)new_arr + NATIVE_ARR_HDR + i * 8, &r, 8);
    }
    march_decrc(f);
    return new_arr;
}

/* Elementwise binary op over two same-length float arrays -- see
 * native_int_arr_map2's doc comment (same two-array shape, Float instead
 * of Int). Both sides must already be Float; col_add_col's mixed-type
 * cases widen the Int side via native_int_arr_to_float_arr first. */
/* RC contract identical to native_int_arr_map above. */
void *native_float_arr_map2(void *arr1, void *arr2, void *f) {
    int64_t len = native_float_arr_length(arr1);
    if (len != native_float_arr_length(arr2)) {
        fputs("march: native_float_arr_map2: array length mismatch\n", stderr); exit(1);
    }
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++) {
        double x, y;
        memcpy(&x, (char *)arr1 + NATIVE_ARR_HDR + i * 8, 8);
        memcpy(&y, (char *)arr2 + NATIVE_ARR_HDR + i * 8, 8);
        march_incrc(f);
        double r = clo_call_dbl_dbl_dbl(f, x, y);
        memcpy((char *)new_arr + NATIVE_ARR_HDR + i * 8, &r, 8);
    }
    march_decrc(f);
    return new_arr;
}

/* fold: element is a raw double, materialised via march_alloc_float (boxed) —
 * unlike native_int_arr_fold's wire-tagged scalar. Same RC discipline and
 * (acc, arr, f) argument order as native_int_arr_fold above.
 *
 * march_decrc(elem) after the call releases the FRESH per-element box we
 * just allocated. A closure callee never spends our reference to a Float box
 * (march_clo_arg_retain in march_runtime.h): a Float-typed param is unboxed
 * in the apply fn's prologue, and an ERASED one (a let-generalized
 * `fn (p, x) -> p` passed in as a value) first takes its own reference
 * (march_clo_param_own), which is what its unused-param drop, a store, or
 * returning the element spends. Before that prologue existed, the erased
 * callee's entry drop freed this box and the decrc below freed it again
 * (specs/progress/2026-09-30-native-float-arr-fold-unused-elem-double-free.md).
 * Without this decrc, elem leaks: ~32B/element, unbounded in loop length
 * (confirmed via RSS measurement — see task-2-report.md). This decrc is
 * pinned by test/native/native_arr_fold_leak_probe.march; deleting it takes
 * that fixture's peak RSS from 48 MB to 171 MB.
 *
 * The ACCUMULATOR half — each iteration's march_alloc_float result becoming
 * the next accumulator with nobody releasing the previous one — was the
 * second ~32 B/element leak in this loop. Fixed 2026-08-20 by the
 * fold_release_prev_acc call below; see that helper for why the release is
 * MARCH_FLOAT_TAG-guarded rather than unconditional. Pinned by
 * test/native/native_arr_fold_acc_leak_probe.march. */
void *native_float_arr_fold(void *acc, void *arr, void *f) {
    int64_t len = native_float_arr_length(arr);
    void *result = acc;
    for (int64_t i = 0; i < len; i++) {
        double x;
        memcpy(&x, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        void *elem = march_alloc_float(x);
        void *prev = result;
        int prev_is_float = fold_acc_is_float(prev);
        march_incrc(f);
        result = call_closure_2(f, prev, elem);
        march_decrc(elem);
        fold_release_prev_acc(prev, prev_is_float);
    }
    march_decrc(f);
    return result;
}

void *native_float_arr_from_list(void *lst) {
    int64_t n = 0;
    void *tmp = lst;
    while (*(int32_t *)((char *)tmp + 8) == 1) { n++; tmp = *(void **)((char *)tmp + 24); }
    void *arr = native_arr_alloc(n, 8, NATIVE_ELEM_F64);
    void *cur = lst;
    for (int64_t i = 0; i < n; i++) {
        /* List(Float) elements are BOXED (see native_float_arr_to_list): the
         * Cons element slot holds a march_alloc_float pointer, so unbox it
         * rather than reading the slot as a raw double. */
        void *boxed = *(void **)((char *)cur + 16);
        double v = march_unbox_float(boxed);
        memcpy((char *)arr + NATIVE_ARR_HDR + i * 8, &v, 8);
        cur = *(void **)((char *)cur + 24);
    }
    return arr;
}

void *native_float_arr_to_list(void *arr) {
    int64_t len = native_float_arr_length(arr);
    void *lst = make_nil();
    for (int64_t i = len - 1; i >= 0; i--) {
        /* List(Float) elements are BOXED in compiled code — the Cons element
         * slot (offset 16) is a uniform pointer-width word, and a raw IEEE-754
         * double stored there would later be dereferenced by march_unbox_float
         * as a heap-float pointer (SIGSEGV at the float's bit pattern + 16).
         * Box each element with march_alloc_float so the produced list matches
         * the compiler's representation. Mirrors native_int_arr_to_list's
         * tagged-immediate storage — floats can't be tagged, so they box. */
        double v;
        memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        void *boxed = march_alloc_float(v);
        void *cons = march_alloc(32);
        *(int32_t *)((char *)cons + 8) = 1;
        *(void **)((char *)cons + 16) = boxed;
        *(void **)((char *)cons + 24) = lst;
        lst = cons;
    }
    return lst;
}

/* ── Narrow element widths: f32 / i32 / u8 ─────────────────────────────
 * March-side scalars stay int64_t/double; stores narrow by C cast
 * (two's-complement wrap for ints, round-to-nearest-even for f32) and
 * loads widen exactly (uint8_t zero-extends, int32_t sign-extends).
 * Layout/RC/FBIP contracts identical to the i64/f64 families above. */

#define DEF_NARROW_INT_ARR(PREFIX, CTYPE, KIND)                               \
void *PREFIX##_alloc_raw(int64_t len) {                                       \
    return native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);               \
}                                                                             \
void *PREFIX##_make(int64_t len, int64_t def) {                               \
    void *arr = native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);          \
    CTYPE d = (CTYPE)def;                                                     \
    for (int64_t i = 0; i < len; i++)                                         \
        *(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) = d;     \
    return arr;                                                               \
}                                                                             \
int64_t PREFIX##_length(void *arr) { return *(int64_t *)((char *)arr + 16); } \
int64_t PREFIX##_get(void *arr, int64_t i) {                                  \
    native_arr_check_bounds(#PREFIX "_get", i, PREFIX##_length(arr));         \
    return (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
}                                                                             \
void *PREFIX##_set(void *arr, int64_t i, int64_t val) {                       \
    native_arr_check_bounds(#PREFIX "_set", i, PREFIX##_length(arr));         \
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {                    \
        *(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) = (CTYPE)val; \
        return arr;                                                           \
    }                                                                         \
    int64_t len = PREFIX##_length(arr);                                       \
    void *new_arr = native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);      \
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,    \
           (size_t)(len * (int64_t)sizeof(CTYPE)));                           \
    *(CTYPE *)((char *)new_arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) = (CTYPE)val; \
    march_decrc(arr);                                                         \
    return new_arr;                                                           \
}                                                                             \
int64_t PREFIX##_sum(void *arr) {                                             \
    int64_t len = PREFIX##_length(arr), s = 0;                                \
    for (int64_t i = 0; i < len; i++)                                         \
        s += (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
    return s;                                                                 \
}                                                                             \
/* RC contract identical to native_int_arr_map above. */                      \
void *PREFIX##_map(void *arr, void *f) {                                      \
    int64_t len = PREFIX##_length(arr);                                       \
    void *new_arr = native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);      \
    for (int64_t i = 0; i < len; i++) {                                       \
        int64_t x = (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        march_incrc(f);                                                       \
        *(CTYPE *)((char *)new_arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) =    \
            (CTYPE)clo_call_int_int(f, x);                                    \
    }                                                                         \
    march_decrc(f);                                                           \
    return new_arr;                                                           \
}                                                                             \
void *PREFIX##_map2(void *arr1, void *arr2, void *f) {                        \
    int64_t len = PREFIX##_length(arr1);                                      \
    if (len != PREFIX##_length(arr2)) {                                       \
        fputs("march: " #PREFIX "_map2: array length mismatch\n", stderr); exit(1); \
    }                                                                         \
    void *new_arr = native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);      \
    for (int64_t i = 0; i < len; i++) {                                       \
        int64_t x = (int64_t)*(CTYPE *)((char *)arr1 + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        int64_t y = (int64_t)*(CTYPE *)((char *)arr2 + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        march_incrc(f);                                                       \
        *(CTYPE *)((char *)new_arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) =    \
            (CTYPE)clo_call_int_int_int(f, x, y);                             \
    }                                                                         \
    march_decrc(f);                                                           \
    return new_arr;                                                           \
}                                                                             \
/* fold: (int64_t)*(CTYPE *)... already sign-extends int32_t and             \
 * zero-extends uint8_t exactly like PREFIX##_get above, so one shared       \
 * fold body is correct for both instantiations without a per-width         \
 * materialisation branch. Same RC discipline and (acc, arr, f) argument     \
 * order as native_int_arr_fold above. */                                    \
void *PREFIX##_fold(void *acc, void *arr, void *f) {                         \
    int64_t len = PREFIX##_length(arr);                                      \
    void *result = acc;                                                      \
    for (int64_t i = 0; i < len; i++) {                                      \
        int64_t x = (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        void *elem = (void *)(intptr_t)((x << 1) | 1);                       \
        void *prev = result;                                                 \
        int prev_is_float = fold_acc_is_float(prev);                         \
        march_incrc(f);                                                      \
        result = call_closure_2(f, prev, elem);                              \
        fold_release_prev_acc(prev, prev_is_float);                          \
    }                                                                        \
    march_decrc(f);                                                          \
    return result;                                                           \
}                                                                             \
void *PREFIX##_from_list(void *lst) {                                         \
    int64_t n = 0;                                                            \
    void *tmp = lst;                                                          \
    while (*(int32_t *)((char *)tmp + 8) == 1) { n++; tmp = *(void **)((char *)tmp + 24); } \
    void *arr = native_arr_alloc(n, (int64_t)sizeof(CTYPE), KIND);            \
    void *cur = lst;                                                          \
    for (int64_t i = 0; i < n; i++) {                                         \
        int64_t raw = *(int64_t *)((char *)cur + 16);                         \
        int64_t v = (raw & 1) ? (raw >> 1) : raw;                             \
        *(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) = (CTYPE)v; \
        cur = *(void **)((char *)cur + 24);                                   \
    }                                                                         \
    return arr;                                                               \
}                                                                             \
void *PREFIX##_to_list(void *arr) {                                           \
    int64_t len = PREFIX##_length(arr);                                       \
    void *lst = make_nil();                                                   \
    for (int64_t i = len - 1; i >= 0; i--) {                                  \
        int64_t v = (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        void *cons = march_alloc(32);                                         \
        *(int32_t *)((char *)cons + 8) = 1;                                   \
        *(int64_t *)((char *)cons + 16) = (v << 1) | 1;                       \
        *(void **)((char *)cons + 24) = lst;                                  \
        lst = cons;                                                           \
    }                                                                         \
    return lst;                                                               \
}

DEF_NARROW_INT_ARR(native_i32_arr, int32_t, NATIVE_ELEM_I32)
DEF_NARROW_INT_ARR(native_u8_arr,  uint8_t, NATIVE_ELEM_U8)

/* NativeArray.sort_i32 — the ipnsort core instantiated at int32_t
 * (nsort_i32). FBIP/COW contract identical to native_int_arr_sort: [arr] is
 * owned and consumed, sorted in place at rc == 1, a sorted fresh copy (our
 * reference released) at rc > 1. */
void *native_i32_arr_sort(void *arr) {
    int64_t len = native_i32_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        nsort_i32((int32_t *)((char *)arr + NATIVE_ARR_HDR), len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_I32);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,
           (size_t)(len * 4));
    nsort_i32((int32_t *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

/* NativeArray.sort_u8 — counting sort (nsort_u8). Same ownership contract.
 * The rc > 1 path counts straight from the shared original into the fresh
 * array, so it needs no memcpy first. */
void *native_u8_arr_sort(void *arr) {
    int64_t len = native_u8_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        uint8_t *d = (uint8_t *)((char *)arr + NATIVE_ARR_HDR);
        nsort_u8(d, d, len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 1, NATIVE_ELEM_U8);
    nsort_u8((const uint8_t *)((char *)arr + NATIVE_ARR_HDR),
             (uint8_t *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

void *native_f32_arr_alloc_raw(int64_t len) {
    return native_arr_alloc(len, 4, NATIVE_ELEM_F32);
}

void *native_f32_arr_make(int64_t len, double def) {
    void *arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    float d = (float)def;    /* round to nearest-even binary32 */
    for (int64_t i = 0; i < len; i++)
        *(float *)((char *)arr + NATIVE_ARR_HDR + i * 4) = d;
    return arr;
}

int64_t native_f32_arr_length(void *arr) { return *(int64_t *)((char *)arr + 16); }

double native_f32_arr_get(void *arr, int64_t i) {
    native_arr_check_bounds("native_f32_arr_get", i, native_f32_arr_length(arr));
    return (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
}

/* FBIP/COW contract identical to native_float_arr_set above. */
void *native_f32_arr_set(void *arr, int64_t i, double val) {
    native_arr_check_bounds("native_f32_arr_set", i, native_f32_arr_length(arr));
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        *(float *)((char *)arr + NATIVE_ARR_HDR + i * 4) = (float)val;
        return arr;
    }
    int64_t len = native_f32_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR, (size_t)(len * 4));
    *(float *)((char *)new_arr + NATIVE_ARR_HDR + i * 4) = (float)val;
    march_decrc(arr);
    return new_arr;
}

/* NativeArray.sort_f32 — binary32 totalOrder ipnsort; see nsort_f32 above.
 * FBIP/COW contract identical to native_float_arr_sort. */
void *native_f32_arr_sort(void *arr) {
    int64_t len = native_f32_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        nsort_f32((float *)((char *)arr + NATIVE_ARR_HDR), len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,
           (size_t)(len * 4));
    nsort_f32((float *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

double native_f32_arr_sum(void *arr) {
    int64_t len = native_f32_arr_length(arr);
    double s = 0.0;
    /* Same scoped reassociation as native_float_arr_sum — see its comment. */
    {
#pragma clang fp reassociate(on)
        for (int64_t i = 0; i < len; i++)
            s += (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
    }
    return s;
}

/* RC contract identical to native_int_arr_map above. */
void *native_f32_arr_map(void *arr, void *f) {
    int64_t len = native_f32_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++) {
        double x = (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
        march_incrc(f);
        *(float *)((char *)new_arr + NATIVE_ARR_HDR + i * 4) = (float)clo_call_dbl_dbl(f, x);
    }
    march_decrc(f);
    return new_arr;
}

void *native_f32_arr_map2(void *arr1, void *arr2, void *f) {
    int64_t len = native_f32_arr_length(arr1);
    if (len != native_f32_arr_length(arr2)) {
        fputs("march: native_f32_arr_map2: array length mismatch\n", stderr); exit(1);
    }
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++) {
        double x = (double)*(float *)((char *)arr1 + NATIVE_ARR_HDR + i * 4);
        double y = (double)*(float *)((char *)arr2 + NATIVE_ARR_HDR + i * 4);
        march_incrc(f);
        *(float *)((char *)new_arr + NATIVE_ARR_HDR + i * 4) = (float)clo_call_dbl_dbl_dbl(f, x, y);
    }
    march_decrc(f);
    return new_arr;
}

/* fold: element is a stored float, widened to double and materialised via
 * march_alloc_float (the wire ABI has no native f32 box — see the ABI
 * comment above clo_apply_ptr). Same RC discipline and (acc, arr, f)
 * argument order as native_int_arr_fold above. march_decrc(elem) after the
 * call releases our per-element box — see native_float_arr_fold's comment
 * above for why this is confirmed safe (borrowed-argument convention, no
 * alias survives the call) rather than a use-after-free. Pinned by
 * test/native/native_arr_fold_leak_probe.march's f32 leg. The accumulator
 * chain is released by fold_release_prev_acc, exactly as in
 * native_float_arr_fold above (fixed 2026-08-20). */
void *native_f32_arr_fold(void *acc, void *arr, void *f) {
    int64_t len = native_f32_arr_length(arr);
    void *result = acc;
    for (int64_t i = 0; i < len; i++) {
        double x = (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
        void *elem = march_alloc_float(x);
        void *prev = result;
        int prev_is_float = fold_acc_is_float(prev);
        march_incrc(f);
        result = call_closure_2(f, prev, elem);
        march_decrc(elem);
        fold_release_prev_acc(prev, prev_is_float);
    }
    march_decrc(f);
    return result;
}

void *native_f32_arr_from_list(void *lst) {
    int64_t n = 0;
    void *tmp = lst;
    while (*(int32_t *)((char *)tmp + 8) == 1) { n++; tmp = *(void **)((char *)tmp + 24); }
    void *arr = native_arr_alloc(n, 4, NATIVE_ELEM_F32);
    void *cur = lst;
    for (int64_t i = 0; i < n; i++) {
        /* List(Float) elements are BOXED — see native_float_arr_from_list. */
        void *boxed = *(void **)((char *)cur + 16);
        *(float *)((char *)arr + NATIVE_ARR_HDR + i * 4) = (float)march_unbox_float(boxed);
        cur = *(void **)((char *)cur + 24);
    }
    return arr;
}

void *native_f32_arr_to_list(void *arr) {
    int64_t len = native_f32_arr_length(arr);
    void *lst = make_nil();
    for (int64_t i = len - 1; i >= 0; i--) {
        /* Box each element — see native_float_arr_to_list's comment. */
        double v = (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
        void *boxed = march_alloc_float(v);
        void *cons = march_alloc(32);
        *(int32_t *)((char *)cons + 8) = 1;
        *(void **)((char *)cons + 16) = boxed;
        *(void **)((char *)cons + 24) = lst;
        lst = cons;
    }
    return lst;
}

/* ── Width conversions ── wrap/round per the narrow-store rule; never trap. */
void *native_float_to_f32_arr(void *arr) {
    int64_t len = native_float_arr_length(arr);
    void *out = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++) {
        double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        *(float *)((char *)out + NATIVE_ARR_HDR + i * 4) = (float)v;
    }
    return out;
}
void *native_f32_to_float_arr(void *arr) {
    int64_t len = native_f32_arr_length(arr);
    void *out = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++) {
        double v = (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
        memcpy((char *)out + NATIVE_ARR_HDR + i * 8, &v, 8);
    }
    return out;
}
void *native_int_to_i32_arr(void *arr) {
    int64_t len = native_int_arr_length(arr);
    void *out = native_arr_alloc(len, 4, NATIVE_ELEM_I32);
    for (int64_t i = 0; i < len; i++)
        *(int32_t *)((char *)out + NATIVE_ARR_HDR + i * 4) =
            (int32_t)*(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
    return out;
}
void *native_i32_to_int_arr(void *arr) {
    int64_t len = native_i32_arr_length(arr);
    void *out = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++)
        *(int64_t *)((char *)out + NATIVE_ARR_HDR + i * 8) =
            (int64_t)*(int32_t *)((char *)arr + NATIVE_ARR_HDR + i * 4);
    return out;
}
void *native_int_to_u8_arr(void *arr) {
    int64_t len = native_int_arr_length(arr);
    void *out = native_arr_alloc(len, 1, NATIVE_ELEM_U8);
    for (int64_t i = 0; i < len; i++)
        *(uint8_t *)((char *)out + NATIVE_ARR_HDR + i) =
            (uint8_t)*(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
    return out;
}
void *native_u8_to_int_arr(void *arr) {
    int64_t len = native_u8_arr_length(arr);
    void *out = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++)
        *(int64_t *)((char *)out + NATIVE_ARR_HDR + i * 8) =
            (int64_t)*(uint8_t *)((char *)arr + NATIVE_ARR_HDR + i);
    return out;
}
void *native_i32_to_f32_arr(void *arr) {
    int64_t len = native_i32_arr_length(arr);
    void *out = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++)
        *(float *)((char *)out + NATIVE_ARR_HDR + i * 4) =
            (float)*(int32_t *)((char *)arr + NATIVE_ARR_HDR + i * 4);
    return out;
}
void *native_u8_to_f32_arr(void *arr) {
    int64_t len = native_u8_arr_length(arr);
    void *out = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++)
        *(float *)((char *)out + NATIVE_ARR_HDR + i * 4) =
            (float)*(uint8_t *)((char *)arr + NATIVE_ARR_HDR + i);
    return out;
}

/* native_int_arr_filter_mask / native_float_arr_filter_mask:
 * Keep elements where the parallel TypedArray(Bool) mask is true.
 * TypedArray Bool elements are tagged scalars: true=(1<<1)|1=3, false=(0<<1)|1=1.
 * Raw >> 1 gives the actual boolean (1 for true, 0 for false). */
void *native_int_arr_filter_mask(void *arr, void *mask) {
    int64_t len = *(int64_t *)((char *)arr  + 16);
    int64_t mlen = *(int64_t *)((char *)mask + 16);
    if (len != mlen) {
        fprintf(stderr,
            "march: native_int_arr_filter_mask: array length %lld != mask length %lld\n",
            (long long)len, (long long)mlen); exit(1);
    }
    void *tmp = malloc((size_t)(len * 8));
    if (!tmp && len > 0) { fputs("march: out of memory\n", stderr); exit(1); }
    int64_t count = 0;
    for (int64_t i = 0; i < len; i++) {
        int64_t raw_bool = *(int64_t *)((char *)mask + TYPED_ARRAY_HDR_SIZE + i * 8);
        if (raw_bool >> 1)
            ((int64_t *)tmp)[count++] = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
    }
    void *out = native_arr_alloc(count, 8, NATIVE_ELEM_I64);
    memcpy((char *)out + NATIVE_ARR_HDR, tmp, (size_t)(count * 8));
    free(tmp);
    return out;
}

void *native_float_arr_filter_mask(void *arr, void *mask) {
    int64_t len = *(int64_t *)((char *)arr  + 16);
    int64_t mlen = *(int64_t *)((char *)mask + 16);
    if (len != mlen) {
        fprintf(stderr,
            "march: native_float_arr_filter_mask: array length %lld != mask length %lld\n",
            (long long)len, (long long)mlen); exit(1);
    }
    void *tmp = malloc((size_t)(len * 8));
    if (!tmp && len > 0) { fputs("march: out of memory\n", stderr); exit(1); }
    int64_t count = 0;
    for (int64_t i = 0; i < len; i++) {
        int64_t raw_bool = *(int64_t *)((char *)mask + TYPED_ARRAY_HDR_SIZE + i * 8);
        if (raw_bool >> 1) {
            double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
            memcpy((char *)tmp + count * 8, &v, 8);
            count++;
        }
    }
    void *out = native_arr_alloc(count, 8, NATIVE_ELEM_F64);
    memcpy((char *)out + NATIVE_ARR_HDR, tmp, (size_t)(count * 8));
    free(tmp);
    return out;
}

/* ── RingBuf: fixed-capacity circular buffer, always_linear ───────────────
 * Compiled backend for stdlib/ring_buf.march.  Mirrors the interpreter
 * (lib/eval/eval_runtime.ml ring_create/ring_push/ring_get/ring_pop_oldest).
 *
 * RingBuf is always_linear (lib/typecheck/typecheck_env.ml seeds the name),
 * so the typechecker guarantees every buffer has exactly one owner and every
 * operation is a consuming use.  The reference-count CONTRACT that lets the
 * in-place write stay unconditional (Part C, Phase C2 of
 * specs/plans/2026-09-25-send-data-race-freedom-plan.md):
 *
 *   A live cell has rc == 1 from make to its terminator, and no
 *   compiler-emitted RC operation ever touches it.  Every builtin here
 *   CONSUMES the buffer (owned, lib/tir/borrow.ml) and either returns the
 *   same cell with rc untouched (push, clear), returns it inside a fresh
 *   2-tuple (every reader: pop, get, peek_*, size, cap, snapshot), or
 *   releases it with march_decrc so the destructor runs (to_list, drop).
 *
 * Three facts of the compiled pipeline make that enough: Perceus emits no
 * inc or dec for a Lin variable; `let (v, rb2) = …` moves the pair's fields
 * out and frees only the shell; and a linear send hands the single reference
 * to the mailbox.  A cell can therefore cross an actor boundary (a move), but
 * never has two live references, so there is still no concurrent-alias
 * concern.  Tuple slots use the uniform convention (scalars low-bit tagged,
 * heap values raw): size/cap store (n << 1) | 1.
 *
 * A RingBuf(a) value is a resource cell (MARCH_RESOURCE_TAG, 40-byte layout
 *   [rc@0][tag@8][pad@12][native_ptr@16][dtor@24][type_id@32])
 * whose native_ptr points at a separately-calloc'd backing store and whose
 * dtor (march_ring_dtor) decrefs any live elements and frees the store when
 * the cell is released -- by march_decrc at zero (to_list, drop) or by
 * march_free (a dead linear binding; since C0 it runs the destructor too).
 * The backing store is deliberately NOT march_alloc'd: it is freed manually
 * by the dtor, so keeping it off the RC / live-alloc ledger stays symmetric.
 *
 * Elements are stored as uniform march_value words (heap ptr as-is, Int as
 * (n<<1)|1).  march_incrc/march_decrc are IS_HEAP_PTR-guarded, so immediates
 * are refcount-free.  Element ownership (mirrors NativeArray's element RC):
 *   - push transfers one reference into a slot (owned arg, no incref);
 *     overwriting a full slot decrefs the displaced oldest element.
 *   - pop moves a reference out (slot cleared, no decref).
 *   - get / peek / snapshot / to_list alias a COPY out (march_incrc first;
 *     the buffer keeps its own reference until it is released).
 *   - the dtor decrefs every still-occupied slot.
 * clear only resets the cursors (matches the interpreter: the backing array is
 * not zeroed), so its stale references are released later by overwrite or drop.
 *
 * Backing store: { int64 cap, head, size; int64 slots[cap] }.  head = next
 * write position; the logical index convention (0 = oldest) matches the March
 * API.  Occupancy is driven entirely by head/size, never by slot nullness. */
typedef struct { int64_t cap; int64_t head; int64_t size; int64_t slots[]; } march_ring;
/* RingBuf's fixed maximum capacity (elements); lib/eval/eval_builtins.ml and
 * stdlib/ring_buf.march state the same number. */
#define MARCH_RING_MAX_CAP 4294967296LL
#if SIZE_MAX > 0xFFFFFFFFu
_Static_assert(MARCH_RING_MAX_CAP <= (SIZE_MAX - sizeof(march_ring)) / 8,
               "ring_buf_make's store size, sizeof(march_ring) + cap * 8, must fit in size_t "
               "for every cap up to MARCH_RING_MAX_CAP");
#endif

static void march_ring_dtor(void *p) {
    march_ring *r = (march_ring *)p;
    if (!r) return;
    for (int64_t i = 0; i < r->cap; i++)
        if (r->slots[i]) march_decrc((void *)(uintptr_t)r->slots[i]);
    free(r);
}

static inline march_ring *ring_of(void *cell) {
    return (march_ring *)*(void **)((char *)cell + 16);
}

/* Physical slot index for logical position [i] (0 = oldest). Caller guarantees
 * 0 <= i < size. Oldest lives at head-size; C's signed % can go negative, so
 * normalise with (+cap)%cap. */
static inline int64_t ring_slot_idx(march_ring *r, int64_t i) {
    return (((r->head - r->size + i) % r->cap) + r->cap) % r->cap;
}

void *ring_buf_make(int64_t cap) {
    if (cap <= 0) {
        fprintf(stderr, "march: ring_buf_make: capacity must be > 0, got %lld\n",
                (long long)cap);
        exit(1);
    }
    /* RingBuf's fixed maximum capacity, 2^32 elements, checked before any
     * allocation: a larger cap fails the same way in every mode, whatever
     * calloc would do (under overcommit it can succeed lazily for tens of GB).
     * With a 64-bit size_t it also keeps sizeof(march_ring) + cap * 8 far
     * inside size_t (static-asserted above).  The interpreter's ring_buf_make
     * (lib/eval/eval_builtins.ml) prints the same message for the same caps. */
    if (cap > MARCH_RING_MAX_CAP) {
        fprintf(stderr, "march: ring_buf_make: capacity %lld exceeds the maximum %lld\n",
                (long long)cap, (long long)MARCH_RING_MAX_CAP);
        exit(1);
    }
    /* A 32-bit size_t cannot hold every store up to the maximum: such a cap
     * cannot be allocated, so it is out of memory rather than a wrapped size. */
    if ((uint64_t)cap > (SIZE_MAX - sizeof(march_ring)) / 8) {
        fprintf(stderr, "march: ring_buf_make: out of memory, capacity %lld\n", (long long)cap);
        exit(1);
    }
    march_ring *r = (march_ring *)calloc(1, sizeof(march_ring) + (size_t)cap * 8);
    if (!r) {
        fprintf(stderr, "march: ring_buf_make: out of memory, capacity %lld\n", (long long)cap);
        exit(1);
    }
    r->cap = cap; r->head = 0; r->size = 0;
    void *cell = march_alloc(40);
    ((march_hdr *)cell)->tag = MARCH_RESOURCE_TAG;
    *(void **)((char *)cell + 16) = r;
    *(void (**)(void *))((char *)cell + 24) = march_ring_dtor;
    /* type_id@32 = 0, stored explicitly (march_alloc does not zero); ring
     * cells never go through march_resource_get. */
    *(int64_t *)((char *)cell + 32) = 0;
    return cell;
}

/* Build the (answer, buffer) pair every reader returns.  The pair is a fresh
 * 16+16-byte tuple cell; [cell] goes in raw (rc untouched: the pair now holds
 * the one reference the caller handed us), [answer] is already a uniform
 * word (a niche Option pointer, a List pointer, or a tagged Int). */
static inline void *ring_pair(void *answer, void *cell) {
    void *tup = march_alloc(16 + 16);
    void **fp = (void **)((char *)tup + 16);
    fp[0] = answer;
    fp[1] = cell;
    return tup;
}

/* push(rb, x): x arrives as a uniform march_value word. Owned — stored without
 * an incref. Overwriting a full slot decrefs the displaced oldest element.
 * Returns the same cell. */
void *ring_buf_push(void *cell, void *x) {
    march_ring *r = ring_of(cell);
    int64_t old = r->slots[r->head];
    if (old) march_decrc((void *)(uintptr_t)old);
    r->slots[r->head] = (int64_t)(uintptr_t)x;
    r->head = (r->head + 1) % r->cap;
    if (r->size < r->cap) r->size++;
    return cell;
}

/* pop(rb): (Option(a), RingBuf(a)). The oldest element is removed and
 * returned as Option(a) (niche: None=0, Some(v)=v); ownership of the element
 * moves to the caller, the slot is cleared without a decref. */
void *ring_buf_pop(void *cell) {
    march_ring *r = ring_of(cell);
    if (r->size == 0) return ring_pair((void *)0, cell);
    int64_t idx = ring_slot_idx(r, 0);
    void *v = (void *)(uintptr_t)r->slots[idx];
    r->slots[idx] = 0;
    r->size--;
    return ring_pair(v, cell);
}

/* get(rb, i): (Option(a), RingBuf(a)); element at logical index i (0 =
 * oldest). The buffer keeps its reference, so the aliased-out copy is
 * incref'd. */
void *ring_buf_get(void *cell, int64_t i) {
    march_ring *r = ring_of(cell);
    if (i < 0 || i >= r->size) return ring_pair((void *)0, cell);
    void *v = (void *)(uintptr_t)r->slots[ring_slot_idx(r, i)];
    march_incrc(v);
    return ring_pair(v, cell);
}

void *ring_buf_peek_oldest(void *cell) {
    return ring_buf_get(cell, 0);
}

void *ring_buf_peek_newest(void *cell) {
    march_ring *r = ring_of(cell);
    return ring_buf_get(cell, r->size - 1);
}

/* has(rb, i): 1 when logical index i (0 = oldest) holds an element, else 0.
 * Not a March builtin: the compiled reader call sites ask it BEFORE pop/get/
 * peek_* whenever Option(a) is a boxed cell there (lib/tir/llvm_emit.ml,
 * emit_ring_buf_read).  The readers' niche answer cannot say it: a stored
 * element can itself be null (None, Dot, a nullary ctor of any niche-shaped
 * type), and then (None, rb) and (Some(None), rb) are the same words.  Pop
 * and both peeks hold an answer exactly when has(rb, 0); get(rb, i) exactly
 * when has(rb, i).  Borrows the cell. */
int64_t ring_buf_has(void *cell, int64_t i) {
    march_ring *r = ring_of(cell);
    return i >= 0 && i < r->size;
}

/* size(rb), cap(rb): (Int, RingBuf(a)); the Int is low-bit tagged, the
 * tuple-slot convention for scalars. */
void *ring_buf_size(void *cell) {
    return ring_pair((void *)(uintptr_t)((ring_of(cell)->size << 1) | 1), cell);
}
void *ring_buf_cap(void *cell) {
    return ring_pair((void *)(uintptr_t)((ring_of(cell)->cap << 1) | 1), cell);
}

/* clear(rb): reset cursors only, return the same cell. Matches the
 * interpreter — the backing array is not zeroed, so any stale references
 * remain owned by the buffer and are released on a later overwrite or when
 * the buffer is released. */
void *ring_buf_clear(void *cell) {
    march_ring *r = ring_of(cell);
    r->head = 0;
    r->size = 0;
    return cell;
}

/* Oldest-to-newest as List(a). Each aliased element is incref'd (the list
 * gets its own references; the buffer keeps its copies). */
static void *ring_elements_as_list(march_ring *r) {
    void *lst = make_nil();
    for (int64_t i = r->size - 1; i >= 0; i--) {
        void *v = (void *)(uintptr_t)r->slots[ring_slot_idx(r, i)];
        march_incrc(v);
        lst = make_cons(v, lst);
    }
    return lst;
}

/* snapshot(rb): (List(a), RingBuf(a)); read the elements out and keep the
 * buffer. */
void *ring_buf_snapshot(void *cell) {
    return ring_pair(ring_elements_as_list(ring_of(cell)), cell);
}

/* to_list(rb): List(a), and the buffer ENDS: our (only) reference is released
 * and the destructor frees the store and decrefs the elements the list did
 * not already take its own references to. */
void *ring_buf_to_list(void *cell) {
    void *lst = ring_elements_as_list(ring_of(cell));
    march_decrc(cell);
    return lst;
}

/* drop(rb): Unit; the buffer ENDS. Returns NULL, the compiled Unit value. */
void *ring_buf_drop(void *cell) {
    march_decrc(cell);
    return (void *)0;
}

/* ── UUID v7 ──────────────────────────────────────────────────────────── */
#include <sys/time.h>

static void uuid_v7_bytes(uint8_t bytes[16], int64_t ts_ms) {
#if defined(__APPLE__)
    arc4random_buf(bytes, 16);
#else
    {
        ssize_t n;
        int fd = open("/dev/urandom", O_RDONLY);
        if (fd >= 0) { n = read(fd, bytes, 16); close(fd); }
        (void)n;
    }
#endif
    bytes[0] = (uint8_t)(ts_ms >> 40);
    bytes[1] = (uint8_t)(ts_ms >> 32);
    bytes[2] = (uint8_t)(ts_ms >> 24);
    bytes[3] = (uint8_t)(ts_ms >> 16);
    bytes[4] = (uint8_t)(ts_ms >>  8);
    bytes[5] = (uint8_t)(ts_ms      );
    bytes[6] = (uint8_t)((bytes[6] & 0x0f) | 0x70);  /* version 7 */
    bytes[8] = (uint8_t)((bytes[8] & 0x3f) | 0x80);  /* variant 10xx */
}

/* uuid_v7_at(unix_ms) / uuid_v7(): March builtins, compiled through explicit
 * rows in lib/tir/llvm_builtins.ml.  Until 2026-09-25 these were the
 * unprefixed C functions `uuid_v7_at` / `uuid_v7`, reached only through
 * mangle_extern's identity fallthrough -- so no capability table knew the
 * symbol and a compiled uuid_v7() left no IO.Clock marker in the binary.
 * A negative timestamp is an error, as in the interpreter (eval_builtins.ml). */
void *march_uuid_v7_at(int64_t ts_ms) {
    if (ts_ms < 0) {
        fprintf(stderr, "march: runtime error: uuid_v7_at: negative timestamp %lld\n",
                (long long)ts_ms);
        exit(1);
    }
    uint8_t b[16]; uuid_v7_bytes(b, ts_ms);
    char buf[37];
    snprintf(buf, sizeof(buf),
        "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        b[0],b[1],b[2],b[3], b[4],b[5], b[6],b[7], b[8],b[9],
        b[10],b[11],b[12],b[13],b[14],b[15]);
    return march_string_lit(buf, 36);
}

void *march_uuid_v7(void) {
    struct timeval tv; gettimeofday(&tv, NULL);
    int64_t ts_ms = (int64_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
    return march_uuid_v7_at(ts_ms);
}

/* ── Logger builtins ─────────────────────────────────────────────────── */
/*
 * Every logger builtin is a `march_logger_*` C function reached through an
 * explicit row (with a declare) in lib/tir/llvm_builtins.ml.  Until
 * 2026-09-26 the v2 half (field stack, appenders, module levels) was a set of
 * UNPREFIXED C functions (`logger_add_field`, `logger_dispatch`, ...) that
 * linked only through mangle_extern's identity fallthrough, with a `declare`
 * synthesized from each call site's March types
 * (specs/progress/2026-09-26-same-named-builtin-abi-audit.md).
 *
 * Unit-returning entries return NULL: the compiled Unit value is 0 (see
 * mk_ok_unit), and a fresh 16-byte cell here was never released by anyone.
 *
 * Ownership (lib/tir/borrow.ml): add_context / add_field and
 * register_appender STORE their arguments (owned); every other heap
 * argument is only read (borrowed). */

static int64_t march_logger_level_val = 1;   /* Debug=0, Info=1, Warn=2, Error=3; Info
                                                by default, as the interpreter
                                                (eval_runtime.ml's logger_level) */
static pthread_mutex_t march_logger_mutex = PTHREAD_MUTEX_INITIALIZER;

static void *logger_nil(void) {
    return make_nil();
}

static void *logger_cons(void *head, void *tail) {
    return make_cons(head, tail);
}

static void *logger_tuple2(void *a, void *b) {
    void *tup = march_alloc(32);
    /* tag stays 0 */
    void **fp = (void **)((char *)tup + 16);
    fp[0] = a;
    fp[1] = b;
    return tup;
}

/* Print a March List((String,String)) as  key=val, key2=val2 */
static void logger_print_pairs(void *lst) {
    int first = 1;
    while (1) {
        int32_t tag = *(int32_t *)((char *)lst + 8);
        if (tag == 0) break;  /* Nil */
        void *tup  = *(void **)((char *)lst + 16);
        lst        = *(void **)((char *)lst + 24);
        void *k    = *(void **)((char *)tup + 16);
        void *v    = *(void **)((char *)tup + 24);
        march_string *ks = (march_string *)k;
        march_string *vs = (march_string *)v;
        if (!first) fputs(", ", stderr);
        fwrite(ks->data, 1, (size_t)ks->len, stderr);
        fputc('=', stderr);
        fwrite(vs->data, 1, (size_t)vs->len, stderr);
        first = 0;
    }
}

void *march_logger_set_level(int64_t level) {
    pthread_mutex_lock(&march_logger_mutex);
    march_logger_level_val = level;
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

int64_t march_logger_get_level(void) {
    return march_logger_level_val;
}

/* logger_write(level_str, msg, ctx, extra) → unit.  Borrows all four.
 * Writes:  [LEVEL] message {ctx_key=val, extra_key=val}  to stderr. */
void *march_logger_write(void *level_str, void *msg, void *ctx, void *extra) {
    march_string *ls = (march_string *)level_str;
    march_string *ms = (march_string *)msg;
    fputc('[', stderr);
    fwrite(ls->data, 1, (size_t)ls->len, stderr);
    fputs("] ", stderr);
    fwrite(ms->data, 1, (size_t)ms->len, stderr);
    /* Check if either ctx or extra has any entries */
    int32_t ctx_tag   = *(int32_t *)((char *)ctx   + 8);
    int32_t extra_tag = *(int32_t *)((char *)extra  + 8);
    if (ctx_tag != 0 || extra_tag != 0) {
        fputs(" {", stderr);
        logger_print_pairs(ctx);
        /* If both non-empty, separate with comma */
        if (ctx_tag != 0 && extra_tag != 0) fputs(", ", stderr);
        logger_print_pairs(extra);
        fputc('}', stderr);
    }
    fputc('\n', stderr);
    return NULL;
}

/* ── Logger v2 builtins (structured fields + appenders) ──────────────── */

/* List(LogField), head = most recent push.  The runtime owns one reference
 * to the head cell; each cell owns its field and its tail. */
static void *logger_v2_field_stack = NULL;

static void *logger_v2_stack(void) {
    if (!logger_v2_field_stack) logger_v2_field_stack = logger_nil();
    return logger_v2_field_stack;
}

static int64_t logger_v2_depth(void *lst) {
    int64_t n = 0;
    while (*(int32_t *)((char *)lst + 8) != 0) {
        lst = *(void **)((char *)lst + 24);
        n++;
    }
    return n;
}

/* Release one reference to a LogValue.  Only LStr (tag 0) has a heap
 * payload; LInt / LFloat / LBool / LAtom carry scalars.  Children are read
 * BEFORE the decrement: once another holder may be the last one, the cell is
 * theirs to free or reuse. */
static void logger_release_value(void *v) {
    if (!IS_HEAP_PTR(v)) return;
    int32_t tag = *(int32_t *)((char *)v + 8);
    void *payload = *(void **)((char *)v + 16);
    if (march_decrc_freed(v) && tag == 0) march_decrc(payload);
}

/* Release one reference to a LogField(key, value). */
static void logger_release_field(void *f) {
    if (!IS_HEAP_PTR(f)) return;
    void *k = *(void **)((char *)f + 16);
    void *v = *(void **)((char *)f + 24);
    if (march_decrc_freed(f)) {
        march_decrc(k);
        logger_release_value(v);
    }
}

/* Pop the head cell of the stack: the stack takes its own reference to the
 * tail, then releases its reference to the popped cell (and, if that was the
 * last one, the cell's field and its reference to the tail).  A list handed
 * out by logger_get_fields that still holds the cell keeps it alive. */
static void logger_v2_pop_one(void) {
    void *cell = logger_v2_field_stack;
    void *field = *(void **)((char *)cell + 16);
    void *tail  = *(void **)((char *)cell + 24);
    march_incrc(tail);
    logger_v2_field_stack = tail;
    if (march_decrc_freed(cell)) {
        logger_release_field(field);
        march_decrc(tail);
    }
}

/* A LogFloat rendered as the interpreter renders it: OCaml's
 * string_of_float, i.e. "%.12g" plus a trailing "." when the result would
 * otherwise read as an integer ("2." not "2", "1.5", "1e+20", "inf"). */
static void logger_float_str(double f, char *buf, size_t cap) {
    if (isnan(f)) { snprintf(buf, cap, "nan"); return; }  /* never "-nan": see march_format_float_ocaml */
    snprintf(buf, cap, "%.12g", f);
    for (const char *c = buf; *c; c++)
        if (!(*c == '-' || (*c >= '0' && *c <= '9'))) return;
    size_t n = strlen(buf);
    if (n + 1 < cap) { buf[n] = '.'; buf[n + 1] = '\0'; }
}

/* An atom's name.  Atoms compile to nameless FNV-1a hashes; each compiled
 * module carries its own hash -> ":name" table as a generated INTERNAL
 * function (llvm_toplevel.ml's emit_atom_show_table, emitted for any module
 * that shows an atom or logs) and registers it here from a module
 * constructor, unregistering it from a destructor so a dlclose'd REPL
 * fragment or hot patch never leaves a dangling entry.  A registered namer
 * answers NULL for a hash its module never saw; the lookup tries every
 * registered table, newest first, and renders "null" when none knows it.
 *
 * The runtime deliberately defines no march_atom_to_string symbol.  Until
 * 2026-09-29 it had a weak default of that name, and on Linux (flat ELF
 * lookup) a REPL JIT fragment dlopen'd after the runtime .so bound its own
 * `show(:ok)` call to that stub, which answered NULL: the fragment printed
 * "null".  The generated table is internal now, so nothing can interpose it. */
typedef void *(*march_atom_namer_fn)(int64_t);
typedef struct march_atom_namer_node {
    march_atom_namer_fn fn;
    struct march_atom_namer_node *next;
} march_atom_namer_node;
static march_atom_namer_node *march_atom_namers = NULL;
static pthread_mutex_t march_atom_namers_mu = PTHREAD_MUTEX_INITIALIZER;

void march_set_atom_namer(void *fn) {
    if (!fn) return;
    march_atom_namer_node *n = malloc(sizeof *n);
    if (!n) return;
    n->fn = (march_atom_namer_fn)fn;
    pthread_mutex_lock(&march_atom_namers_mu);
    /* Idempotent: a --jit program fragment registers its table explicitly
     * from its entry (ORC runs no global constructors) AND through its
     * constructor when the clang backend dlopens it. */
    for (march_atom_namer_node *e = march_atom_namers; e; e = e->next) {
        if ((void *)e->fn == fn) {
            pthread_mutex_unlock(&march_atom_namers_mu);
            free(n);
            return;
        }
    }
    n->next = march_atom_namers;
    march_atom_namers = n;
    pthread_mutex_unlock(&march_atom_namers_mu);
}

void march_unset_atom_namer(void *fn) {
    pthread_mutex_lock(&march_atom_namers_mu);
    for (march_atom_namer_node **pp = &march_atom_namers; *pp; pp = &(*pp)->next) {
        if ((void *)(*pp)->fn == fn) {
            march_atom_namer_node *dead = *pp;
            *pp = dead->next;
            free(dead);
            break;
        }
    }
    pthread_mutex_unlock(&march_atom_namers_mu);
}

/* ":name" for [h] as a fresh March String, or NULL if no registered table
 * knows it. */
static void *march_atom_name_lookup(int64_t h) {
    void *name = NULL;
    pthread_mutex_lock(&march_atom_namers_mu);
    for (march_atom_namer_node *n = march_atom_namers; n && !name; n = n->next)
        name = n->fn(h);
    pthread_mutex_unlock(&march_atom_namers_mu);
    return name;
}

/* ":name" for [h] from any registered table, or NULL.  A JIT/REPL module's
 * generated @march_atom_to_string falls back to this for a hash its own
 * table lacks: under --jit the call `show(:zz)` lands in the precompiled
 * stdlib prelude's table, which only knows the stdlib's atoms, while :zz
 * is in the program fragment's table. */
void *march_atom_name_registered(int64_t h) {
    return march_atom_name_lookup(h);
}

/* Public face of march_atom_name_lookup for the REPL JIT's value printer
 * (lib/jit/repl_jit.ml, pp_atom_word), which dlsym's it from the runtime .so
 * to render an atom it found in a heap cell: the stdlib precompile registers
 * its table, so an atom a precompiled stdlib fn returned (UUID.parse's
 * :invalid) is named here.  Writes ":name" NUL-terminated into buf
 * (truncated to cap - 1 bytes) and returns its length, or -1 if no
 * registered table knows [h].  A C string rather than a March String so the
 * caller never has to decode an SSO immediate. */
int64_t march_atom_name_cstr(int64_t h, char *buf, int64_t cap) {
    if (!buf || cap <= 0) return -1;
    void *name = march_atom_name_lookup(h);
    if (!name) return -1;
    char sso[MARCH_SSO_MAX + 1];
    int64_t n = march_str_len(name);
    if (n >= cap) n = cap - 1;
    memcpy(buf, march_str_data(name, sso), (size_t)n);
    buf[n] = '\0';
    march_decrc(name);
    return n;
}

/* The text of a non-String LogValue, as eval_runtime.ml's
 * log_value_to_string renders it.  An LAtom renders as ":name" through the
 * program's atom table (until 2026-09-28 it always rendered as "null"). */
static void logvalue_scalar_str(void *lv, char *buf, size_t cap) {
    int32_t tag = IS_HEAP_PTR(lv) ? *(int32_t *)((char *)lv + 8) : -1;
    switch (tag) {
    case 1: snprintf(buf, cap, "%" PRId64, *(int64_t *)((char *)lv + 16)); break;
    case 2: { double f; memcpy(&f, (char *)lv + 16, 8); logger_float_str(f, buf, cap); break; }
    case 3: snprintf(buf, cap, "%s", *(int64_t *)((char *)lv + 16) ? "true" : "false"); break;
    case 4: {
        void *name = march_atom_name_lookup(*(int64_t *)((char *)lv + 16));
        if (!name) { snprintf(buf, cap, "null"); break; }
        char sso[MARCH_SSO_MAX + 1];
        int64_t n = march_str_len(name);
        if ((size_t)n >= cap) n = (int64_t)cap - 1;
        memcpy(buf, march_str_data(name, sso), (size_t)n);
        buf[n] = '\0';
        march_decrc(name);
        break;
    }
    default: snprintf(buf, cap, "null"); break;
    }
}

/* A log line under construction.  The no-appender fallback formats the
 * whole line here and hands it to stderr in ONE fwrite: stderr is
 * unbuffered, so the old per-piece fputc/fwrite/fputs calls cost one
 * write(2) each -- about eight per line, all under march_logger_mutex.
 * Profiling a Bastion app (2026-12) put ~87% of a plaintext request's CPU
 * in those writes.  One write per line also keeps concurrent lines from
 * interleaving mid-line. */
typedef struct {
    char  *p;
    size_t len, cap;
    char   inl[512];
} logger_line;

static void logger_line_init(logger_line *b) {
    b->p = b->inl; b->len = 0; b->cap = sizeof b->inl;
}

static void logger_line_put(logger_line *b, const char *s, size_t n) {
    if (b->len + n > b->cap) {
        size_t cap = b->cap * 2;
        while (cap < b->len + n) cap *= 2;
        char *np = malloc(cap);
        if (!np) return;                      /* drop the piece, keep the line */
        memcpy(np, b->p, b->len);
        if (b->p != b->inl) free(b->p);
        b->p = np; b->cap = cap;
    }
    memcpy(b->p + b->len, s, n);
    b->len += n;
}

static void logger_line_puts(logger_line *b, const char *s) {
    logger_line_put(b, s, strlen(s));
}

/* A March String (heap or SSO immediate). */
static void logger_line_str(logger_line *b, void *s) {
    char sso[MARCH_SSO_MAX + 1];
    logger_line_put(b, march_str_data(s, sso), (size_t)march_str_len(s));
}

static void logger_line_emit(logger_line *b) {
    logbuf_append(2, b->p, b->len, "", 0);
    if (b->p != b->inl) free(b->p);
}

static void logvalue_print(logger_line *b, void *lv) {
    if (IS_HEAP_PTR(lv) && *(int32_t *)((char *)lv + 8) == 0) {   /* LStr */
        logger_line_str(b, *(void **)((char *)lv + 16));
        return;
    }
    char buf[64];
    logvalue_scalar_str(lv, buf, sizeof buf);
    logger_line_puts(b, buf);
}

static void logger_v2_print_fields(logger_line *b, void *lst) {
    int first = 1;
    while (*(int32_t *)((char *)lst + 8) != 0) {
        void *field = *(void **)((char *)lst + 16);
        lst         = *(void **)((char *)lst + 24);
        void *k = *(void **)((char *)field + 16);
        void *v = *(void **)((char *)field + 24);
        if (!first) logger_line_put(b, ", ", 2);
        logger_line_str(b, k);
        logger_line_put(b, "=", 1);
        logvalue_print(b, v);
        first = 0;
    }
}

/* Stores key and value in the new LogField (owned). */
void *march_logger_add_field(void *key, void *value) {
    pthread_mutex_lock(&march_logger_mutex);
    void *field = march_alloc(32);  /* LogField(key,value): hdr(16)+key(8)+value(8) */
    *(void **)((char *)field + 16) = key;
    *(void **)((char *)field + 24) = value;
    logger_v2_field_stack = logger_cons(field, logger_v2_stack());
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

int64_t march_logger_field_count(void) {
    pthread_mutex_lock(&march_logger_mutex);
    int64_t n = logger_v2_depth(logger_v2_stack());
    pthread_mutex_unlock(&march_logger_mutex);
    return n;
}

/* A NEW reference to the stack.  Until 2026-09-26 this returned the stored
 * list without march_incrc, so the caller's drop freed the runtime's own
 * stack: `Logger.current_fields()` followed by any logger call aborted with
 * "RC underflow" (or read freed memory). */
void *march_logger_get_fields(void) {
    pthread_mutex_lock(&march_logger_mutex);
    void *lst = logger_v2_stack();
    march_incrc(lst);
    pthread_mutex_unlock(&march_logger_mutex);
    return lst;
}

void *march_logger_pop_to_depth(int64_t depth) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_v2_stack();
    while (logger_v2_depth(logger_v2_field_stack) > depth)
        logger_v2_pop_one();
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

/* ── v1 context: the SAME stack as the v2 fields ──────────────────────
 * The interpreter keeps one field stack: logger_add_context pushes
 * LogField(key, LStr(value)) onto it, logger_clear_context empties it, and
 * logger_get_context renders it as List((String, String)).  Until 2026-09-26
 * the compiled runtime kept a separate v1 list, so Logger.with_context never
 * reached a v2 log line, and Logger.clear_context ("Remove all log fields
 * (v1 + v2)") left every v2 field in place. */
void *march_logger_add_context(void *key, void *value) {
    void *lstr = march_alloc(24);          /* LStr(value): tag 0 */
    *(void **)((char *)lstr + 16) = value;
    return march_logger_add_field(key, lstr);
}

void *march_logger_clear_context(void) {
    return march_logger_pop_to_depth(0);
}

/* A FRESH List((String, String)), most recent first; non-String values are
 * rendered as text.  The caller owns the result.  (Until 2026-09-26 this
 * returned the runtime's stored v1 list without a reference, so the caller's
 * drop freed it.) */
void *march_logger_get_context(void) {
    pthread_mutex_lock(&march_logger_mutex);
    int64_t n = logger_v2_depth(logger_v2_stack());
    void **pairs = n > 0 ? malloc((size_t)n * sizeof(void *)) : NULL;
    int64_t i = 0;
    for (void *lst = logger_v2_field_stack; *(int32_t *)((char *)lst + 8) != 0;
         lst = *(void **)((char *)lst + 24)) {
        void *field = *(void **)((char *)lst + 16);
        void *k = *(void **)((char *)field + 16);
        void *v = *(void **)((char *)field + 24);
        void *vs;
        if (IS_HEAP_PTR(v) && *(int32_t *)((char *)v + 8) == 0) {
            vs = *(void **)((char *)v + 16);
            march_incrc(vs);
        } else {
            char buf[64];
            logvalue_scalar_str(v, buf, sizeof buf);
            vs = march_string_lit(buf, (int64_t)strlen(buf));
        }
        march_incrc(k);
        pairs[i++] = logger_tuple2(k, vs);
    }
    pthread_mutex_unlock(&march_logger_mutex);
    void *out = logger_nil();
    while (i > 0) out = logger_cons(pairs[--i], out);
    free(pairs);
    return out;
}

/* Appenders: (name, LogEntry -> Unit) callbacks, newest first, as the
 * interpreter keeps them (eval_builtins.ml: register prepends and replaces
 * any entry of the same name; logger_appender_names lists newest first;
 * dispatch calls every appender in that order).
 *
 * Ownership (lib/tir/borrow.ml): logger_register_appender STORES both its
 * arguments, so they arrive owned and the registry holds that reference
 * until the entry is replaced, removed or cleared, when it releases both.
 * remove_appender only reads its name (borrowed).  Releasing a closure can
 * free what it captured, so every release happens after the mutex is
 * dropped.
 *
 * Until 2026-09-28 the compiled runtime kept no registry at all: register
 * was a no-op, list_appenders was always [], and dispatch always printed the
 * no-appender fallback line. */
typedef struct logger_appender {
    void *name;                     /* March String, owned */
    void *cb;                       /* March closure LogEntry -> Unit, owned */
    struct logger_appender *next;
} logger_appender;
static logger_appender *logger_appenders = NULL;

static int logger_str_eq(void *a, void *b) {
    char sa[MARCH_SSO_MAX + 1], sb[MARCH_SSO_MAX + 1];
    int64_t la = march_str_len(a), lb = march_str_len(b);
    return la == lb && memcmp(march_str_data(a, sa), march_str_data(b, sb), (size_t)la) == 0;
}

/* Unlink every entry named [name]; the caller releases them unlocked. */
static logger_appender *logger_appender_unlink_locked(void *name) {
    logger_appender *removed = NULL;
    logger_appender **pp = &logger_appenders;
    while (*pp) {
        logger_appender *e = *pp;
        if (logger_str_eq(e->name, name)) {
            *pp = e->next;
            e->next = removed;
            removed = e;
        } else {
            pp = &e->next;
        }
    }
    return removed;
}

static void logger_appender_free_list(logger_appender *e) {
    while (e) {
        logger_appender *next = e->next;
        march_decrc(e->name);
        march_decrc(e->cb);
        free(e);
        e = next;
    }
}

void *march_logger_register_appender(void *name, void *cb) {
    logger_appender *e = malloc(sizeof *e);
    e->name = name;
    e->cb = cb;
    pthread_mutex_lock(&march_logger_mutex);
    logger_appender *old = logger_appender_unlink_locked(name);
    e->next = logger_appenders;
    logger_appenders = e;
    pthread_mutex_unlock(&march_logger_mutex);
    logger_appender_free_list(old);
    return NULL;
}

void *march_logger_remove_appender(void *name) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_appender *old = logger_appender_unlink_locked(name);
    pthread_mutex_unlock(&march_logger_mutex);
    logger_appender_free_list(old);
    return NULL;
}

void *march_logger_clear_appenders(void) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_appender *old = logger_appenders;
    logger_appenders = NULL;
    pthread_mutex_unlock(&march_logger_mutex);
    logger_appender_free_list(old);
    return NULL;
}

/* A FRESH List(String) of the names, newest first; the caller owns it. */
void *march_logger_appender_names(void) {
    pthread_mutex_lock(&march_logger_mutex);
    int64_t n = 0;
    for (logger_appender *e = logger_appenders; e; e = e->next) n++;
    void **names = n > 0 ? malloc((size_t)n * sizeof(void *)) : NULL;
    int64_t i = 0;
    for (logger_appender *e = logger_appenders; e; e = e->next) {
        march_incrc(e->name);
        names[i++] = e->name;
    }
    pthread_mutex_unlock(&march_logger_mutex);
    void *out = logger_nil();
    while (i > 0) out = logger_cons(names[--i], out);
    free(names);
    return out;
}

/* What an appender callback receives: Logger.AppenderCall(level_string,
 * msg, ts_ms, source, fields), a fresh cell holding its own reference to
 * each heap argument (the caller's are borrowed).  The callback is
 * stdlib/logger.march's `deliver` wrapper, which builds the LogEntry in
 * March: the runtime cannot build a Logger.Level itself, because the
 * compiler picks its constructor tags (they are not 0..3 when another type
 * is also named Level).  AppenderCall is a single-constructor type with a
 * name nothing else uses, so its tag is 0; like any constructor field its
 * Int is stored raw. */
static void *logger_appender_call(void *level_str, void *msg, int64_t ts_ms,
                                  void *source, void *fields) {
    void *cell = march_alloc(16 + 5 * 8);
    void **fp = (void **)((char *)cell + 16);
    march_incrc(level_str); fp[0] = level_str;
    march_incrc(msg);       fp[1] = msg;
    *(int64_t *)&fp[2] = ts_ms;
    march_incrc(source);    fp[3] = source;
    march_incrc(fields);    fp[4] = fields;
    return cell;
}

/* logger_dispatch(level, msg, source, fields): borrows all four.  `fields`
 * is the COMPLETE field list: stdlib/logger.march's do_log / do_log_in
 * already append the context stack (logger_get_fields) to it, so the stack
 * is not printed again here -- until 2026-09-26 every context field was
 * printed twice compiled.
 *
 * With appenders registered, each one is called with a fresh AppenderCall,
 * newest registration first, and nothing is printed; with none, this is the
 * interpreter's no-appender fallback line on stderr.  The mutex is NOT held
 * across an appender call: an appender may log, register or remove. */
void *march_logger_dispatch(void *level_str, void *msg, void *module_name, void *fields) {
    pthread_mutex_lock(&march_logger_mutex);
    int64_t n = 0;
    for (logger_appender *e = logger_appenders; e; e = e->next) n++;
    if (n == 0) {
        /* The arguments are borrowed from the caller, so formatting needs
         * no lock: the mutex guards only the appender list. */
        pthread_mutex_unlock(&march_logger_mutex);
        logger_line b;
        logger_line_init(&b);
        logger_line_put(&b, "[", 1);
        logger_line_str(&b, level_str);
        logger_line_put(&b, "] ", 2);
        logger_line_str(&b, msg);
        if (fields && *(int32_t *)((char *)fields + 8) != 0) {
            logger_line_put(&b, " {", 2);
            logger_v2_print_fields(&b, fields);
            logger_line_put(&b, "}", 1);
        }
        logger_line_put(&b, "\n", 1);
        logger_line_emit(&b);
        return NULL;
    }
    /* Snapshot: each callback gets its own reference, which its call
     * consumes (the closure-call convention, march_runtime.h), so a
     * concurrent remove/clear cannot free one mid-call. */
    void **cbs = malloc((size_t)n * sizeof(void *));
    int64_t i = 0;
    for (logger_appender *e = logger_appenders; e; e = e->next) {
        march_incrc(e->cb);
        cbs[i++] = e->cb;
    }
    pthread_mutex_unlock(&march_logger_mutex);
    struct timeval tv;
    gettimeofday(&tv, NULL);
    int64_t ts_ms = (int64_t)tv.tv_sec * 1000 + (int64_t)tv.tv_usec / 1000;
    /* The appenders' println / IO.warn lines go to the log buffer.  Read the
     * slot again afterwards: the green thread may have moved to another OS
     * thread inside a callback, but march_proc.log_depth moves with it. */
    ++*log_depth_slot();
    for (i = 0; i < n; i++) {
        void *entry = logger_appender_call(level_str, msg, ts_ms, module_name, fields);
        (void)call_closure_1(cbs[i], entry);   /* consumes cb ref and entry; Unit */
    }
    --*log_depth_slot();
    free(cbs);
    return NULL;
}

/* Per-module level overrides.  Until 2026-09-26 set/clear were no-ops and
 * logger_module_level always answered the global level, so
 * Logger.set_module_level / Logger.log_in filtered differently compiled.
 * The module name is copied; the String argument is borrowed. */
typedef struct logger_mod_level {
    char *name;
    size_t len;
    int64_t level;
    struct logger_mod_level *next;
} logger_mod_level;
static logger_mod_level *logger_mod_levels = NULL;

static logger_mod_level **logger_mod_find(march_string *m) {
    logger_mod_level **pp = &logger_mod_levels;
    while (*pp) {
        if ((*pp)->len == (size_t)m->len && memcmp((*pp)->name, m->data, (size_t)m->len) == 0)
            return pp;
        pp = &(*pp)->next;
    }
    return pp;
}

void *march_logger_set_module_level(void *mod, int64_t lv) {
    march_string *m = (march_string *)mod;
    pthread_mutex_lock(&march_logger_mutex);
    logger_mod_level **pp = logger_mod_find(m);
    if (*pp) {
        (*pp)->level = lv;
    } else {
        logger_mod_level *e = malloc(sizeof *e);
        e->name = malloc((size_t)m->len + 1);
        memcpy(e->name, m->data, (size_t)m->len);
        e->name[m->len] = '\0';
        e->len = (size_t)m->len;
        e->level = lv;
        e->next = NULL;
        *pp = e;
    }
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

void *march_logger_clear_module_level(void *mod) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_mod_level **pp = logger_mod_find((march_string *)mod);
    if (*pp) {
        logger_mod_level *e = *pp;
        *pp = e->next;
        free(e->name);
        free(e);
    }
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

int64_t march_logger_module_level(void *mod) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_mod_level **pp = logger_mod_find((march_string *)mod);
    int64_t lv = *pp ? (*pp)->level : march_logger_level_val;
    pthread_mutex_unlock(&march_logger_mutex);
    return lv;
}

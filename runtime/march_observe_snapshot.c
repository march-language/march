/* march_observe_snapshot.c — the observe socket's snapshot verbs (R1 of
 * specs/plans/2026-09-28-observe-recon-shell-plan.md).
 *
 *   ACTORS [sort] [n]  the live actors, sorted (mbox|status|epoch|pid), at most n
 *   ACTOR <pid>        one actor: its row, children, supervisor config, death kind
 *   TREE               the supervision tree, plus the unsupervised actors
 *   NAMES              registered name -> pid
 *   SCHED              per-scheduler and global scheduler counters
 *   MEM                RSS, peak RSS, live heap objects, queued messages
 *   EPOCHS             hot-reload epochs, pins, slots and delivery counters
 *   SNAPSHOT [s,...]   several of the above in one reply (default: all)
 *
 * Everything here reads data the runtime already keeps: no new counters, so
 * nothing on a scheduler's hot path changes.  The actor verbs work from ONE
 * copy-out walk (march_obs_actors, in march_runtime.c next to the actor
 * table); sorting, tree building and JSON all happen after that walk's
 * critical section, with no lock held.
 *
 * Observe tier: no verb here reports an actor's crash MESSAGE (panic text can
 * carry payloads, C7 of the plan), only the death kind. */
#define _GNU_SOURCE
#include "march_observe.h"
#include "march_runtime.h"
#include "march_scheduler.h"
#include "march_dispatch.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach/mach.h>
#endif

#define ACTORS_DEFAULT_N 100
#define ACTORS_MAX_N     10000
#define TREE_MAX_DEPTH   64
#define TREE_MAX_NODES   10000

/* TREE inside SNAPSHOT nests: snapshot object, tree object, roots array, then
 * a node object and its children array per level. */
_Static_assert(3 + 2 * TREE_MAX_DEPTH + 2 <= MARCH_JW_MAX_DEPTH,
               "the JSON writer must nest deeper than the deepest TREE");

static void fill_crash_counts(march_obs_actor *rows, size_t n);
static int cmp_i64(const void *x, const void *y);
static const char *verb_crashes(march_jw *w, const char *args);

/* ── Field renderers ──────────────────────────────────────────────────── */

static const char *status_name(int s) {
    switch (s) {
    case PROC_RUNNABLE: return "runnable";
    case PROC_RUNNING:  return "running";
    case PROC_WAITING:  return "waiting";
    case PROC_DEAD:     return "exiting";   /* proc finished, death not yet claimed */
    case PROC_PARKED:   return "waiting";   /* transient half of a park */
    default:            return "starting";  /* spawned, green thread not activated */
    }
}

static const char *policy_name(int p) {
    switch (p) {
    case MARCH_MBOX_DROP_NEW: return "drop_new";
    case MARCH_MBOX_DROP_OLD: return "drop_old";
    case MARCH_MBOX_BLOCK:    return "block";
    default:                  return "unbounded";
    }
}

static const char *death_kind(int reason) {
    switch (reason) {
    case MARCH_DEATH_KILLED: return "Killed";
    case MARCH_DEATH_CRASH:  return "Crash";
    default:                 return "Normal";
    }
}

static const char *strategy_name(int s) {
    switch (s) {
    case 1:  return "one_for_all";
    case 2:  return "rest_for_one";
    default: return "one_for_one";
    }
}

static void write_names(march_jw *w, const march_obs_actor *r) {
    march_jw_arr_begin(w);
    for (int k = 0; k < r->n_names; k++) march_jw_str(w, r->names[k]);
    march_jw_arr_end(w);
}

static void write_type(march_jw *w, const march_obs_actor *r) {
    if (r->type[0]) march_jw_str(w, r->type); else march_jw_null(w);
}

static void write_row(march_jw *w, const march_obs_actor *r) {
    march_jw_obj_begin(w);
    march_jw_key(w, "pid");         march_jw_i64(w, r->pid);
    march_jw_key(w, "type");        write_type(w, r);
    march_jw_key(w, "names");       write_names(w, r);
    march_jw_key(w, "status");      march_jw_str(w, status_name(r->status));
    march_jw_key(w, "mbox");        march_jw_i64(w, r->mbox);
    march_jw_key(w, "user_mbox");   march_jw_i64(w, r->user_mbox);
    march_jw_key(w, "held");        march_jw_i64(w, r->held);
    march_jw_key(w, "mbox_limit");  march_jw_i64(w, r->mbox_limit);
    march_jw_key(w, "mbox_policy"); march_jw_str(w, policy_name(r->mbox_policy));
    march_jw_key(w, "code_epoch");  march_jw_u64(w, r->code_epoch);
    march_jw_key(w, "cap_epoch");   march_jw_i64(w, r->cap_epoch);
    march_jw_key(w, "sched");
    if (r->sched >= 0) march_jw_i64(w, r->sched); else march_jw_null(w);
    march_jw_key(w, "pinned");      march_jw_bool(w, r->pinned);
    march_jw_key(w, "draining");    march_jw_bool(w, r->draining);
    march_jw_key(w, "parent");
    if (r->parent >= 0) march_jw_i64(w, r->parent); else march_jw_null(w);
    march_jw_key(w, "children");    march_jw_i64(w, r->num_children);
    march_jw_key(w, "spawned_by");
    if (r->spawned_by >= 0) march_jw_i64(w, r->spawned_by); else march_jw_null(w);
    march_jw_key(w, "slices");      march_jw_u64(w, r->slices);
    march_jw_key(w, "msgs_in");     march_jw_u64(w, r->msgs_in);
    march_jw_key(w, "msgs_out");    march_jw_u64(w, r->msgs_out);
    march_jw_key(w, "crashes");     march_jw_i64(w, r->crashes);
    march_jw_key(w, "child_crashes"); march_jw_i64(w, r->child_crashes);
    march_jw_key(w, "stack_bytes"); march_jw_i64(w, r->stack_bytes);
    /* How long ago it last ran (march_now_ms is monotonic, not wall time). */
    march_jw_key(w, "idle_ms");
    if (r->last_run_ms > 0) march_jw_i64(w, march_now_ms() - r->last_run_ms);
    else march_jw_null(w);
    march_jw_obj_end(w);
}

/* ── Argument parsing ─────────────────────────────────────────────────── */

/* Next whitespace-separated word of *p into out (NUL-terminated); 0 if none
 * or too long. */
static int next_word(const char **p, char *out, size_t cap) {
    const char *s = *p;
    while (*s == ' ' || *s == '\t') s++;
    if (!*s) { *p = s; return 0; }
    size_t n = 0;
    while (s[n] && s[n] != ' ' && s[n] != '\t') n++;
    if (n >= cap) return 0;
    memcpy(out, s, n);
    out[n] = '\0';
    *p = s + n;
    return 1;
}

/* A non-negative decimal integer, whole word. */
static int parse_i64(const char *s, int64_t *out) {
    if (!*s) return 0;
    int64_t v = 0;
    for (; *s; s++) {
        if (*s < '0' || *s > '9') return 0;
        if (v > (INT64_MAX - 9) / 10) return 0;
        v = v * 10 + (*s - '0');
    }
    *out = v;
    return 1;
}

static int only_spaces(const char *s) {
    while (*s == ' ' || *s == '\t') s++;
    return *s == '\0';
}

/* ── ACTORS ───────────────────────────────────────────────────────────── */

enum { SORT_MBOX, SORT_STATUS, SORT_EPOCH, SORT_PID };

static int cmp_pid(const march_obs_actor *a, const march_obs_actor *b) {
    return a->pid < b->pid ? -1 : a->pid > b->pid;
}
/* Waiting work: queued plus held by an Actor.call (an actor stuck in a call
 * with work piling up is the one an operator is looking for). */
static int64_t waiting(const march_obs_actor *r) { return r->mbox + r->held; }

static int cmp_mbox(const void *x, const void *y) {
    const march_obs_actor *a = x, *b = y;
    if (waiting(a) != waiting(b)) return waiting(a) > waiting(b) ? -1 : 1;   /* deepest first */
    return cmp_pid(a, b);
}
/* Running, runnable, then waiting: busiest first. */
static int status_rank(int s) {
    switch (s) {
    case PROC_RUNNING:  return 0;
    case PROC_RUNNABLE: return 1;
    case PROC_DEAD:     return 3;
    case -1:            return 4;
    default:            return 2;
    }
}
static int cmp_status(const void *x, const void *y) {
    const march_obs_actor *a = x, *b = y;
    int ra = status_rank(a->status), rb = status_rank(b->status);
    if (ra != rb) return ra < rb ? -1 : 1;
    return cmp_mbox(x, y);
}
/* Oldest code epoch first: the actors holding a drain back. */
static int cmp_epoch(const void *x, const void *y) {
    const march_obs_actor *a = x, *b = y;
    if (a->code_epoch != b->code_epoch) return a->code_epoch < b->code_epoch ? -1 : 1;
    return cmp_pid(a, b);
}
static int cmp_pid_q(const void *x, const void *y) { return cmp_pid(x, y); }

static const char *sort_names[] = { "mbox", "status", "epoch", "pid" };

static void write_actors(march_jw *w, march_obs_actor *rows, size_t n,
                         int sort, int64_t limit) {
    int (*cmp)(const void *, const void *) =
        sort == SORT_STATUS ? cmp_status : sort == SORT_EPOCH ? cmp_epoch
      : sort == SORT_PID ? cmp_pid_q : cmp_mbox;
    qsort(rows, n, sizeof *rows, cmp);
    size_t shown = (size_t)limit < n ? (size_t)limit : n;
    march_jw_obj_begin(w);
    march_jw_key(w, "total"); march_jw_u64(w, n);
    march_jw_key(w, "shown"); march_jw_u64(w, shown);
    march_jw_key(w, "sort");  march_jw_str(w, sort_names[sort]);
    march_jw_key(w, "actors");
    march_jw_arr_begin(w);
    for (size_t i = 0; i < shown; i++) write_row(w, &rows[i]);
    march_jw_arr_end(w);
    march_jw_obj_end(w);
}

static const char *verb_actors(march_jw *w, const char *args) {
    int sort = SORT_MBOX, have_sort = 0, have_limit = 0;
    int64_t limit = ACTORS_DEFAULT_N;
    char word[32];
    const char *p = args;
    for (int i = 0; i < 2 && next_word(&p, word, sizeof word); i++) {
        int64_t v;
        if (parse_i64(word, &v)) {
            if (v < 1 || v > ACTORS_MAX_N || have_limit++) return "bad_args";
            limit = v;
        } else {
            int found = 0;
            for (int s = 0; s < 4; s++)
                if (strcmp(word, sort_names[s]) == 0) { sort = s; found = 1; }
            if (!found || have_sort++) return "bad_args";
        }
    }
    if (!only_spaces(p)) return "bad_args";   /* a third word, or an over-long one */
    march_obs_actor *rows; size_t n;
    if (march_obs_actors(&rows, &n) != 0) return "out_of_memory";
    fill_crash_counts(rows, n);
    write_actors(w, rows, n, sort, limit);
    march_obs_actors_free(rows, n);
    return NULL;
}

/* ── ACTOR <pid> ──────────────────────────────────────────────────────── */

typedef struct { int slot; int64_t pid; } child_slot;

static int cmp_child_slot(const void *x, const void *y) {
    const child_slot *a = x, *b = y;
    if (a->slot != b->slot) return a->slot < b->slot ? -1 : 1;
    return a->pid < b->pid ? -1 : a->pid > b->pid;
}

static const char *verb_actor(march_jw *w, const char *args) {
    char word[32];
    const char *p = args;
    int64_t pid;
    if (!next_word(&p, word, sizeof word) || !parse_i64(word, &pid) || !only_spaces(p))
        return "bad_args";
    march_obs_actor_extra ex;
    march_obs_actor_extra_get(pid, &ex);
    if (!ex.known) return "not_found";
    march_obs_actor *rows = NULL; size_t n = 0;
    if (march_obs_actors(&rows, &n) != 0) return "out_of_memory";
    fill_crash_counts(rows, n);
    const march_obs_actor *self = NULL;
    for (size_t i = 0; i < n; i++) if (rows[i].pid == pid) { self = &rows[i]; break; }

    march_jw_obj_begin(w);
    march_jw_key(w, "pid");   march_jw_i64(w, pid);
    /* "alive" from the walk: the tombstone can say live while the walk, a
     * moment later, no longer finds it.  The row is what is reported. */
    march_jw_key(w, "alive"); march_jw_bool(w, self != NULL);
    march_jw_key(w, "cap_epoch"); march_jw_i64(w, self ? self->cap_epoch : ex.cap_epoch);
    march_jw_key(w, "actor");
    if (self) write_row(w, self); else march_jw_null(w);
    march_jw_key(w, "children");
    march_jw_arr_begin(w);
    if (self) {
        /* Children in supervise-block order: one pass, then sort by slot. */
        child_slot *kids = (child_slot *)malloc((n ? n : 1) * sizeof *kids);
        size_t k = 0;
        if (kids) {
            for (size_t i = 0; i < n; i++)
                if (rows[i].parent == pid)
                    kids[k++] = (child_slot){ rows[i].child_index, rows[i].pid };
            qsort(kids, k, sizeof *kids, cmp_child_slot);
            for (size_t i = 0; i < k; i++) march_jw_i64(w, kids[i].pid);
            free(kids);
        }
    }
    march_jw_arr_end(w);
    /* Unsupervised actors it spawned. */
    march_jw_key(w, "spawned");
    march_jw_arr_begin(w);
    if (self)
        for (size_t i = 0; i < n; i++)
            if (rows[i].parent < 0 && rows[i].spawned_by == pid) march_jw_i64(w, rows[i].pid);
    march_jw_arr_end(w);
    march_jw_key(w, "supervisor");
    if (self && ex.supervisor) {
        march_jw_obj_begin(w);
        march_jw_key(w, "strategy");     march_jw_str(w, strategy_name(ex.strategy));
        march_jw_key(w, "max_restarts"); march_jw_i64(w, ex.max_restarts);
        march_jw_key(w, "window_secs");  march_jw_i64(w, ex.window_secs);
        march_jw_key(w, "restarts_held"); march_jw_i64(w, ex.n_restarts);
        march_jw_key(w, "restart_ages_ms");
        march_jw_arr_begin(w);
        int k = ex.n_restarts < 16 ? ex.n_restarts : 16;
        for (int i = 0; i < k; i++) march_jw_i64(w, ex.restart_age_ms[i]);
        march_jw_arr_end(w);
        march_jw_obj_end(w);
    } else {
        march_jw_null(w);
    }
    /* Death KIND only: never the crash message (C7). */
    march_jw_key(w, "terminal");
    if (!self && ex.terminal_set) {
        march_jw_obj_begin(w);
        march_jw_key(w, "kind"); march_jw_str(w, death_kind(ex.terminal_reason));
        march_jw_obj_end(w);
    } else {
        march_jw_null(w);
    }
    march_jw_obj_end(w);
    march_obs_actors_free(rows, n);
    return NULL;
}

/* ── TREE ─────────────────────────────────────────────────────────────── */

typedef struct {
    march_obs_actor *rows;
    size_t           n;
    size_t           emitted;
    int              truncated;
} tree_ctx;

/* TREE orders by its parent (tparent: the supervisor, else the spawner),
 * then supervise-block slot, then pid. */
static int cmp_parent_slot(const void *x, const void *y) {
    const march_obs_actor *a = x, *b = y;
    if (a->tparent != b->tparent) return a->tparent < b->tparent ? -1 : 1;
    if (a->child_index != b->child_index) return a->child_index < b->child_index ? -1 : 1;
    return cmp_pid(a, b);
}

/* First row whose tparent is [pid] in rows sorted by cmp_parent_slot. */
static size_t first_child(const march_obs_actor *rows, size_t n, int64_t pid) {
    size_t lo = 0, hi = n;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (rows[mid].tparent < pid) lo = mid + 1; else hi = mid;
    }
    return lo;
}

static void tree_node(march_jw *w, tree_ctx *t, const march_obs_actor *r, int depth) {
    t->emitted++;
    march_jw_obj_begin(w);
    march_jw_key(w, "pid");    march_jw_i64(w, r->pid);
    march_jw_key(w, "type");   write_type(w, r);
    march_jw_key(w, "names");  write_names(w, r);
    march_jw_key(w, "status"); march_jw_str(w, status_name(r->status));
    march_jw_key(w, "mbox");   march_jw_i64(w, waiting(r));
    /* How it hangs under its parent: a supervise-block child, or an actor
     * its parent spawned (and does not supervise).  null for a root. */
    march_jw_key(w, "link");
    if (depth == 0) march_jw_null(w);
    else march_jw_str(w, r->parent >= 0 ? "supervised" : "spawned");
    march_jw_key(w, "children");
    march_jw_arr_begin(w);
    for (size_t i = first_child(t->rows, t->n, r->pid);
         i < t->n && t->rows[i].tparent == r->pid; i++) {
        if (depth + 1 >= TREE_MAX_DEPTH || t->emitted >= TREE_MAX_NODES) {
            t->truncated = 1;
            break;
        }
        tree_node(w, t, &t->rows[i], depth + 1);
    }
    march_jw_arr_end(w);
    march_jw_obj_end(w);
}

/* Index of [pid] in the sorted pids[0..n), or -1. */
static ptrdiff_t pid_index(const int64_t *pids, size_t n, int64_t pid) {
    if (pid < 0) return -1;
    size_t lo = 0, hi = n;
    while (lo < hi) { size_t mid = (lo + hi) / 2; if (pids[mid] < pid) lo = mid + 1; else hi = mid; }
    return lo < n && pids[lo] == pid ? (ptrdiff_t)lo : -1;
}

static void write_tree(march_jw *w, march_obs_actor *rows, size_t n) {
    tree_ctx t = { rows, n, 0, 0 };
    /* Membership by binary search over the live pids: memory follows the
     * number of actors, not the largest pid (pids are never reused, so on a
     * long-lived node an array indexed by pid grows without bound). */
    int64_t *pids = (int64_t *)malloc((n ? n : 1) * sizeof *pids);
    unsigned char *has_kids = (unsigned char *)calloc(n ? n : 1, 1);
    if (!pids || !has_kids) {
        free(pids); free(has_kids);
        march_jw_null(w);   /* out of memory: no tree rather than a wrong one */
        return;
    }
    for (size_t i = 0; i < n; i++) pids[i] = rows[i].pid;
    qsort(pids, n, sizeof *pids, cmp_i64);
    #define PRESENT(p) (pid_index(pids, n, (p)) >= 0)
    #define HAS_KIDS(p) (pid_index(pids, n, (p)) >= 0 && has_kids[pid_index(pids, n, (p))])
    /* The tree parent: the supervisor (even when it is not in this snapshot:
     * then the child is an orphan root), else the spawner when it is live,
     * else none. */
    for (size_t i = 0; i < n; i++) {
        march_obs_actor *r = &rows[i];
        r->tparent = r->parent >= 0 ? r->parent
                   : PRESENT(r->spawned_by) ? r->spawned_by : -1;
        ptrdiff_t k = pid_index(pids, n, r->tparent);
        if (k >= 0) has_kids[k] = 1;
    }
    qsort(rows, n, sizeof *rows, cmp_parent_slot);

    march_jw_obj_begin(w);
    march_jw_key(w, "total"); march_jw_u64(w, n);
    /* Roots: actors with no tree parent that have tree children, and
     * children whose supervisor is not in this snapshot (orphans). */
    march_jw_key(w, "roots");
    march_jw_arr_begin(w);
    for (size_t i = 0; i < n; i++) {
        const march_obs_actor *r = &rows[i];
        int root = (r->tparent < 0 && HAS_KIDS(r->pid))
                || (r->tparent >= 0 && !PRESENT(r->tparent));
        if (!root) continue;
        if (t.emitted >= TREE_MAX_NODES) { t.truncated = 1; break; }
        tree_node(w, &t, r, 0);
    }
    march_jw_arr_end(w);
    /* The synthetic root: actors with no tree parent and no tree children
     * (spawned by main, a task, or an actor that has since died). */
    march_jw_key(w, "unsupervised");
    march_jw_arr_begin(w);
    for (size_t i = 0; i < n; i++) {
        const march_obs_actor *r = &rows[i];
        if (r->tparent >= 0 || HAS_KIDS(r->pid)) continue;
        if (t.emitted >= TREE_MAX_NODES) { t.truncated = 1; break; }
        t.emitted++;
        march_jw_i64(w, r->pid);
    }
    march_jw_arr_end(w);
    march_jw_key(w, "truncated"); march_jw_bool(w, t.truncated);
    march_jw_obj_end(w);
    #undef PRESENT
    #undef HAS_KIDS
    free(pids);
    free(has_kids);
}

static const char *verb_tree(march_jw *w, const char *args) {
    if (!only_spaces(args)) return "bad_args";
    march_obs_actor *rows; size_t n;
    if (march_obs_actors(&rows, &n) != 0) return "out_of_memory";
    write_tree(w, rows, n);
    march_obs_actors_free(rows, n);
    return NULL;
}

/* ── NAMES ────────────────────────────────────────────────────────────── */

typedef struct { const char *name; int64_t pid; } name_pid;

static int cmp_name(const void *x, const void *y) {
    return strcmp(((const name_pid *)x)->name, ((const name_pid *)y)->name);
}

static int write_names_section(march_jw *w, const march_obs_actor *rows, size_t n) {
    size_t total = 0;
    for (size_t i = 0; i < n; i++) total += (size_t)rows[i].n_names;
    name_pid *v = (name_pid *)malloc((total ? total : 1) * sizeof *v);
    if (!v) return -1;
    size_t k = 0;
    for (size_t i = 0; i < n; i++)
        for (int j = 0; j < rows[i].n_names; j++)
            v[k++] = (name_pid){ rows[i].names[j], rows[i].pid };
    qsort(v, k, sizeof *v, cmp_name);
    march_jw_obj_begin(w);
    march_jw_key(w, "names");
    march_jw_arr_begin(w);
    for (size_t i = 0; i < k; i++) {
        march_jw_obj_begin(w);
        march_jw_key(w, "name"); march_jw_str(w, v[i].name);
        march_jw_key(w, "pid");  march_jw_i64(w, v[i].pid);
        march_jw_obj_end(w);
    }
    march_jw_arr_end(w);
    march_jw_obj_end(w);
    free(v);
    return 0;
}

static const char *verb_names(march_jw *w, const char *args) {
    if (!only_spaces(args)) return "bad_args";
    march_obs_actor *rows; size_t n;
    if (march_obs_actors(&rows, &n) != 0) return "out_of_memory";
    int rc = write_names_section(w, rows, n);
    march_obs_actors_free(rows, n);
    return rc ? "out_of_memory" : NULL;
}

/* ── SCHED ────────────────────────────────────────────────────────────── */

/* 1 while a verb runs for an in-process caller (observe_query, on a green
 * thread): a windowed SCHED or TOP would put that scheduler's OS thread to
 * sleep, so they are refused there (Recon samples twice and sleeps the green
 * thread instead).  No verb switches green threads, so the flag cannot leak. */
static _Thread_local int tl_in_process;

int march_observe_in_process(void) { return tl_in_process; }

#define SCHED_WINDOW_DEFAULT_MS 200
#define SCHED_WINDOW_MAX_MS     5000

static double clamp01(double x) { return x < 0 ? 0 : x > 1 ? 1 : x; }

/* [window_ms] > 0: sample every scheduler's idle time, sleep, sample again,
 * and report utilisation over the window (the sleep is on this observe
 * thread, outside any critical section).  0: lifetime figures only (what
 * SNAPSHOT uses, so it never sleeps). */
static void write_sched(march_jw *w, int64_t window_ms) {
    int ns = march_sched_num_schedulers();
    if (ns > 256) ns = 256;
    uint64_t idle0[256], t0 = march_mono_ns();
    for (int i = 0; i < ns; i++) idle0[i] = march_sched_idle_ns(i);
    if (window_ms > 0) {
        struct timespec ts = { (time_t)(window_ms / 1000), (long)(window_ms % 1000) * 1000000L };
        while (nanosleep(&ts, &ts) != 0) {}
    }
    uint64_t t1 = march_mono_ns();
    double busy_sum = 0, life_sum = 0;
    int life_n = 0, busy_n = 0;   /* schedulers whose loop has started */
    march_jw_obj_begin(w);
    march_jw_key(w, "schedulers"); march_jw_i64(w, ns);
    march_jw_key(w, "window_ms");
    if (window_ms > 0) march_jw_i64(w, window_ms); else march_jw_null(w);
    march_jw_key(w, "threads");
    march_jw_arr_begin(w);
    /* dispatches/idle_polls are plain fields owned by their scheduler
     * thread: a racy read, as before. */
    for (int i = 0; i < ns; i++) {
        uint64_t idle1 = march_sched_idle_ns(i), started = march_sched_started_ns(i);
        march_jw_obj_begin(w);
        march_jw_key(w, "id");         march_jw_i64(w, i);
        march_jw_key(w, "started");    march_jw_bool(w, march_sched_thread_stat(i, MARCH_THREAD_STAT_STARTED) > 0);
        march_jw_key(w, "entered");    march_jw_bool(w, march_sched_thread_stat(i, MARCH_THREAD_STAT_ENTERED) > 0);
        march_jw_key(w, "dispatches"); march_jw_i64(w, march_sched_thread_stat(i, MARCH_THREAD_STAT_DISPATCHES));
        march_jw_key(w, "idle_polls"); march_jw_i64(w, march_sched_thread_stat(i, MARCH_THREAD_STAT_IDLE_POLLS));
        march_jw_key(w, "idle_ms");    march_jw_u64(w, idle1 / 1000000);
        march_jw_key(w, "utilisation");
        if (window_ms > 0 && t1 > t0 && started > 0) {
            double u = clamp01(1.0 - (double)(idle1 - idle0[i]) / (double)(t1 - t0));
            busy_sum += u; busy_n++;
            march_jw_f64(w, u);
        } else {
            march_jw_null(w);
        }
        march_jw_key(w, "lifetime_utilisation");
        if (started > 0 && t1 > started) {
            double u = clamp01(1.0 - (double)idle1 / (double)(t1 - started));
            life_sum += u; life_n++;
            march_jw_f64(w, u);
        } else {
            march_jw_null(w);
        }
        march_jw_obj_end(w);
    }
    march_jw_arr_end(w);
    march_jw_key(w, "utilisation");
    if (window_ms > 0 && busy_n > 0) march_jw_f64(w, busy_sum / busy_n); else march_jw_null(w);
    march_jw_key(w, "lifetime_utilisation");
    if (life_n > 0) march_jw_f64(w, life_sum / life_n); else march_jw_null(w);
    march_jw_key(w, "live_procs");         march_jw_i64(w, march_sched_stat(0));
    march_jw_key(w, "procs_spawned");      march_jw_i64(w, march_sched_stat(1));
    march_jw_key(w, "runq");               march_jw_i64(w, march_sched_stat(2));
    march_jw_key(w, "stack_failures");     march_jw_i64(w, march_sched_stat(MARCH_STAT_STACK_FAIL));
    march_jw_key(w, "msgs_dropped");       march_jw_i64(w, march_sched_stat(MARCH_STAT_MSGS_DROPPED));
    march_jw_key(w, "stacks_recycled");    march_jw_i64(w, march_sched_stat(MARCH_STAT_STACKS_RECYCLED));
    march_jw_key(w, "timers");             march_jw_i64(w, march_sched_stat(6));
    march_jw_key(w, "ctx_released");       march_jw_i64(w, march_sched_stat(MARCH_STAT_CTX_RELEASED));
    march_jw_key(w, "procs_freed");        march_jw_i64(w, march_sched_stat(MARCH_STAT_PROCS_FREED));
    march_jw_key(w, "procs_awaiting_free"); march_jw_i64(w, march_sched_stat(9));
    march_jw_key(w, "metas_freed");        march_jw_i64(w, march_sched_stat(MARCH_STAT_METAS_FREED));
    march_jw_key(w, "metas_awaiting_free"); march_jw_i64(w, march_sched_stat(11));
    march_jw_obj_end(w);
}

static const char *verb_sched(march_jw *w, const char *args) {
    int64_t window = tl_in_process ? 0 : SCHED_WINDOW_DEFAULT_MS;
    char word[32];
    const char *p = args;
    if (next_word(&p, word, sizeof word)) {
        if (!parse_i64(word, &window) || window > SCHED_WINDOW_MAX_MS) return "bad_args";
        if (window > 0 && tl_in_process) return "windowed_in_process";
    }
    if (!only_spaces(p)) return "bad_args";
    write_sched(w, window);
    return NULL;
}

/* ── MEM ──────────────────────────────────────────────────────────────── */

/* Resident set size now, in bytes; -1 if the platform will not say. */
static int64_t rss_now_bytes(void) {
#if defined(__APPLE__)
    mach_task_basic_info_data_t info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO,
                  (task_info_t)&info, &count) != KERN_SUCCESS)
        return -1;
    return (int64_t)info.resident_size;
#elif defined(__linux__)
    FILE *f = fopen("/proc/self/statm", "r");
    if (!f) return -1;
    long long size = 0, resident = 0;
    int ok = fscanf(f, "%lld %lld", &size, &resident) == 2;
    fclose(f);
    return ok ? (int64_t)resident * (int64_t)sysconf(_SC_PAGESIZE) : -1;
#else
    return -1;
#endif
}

static void write_mem(march_jw *w, const march_obs_actor *rows, size_t n) {
    int64_t queued = 0;
    for (size_t i = 0; i < n; i++) queued += waiting(&rows[i]);
    int64_t rss = rss_now_bytes();
    march_jw_obj_begin(w);
    march_jw_key(w, "rss_bytes");
    if (rss >= 0) march_jw_i64(w, rss); else march_jw_null(w);
    march_jw_key(w, "peak_rss_bytes");   march_jw_i64(w, march_peak_rss_bytes());
    /* The unconditional live-object gauge (C13): heap cells allocated and
     * not yet freed. */
    march_jw_key(w, "live_objects");     march_jw_i64(w, march_live_allocs());
    march_jw_key(w, "stacks_recycled");  march_jw_i64(w, march_sched_stat(MARCH_STAT_STACKS_RECYCLED));
    march_jw_key(w, "queued_messages");  march_jw_i64(w, queued);
    march_jw_key(w, "actors");           march_jw_u64(w, n);
    march_jw_obj_end(w);
}

static const char *verb_mem(march_jw *w, const char *args) {
    if (!only_spaces(args)) return "bad_args";
    march_obs_actor *rows; size_t n;
    if (march_obs_actors(&rows, &n) != 0) return "out_of_memory";
    write_mem(w, rows, n);
    march_obs_actors_free(rows, n);
    return NULL;
}

/* ── EPOCHS ───────────────────────────────────────────────────────────── */

/* The same accessors the reload server's VERSIONS_DETAIL and PINS verbs
 * format as text (march_reload.c); those verbs are untouched. */
static void write_epochs(march_jw *w) {
    uint32_t cur = march_epoch_current();
    march_jw_obj_begin(w);
    march_jw_key(w, "current"); march_jw_u64(w, cur);
    march_jw_key(w, "pins");
    march_jw_arr_begin(w);
    uint32_t eps[MARCH_EPOCH_PIN_SLOTS]; int64_t cnt[MARCH_EPOCH_PIN_SLOTS];
    int k = march_epoch_pin_table(eps, cnt, MARCH_EPOCH_PIN_SLOTS);
    for (int i = 0; i < k; i++) {
        march_jw_obj_begin(w);
        march_jw_key(w, "epoch");    march_jw_u64(w, eps[i]);
        /* The current epoch's count includes its one role pin (as PINS). */
        march_jw_key(w, "pins");     march_jw_i64(w, eps[i] == cur ? cnt[i] - 1 : cnt[i]);
        march_jw_key(w, "current");  march_jw_bool(w, eps[i] == cur);
        march_jw_key(w, "draining"); march_jw_bool(w, march_hcr_epoch_draining(eps[i]));
        march_jw_obj_end(w);
    }
    march_jw_arr_end(w);
    march_jw_key(w, "slots");
    march_jw_arr_begin(w);
    /* Every slot, base and registered at runtime (1-based; slot 0 = sentinel;
     * an id reserved but not yet named has no row). */
    uint32_t n_ids = march_dispatch_count();
    for (uint32_t i = 1; i < n_ids; i++) {
        const char *name = march_dispatch_id_to_name(i);
        if (!name) continue;
        uint32_t v = march_dispatch_current(i);
        const char *h = march_dispatch_impl_hash(i, v);
        const char *sig = march_dispatch_signer_hex(i);
        march_jw_obj_begin(w);
        march_jw_key(w, "id");    march_jw_u64(w, i);
        march_jw_key(w, "name");  march_jw_str(w, name);
        march_jw_key(w, "impl_hash");
        if (h && h[0]) march_jw_str(w, h); else march_jw_null(w);
        march_jw_key(w, "epoch"); march_jw_u64(w, march_dispatch_display_epoch(i, v));
        march_jw_key(w, "activated_at_ms"); march_jw_i64(w, march_dispatch_activated_at(i));
        march_jw_key(w, "signer");
        if (sig && sig[0]) march_jw_str(w, sig); else march_jw_null(w);
        march_jw_obj_end(w);
    }
    march_jw_arr_end(w);
    march_hcr_counters c; march_hcr_counters_get(&c);
    march_jw_key(w, "counters");
    march_jw_obj_begin(w);
    march_jw_key(w, "deferred");     march_jw_i64(w, c.deferred);
    march_jw_key(w, "converted");    march_jw_i64(w, c.converted);
    march_jw_key(w, "dropped");      march_jw_i64(w, c.dropped);
    march_jw_key(w, "killed");       march_jw_i64(w, c.killed);
    march_jw_key(w, "stopped");      march_jw_i64(w, c.stopped);
    march_jw_key(w, "advances");     march_jw_i64(w, c.advances);
    march_jw_key(w, "early");        march_jw_i64(w, c.early);
    march_jw_key(w, "forced");       march_jw_i64(w, c.forced);
    march_jw_key(w, "markers_live"); march_jw_i64(w, march_hcr_markers_live());
    march_jw_key(w, "markers_lost"); march_jw_i64(w, c.markers_lost);
    march_jw_obj_end(w);
    march_jw_obj_end(w);
}

static const char *verb_epochs(march_jw *w, const char *args) {
    if (!only_spaces(args)) return "bad_args";
    write_epochs(w);
    return NULL;
}

/* ── WHICH <name> ─────────────────────────────────────────────────────── */

/* Which version of a function this node is running (R10): the registered
 * reload slot's identity.  A name that is not a slot (an unreloadable
 * function, a typo, a build without --hot-reload) is not_found. */
static const char *verb_which(march_jw *w, const char *args) {
    char name[MARCH_OBSERVE_FN_NAME_MAX];
    const char *p = args;
    if (!next_word(&p, name, sizeof name) || !only_spaces(p)) return "bad_args";
    if (!march_observe_fn_name_ok(name)) return "bad_args";
    uint32_t id;
    if (!march_dispatch_name_to_id(name, &id)) return "not_found";
    uint32_t v = march_dispatch_current(id);
    const char *h = march_dispatch_impl_hash(id, v);
    const char *base = march_dispatch_baseline_hash(id);
    long long at = march_dispatch_activated_at(id);
    march_jw_obj_begin(w);
    march_jw_key(w, "name");  march_jw_str(w, name);
    march_jw_key(w, "id");    march_jw_u64(w, id);
    march_jw_key(w, "impl_hash");
    if (h && h[0]) march_jw_str(w, h); else march_jw_null(w);
    march_jw_key(w, "baseline_hash");
    if (base && base[0]) march_jw_str(w, base); else march_jw_null(w);
    march_jw_key(w, "patched");
    /* A slot registered at runtime has no baseline: it is all patch. */
    march_jw_bool(w, h && h[0] && (id >= march_dispatch_base_count()
                                   || (base && base[0] && strcmp(h, base) != 0)));
    march_jw_key(w, "epoch"); march_jw_u64(w, march_dispatch_display_epoch(id, v));
    march_jw_key(w, "activated_at_ms"); march_jw_i64(w, at);
    march_jw_obj_end(w);
    return NULL;
}

/* ── SNAPSHOT [sections] ──────────────────────────────────────────────── */

enum { SEC_ACTORS = 1, SEC_TREE = 2, SEC_NAMES = 4, SEC_SCHED = 8,
       SEC_MEM = 16, SEC_EPOCHS = 32, SEC_CRASHES = 64, SEC_ALL = 127 };
static const struct { const char *name; int bit; } sections[] = {
    { "actors", SEC_ACTORS }, { "tree", SEC_TREE }, { "names", SEC_NAMES },
    { "sched", SEC_SCHED }, { "mem", SEC_MEM }, { "epochs", SEC_EPOCHS },
    { "crashes", SEC_CRASHES },
};
#define N_SECTIONS (sizeof sections / sizeof sections[0])

/* Sections as words or a comma list: "actors,mem" or "actors mem". */
static int parse_sections(const char *args, int *mask) {
    *mask = 0;
    const char *p = args;
    while (*p) {
        while (*p == ' ' || *p == '\t' || *p == ',') p++;
        if (!*p) break;
        size_t n = 0;
        while (p[n] && p[n] != ' ' && p[n] != '\t' && p[n] != ',') n++;
        int found = 0;
        for (size_t i = 0; i < N_SECTIONS; i++)
            if (strlen(sections[i].name) == n && strncmp(p, sections[i].name, n) == 0) {
                *mask |= sections[i].bit;
                found = 1;
            }
        if (!found) return -1;
        p += n;
    }
    if (*mask == 0) *mask = SEC_ALL;
    return 0;
}

static const char *verb_snapshot(march_jw *w, const char *args) {
    int mask;
    if (parse_sections(args, &mask) != 0) return "bad_args";
    march_obs_actor *rows = NULL; size_t n = 0;
    int need_rows = mask & (SEC_ACTORS | SEC_TREE | SEC_NAMES | SEC_MEM);
    /* ONE walk for every actor section, so they agree with each other. */
    if (need_rows && march_obs_actors(&rows, &n) != 0) return "out_of_memory";
    if (need_rows) fill_crash_counts(rows, n);
    march_jw_obj_begin(w);
    if (mask & SEC_NAMES) {   /* before the sorts below reorder rows (harmless) */
        march_jw_key(w, "names");
        if (write_names_section(w, rows, n) != 0) march_jw_null(w);
    }
    if (mask & SEC_MEM)    { march_jw_key(w, "mem");    write_mem(w, rows, n); }
    if (mask & SEC_ACTORS) {
        march_jw_key(w, "actors");
        write_actors(w, rows, n, SORT_MBOX, ACTORS_DEFAULT_N);
    }
    if (mask & SEC_TREE)   { march_jw_key(w, "tree");   write_tree(w, rows, n); }
    if (mask & SEC_SCHED)  { march_jw_key(w, "sched");  write_sched(w, 0); }
    if (mask & SEC_EPOCHS) { march_jw_key(w, "epochs"); write_epochs(w); }
    if (mask & SEC_CRASHES) {
        march_jw_key(w, "crashes");
        if (verb_crashes(w, "") != NULL) march_jw_null(w);
    }
    march_jw_obj_end(w);
    march_obs_actors_free(rows, n);
    return NULL;
}

/* ── Crash ring: CRASHES, and per-row crash counts ───────────────────── */

static const char *crash_kind_name(int k) {
    switch (k) {
    case MARCH_CRASH_KIND_DRAINING: return "draining";
    case MARCH_CRASH_KIND_PANIC:    return "panic";
    default:                        return "crash";
    }
}

static int cmp_i64(const void *x, const void *y) {
    int64_t a = *(const int64_t *)x, b = *(const int64_t *)y;
    return a < b ? -1 : a > b;
}

#define CRASH_COUNT_WINDOW_MS (3600 * 1000)

/* How many of the sorted pids[0..k) equal [pid]. */
static int count_pid(const int64_t *pids, int k, int64_t pid) {
    size_t lo = 0, hi = (size_t)k;   /* first pids[j] >= pid */
    while (lo < hi) { size_t mid = (lo + hi) / 2; if (pids[mid] < pid) lo = mid + 1; else hi = mid; }
    int c = 0;
    while (lo < (size_t)k && pids[lo] == pid) { c++; lo++; }
    return c;
}

/* rows[i].crashes / child_crashes: ring entries in the last hour whose pid,
 * or whose supervisor, is that row's pid. */
static void fill_crash_counts(march_obs_actor *rows, size_t n) {
    static march_obs_crash ring[MARCH_CRASH_RING];   /* only touched under g_ring_mu */
    static pthread_mutex_t g_ring_mu = PTHREAD_MUTEX_INITIALIZER;
    int64_t pids[MARCH_CRASH_RING], sups[MARCH_CRASH_RING];
    int k = 0, ks = 0;
    pthread_mutex_lock(&g_ring_mu);
    int m = march_obs_crashes(ring, MARCH_CRASH_RING, NULL);
    int64_t since = march_unix_time_ms() - CRASH_COUNT_WINDOW_MS;
    for (int i = 0; i < m; i++) {
        if (ring[i].at_ms < since) continue;
        if (ring[i].pid >= 0) pids[k++] = ring[i].pid;
        if (ring[i].supervisor >= 0) sups[ks++] = ring[i].supervisor;
    }
    pthread_mutex_unlock(&g_ring_mu);
    qsort(pids, (size_t)k, sizeof pids[0], cmp_i64);
    qsort(sups, (size_t)ks, sizeof sups[0], cmp_i64);
    for (size_t i = 0; i < n; i++) {
        rows[i].crashes = k ? count_pid(pids, k, rows[i].pid) : 0;
        rows[i].child_crashes = ks ? count_pid(sups, ks, rows[i].pid) : 0;
    }
}

#define CRASHES_DEFAULT_N 20

static const char *verb_crashes(march_jw *w, const char *args) {
    int64_t want = CRASHES_DEFAULT_N;
    char word[32];
    const char *p = args;
    if (next_word(&p, word, sizeof word)
            && (!parse_i64(word, &want) || want < 1 || want > MARCH_CRASH_RING))
        return "bad_args";
    if (!only_spaces(p)) return "bad_args";
    march_obs_crash *ring = (march_obs_crash *)malloc(sizeof *ring * (size_t)want);
    if (!ring) return "out_of_memory";
    uint64_t total = 0;
    int m = march_obs_crashes(ring, (int)want, &total);
    march_jw_obj_begin(w);
    march_jw_key(w, "total"); march_jw_u64(w, total);
    march_jw_key(w, "crashes");
    march_jw_arr_begin(w);
    for (int i = 0; i < m; i++) {
        const march_obs_crash *c = &ring[i];
        march_jw_obj_begin(w);
        march_jw_key(w, "seq");  march_jw_u64(w, c->seq);
        march_jw_key(w, "kind"); march_jw_str(w, crash_kind_name(c->kind));
        march_jw_key(w, "pid");
        if (c->pid >= 0) march_jw_i64(w, c->pid); else march_jw_null(w);
        march_jw_key(w, "type");
        if (c->type[0]) march_jw_str(w, c->type); else march_jw_null(w);
        march_jw_key(w, "code_epoch"); march_jw_u64(w, c->code_epoch);
        march_jw_key(w, "supervisor");
        if (c->supervisor >= 0) march_jw_i64(w, c->supervisor); else march_jw_null(w);
        march_jw_key(w, "restart"); march_jw_i64(w, c->restart);
        march_jw_key(w, "at_ms");   march_jw_i64(w, c->at_ms);
        /* No message: observe tier (C7).  The debug tier (R4) shows it. */
        march_jw_obj_end(w);
    }
    march_jw_arr_end(w);
    march_jw_obj_end(w);
    free(ring);
    return NULL;
}

/* ── TOP <attr> <n> [window_ms] ───────────────────────────────────────── */

enum { TOP_MBOX, TOP_CRASHES, TOP_STACK, TOP_SLICES, TOP_MSGS_IN, TOP_MSGS_OUT };
static const char *top_attrs[] = { "mbox", "crashes", "stack", "slices", "msgs_in", "msgs_out" };
#define N_TOP_ATTRS 6
#define TOP_WINDOW_DEFAULT_MS 1000
#define TOP_WINDOW_MAX_MS     5000

typedef struct { int64_t value; int64_t pid; size_t row; } top_entry;

/* Highest value first; equal values by ascending pid, so a ranking is the
 * same on every walk (the actor table's bucket order is not). */
static int cmp_pid_entry(const void *x, const void *y) {
    const top_entry *a = x, *b = y;
    return a->pid < b->pid ? -1 : a->pid > b->pid;
}

static int cmp_top(const void *x, const void *y) {
    const top_entry *a = x, *b = y;
    if (a->value != b->value) return a->value > b->value ? -1 : 1;
    return a->pid < b->pid ? -1 : a->pid > b->pid;
}

static uint64_t counter_of(const march_obs_actor *r, int attr) {
    return attr == TOP_SLICES ? r->slices : attr == TOP_MSGS_IN ? r->msgs_in : r->msgs_out;
}

static int windowed_enter(void);
static void windowed_exit(void);
static const char *top_body(march_jw *w, int attr, int64_t want, int windowed, int64_t window);

static const char *verb_top(march_jw *w, const char *args) {
    char word[32];
    const char *p = args;
    int attr = -1;
    int64_t want, window = TOP_WINDOW_DEFAULT_MS;
    if (!next_word(&p, word, sizeof word)) return "bad_args";
    for (int i = 0; i < N_TOP_ATTRS; i++) if (strcmp(word, top_attrs[i]) == 0) attr = i;
    if (attr < 0) return "bad_args";
    if (!next_word(&p, word, sizeof word) || !parse_i64(word, &want)
            || want < 1 || want > ACTORS_MAX_N) return "bad_args";
    int windowed = attr >= TOP_SLICES;   /* slices, msgs_in, msgs_out */
    if (next_word(&p, word, sizeof word)) {
        if (!windowed || !parse_i64(word, &window) || window > TOP_WINDOW_MAX_MS)
            return "bad_args";
        /* An explicit 0: the cumulative counter, no window (what Recon's
         * proc_count asks for in-process, where a window is refused). */
        if (window == 0) windowed = 0;
    }
    if (!only_spaces(p)) return "bad_args";

    /* A windowed TOP holds its connection thread for the window; at most two
     * at once, so they cannot take every connection (eight) from the other
     * verbs. */
    if (windowed && tl_in_process) return "windowed_in_process";
    if (windowed && !windowed_enter()) return "busy";
    const char *rc = top_body(w, attr, want, windowed, window);
    if (windowed) windowed_exit();
    return rc;
}

static _Atomic int g_windowed_now;
#define MAX_WINDOWED 2

static int windowed_enter(void) {
    if (atomic_fetch_add(&g_windowed_now, 1) >= MAX_WINDOWED) {
        atomic_fetch_sub(&g_windowed_now, 1);
        return 0;
    }
    return 1;
}

static void windowed_exit(void) { atomic_fetch_sub(&g_windowed_now, 1); }

static const char *top_body(march_jw *w, int attr, int64_t want, int windowed, int64_t window) {
    march_obs_actor *before = NULL; size_t nb = 0;
    if (windowed) {
        if (march_obs_actors(&before, &nb) != 0) return "out_of_memory";
        qsort(before, nb, sizeof *before, cmp_pid_q);
        struct timespec ts = { (time_t)(window / 1000), (long)(window % 1000) * 1000000L };
        while (nanosleep(&ts, &ts) != 0) {}
    }
    march_obs_actor *rows; size_t n;
    if (march_obs_actors(&rows, &n) != 0) { march_obs_actors_free(before, nb); return "out_of_memory"; }
    fill_crash_counts(rows, n);   /* the crash columns of every row, not only the crashes ranking */
    top_entry *e = (top_entry *)malloc((n ? n : 1) * sizeof *e);
    if (!e) { march_obs_actors_free(before, nb); march_obs_actors_free(rows, n); return "out_of_memory"; }
    size_t k = 0;
    for (size_t i = 0; i < n; i++) {
        int64_t v;
        if (attr == TOP_MBOX) v = waiting(&rows[i]);
        /* A crash-looping slot's crashes land on its supervisor's row (each
         * restart is a new pid), so rank by both. */
        else if (attr == TOP_CRASHES) v = rows[i].crashes + rows[i].child_crashes;
        else if (attr == TOP_STACK) v = rows[i].stack_bytes;
        else {
            /* Delta over the window; an actor born during it counts from 0. */
            uint64_t prev = 0;
            size_t lo = 0, hi = nb;
            while (lo < hi) { size_t mid = (lo + hi) / 2; if (before[mid].pid < rows[i].pid) lo = mid + 1; else hi = mid; }
            if (lo < nb && before[lo].pid == rows[i].pid) prev = counter_of(&before[lo], attr);
            uint64_t now = counter_of(&rows[i], attr);
            v = now >= prev ? (int64_t)(now - prev) : 0;
        }
        e[k++] = (top_entry){ v, rows[i].pid, i };
    }
    qsort(e, k, sizeof *e, cmp_top);
    size_t shown = (size_t)want < k ? (size_t)want : k;
    march_jw_obj_begin(w);
    march_jw_key(w, "attr"); march_jw_str(w, top_attrs[attr]);
    march_jw_key(w, "window_ms");
    if (windowed) march_jw_i64(w, window); else march_jw_null(w);
    march_jw_key(w, "total"); march_jw_u64(w, n);
    march_jw_key(w, "top");
    march_jw_arr_begin(w);
    /* Supervision context for the rows shown: the supervisor's type name
     * needs its row, found by pid in an index built once. */
    top_entry *by_pid = NULL;
    for (size_t i = 0; i < shown && !by_pid; i++)
        if (rows[e[i].row].parent >= 0) {
            by_pid = (top_entry *)malloc((n ? n : 1) * sizeof *by_pid);
            if (by_pid) {
                for (size_t j = 0; j < n; j++) by_pid[j] = (top_entry){ 0, rows[j].pid, j };
                qsort(by_pid, n, sizeof *by_pid, cmp_pid_entry);
            }
        }
    for (size_t i = 0; i < shown; i++) {
        const march_obs_actor *r = &rows[e[i].row];
        march_jw_obj_begin(w);
        march_jw_key(w, "pid");    march_jw_i64(w, r->pid);
        march_jw_key(w, "value");  march_jw_i64(w, e[i].value);
        march_jw_key(w, "type");   write_type(w, r);
        march_jw_key(w, "names");  write_names(w, r);
        march_jw_key(w, "status"); march_jw_str(w, status_name(r->status));
        march_jw_key(w, "mbox");   march_jw_i64(w, waiting(r));
        march_jw_key(w, "stack_bytes"); march_jw_i64(w, r->stack_bytes);
        march_jw_key(w, "crashes");     march_jw_i64(w, r->crashes);
        march_jw_key(w, "child_crashes"); march_jw_i64(w, r->child_crashes);
        march_jw_key(w, "children");    march_jw_i64(w, r->num_children);
        /* How it is supervised: "supervised" (a supervise block restarts it),
         * "spawned" (unsupervised, but another actor spawned it), "none". */
        march_jw_key(w, "link");
        march_jw_str(w, r->parent >= 0 ? "supervised" : r->spawned_by >= 0 ? "spawned" : "none");
        march_jw_key(w, "parent");
        if (r->parent >= 0) march_jw_i64(w, r->parent); else march_jw_null(w);
        march_jw_key(w, "parent_type");
        {
            const march_obs_actor *pr = NULL;
            if (r->parent >= 0 && by_pid) {
                size_t lo = 0, hi = n;
                while (lo < hi) { size_t mid = (lo + hi) / 2; if (by_pid[mid].pid < r->parent) lo = mid + 1; else hi = mid; }
                if (lo < n && by_pid[lo].pid == r->parent) pr = &rows[by_pid[lo].row];
            }
            if (pr) write_type(w, pr); else march_jw_null(w);
        }
        march_jw_key(w, "spawned_by");
        if (r->spawned_by >= 0) march_jw_i64(w, r->spawned_by); else march_jw_null(w);
        /* A supervisor's configuration, as ACTOR <pid> reports it. */
        march_jw_key(w, "supervisor");
        {
            march_obs_actor_extra ex;
            if (r->num_children > 0) march_obs_actor_extra_get(r->pid, &ex); else ex.supervisor = 0;
            if (ex.supervisor) {
                march_jw_obj_begin(w);
                march_jw_key(w, "strategy");      march_jw_str(w, strategy_name(ex.strategy));
                march_jw_key(w, "max_restarts");  march_jw_i64(w, ex.max_restarts);
                march_jw_key(w, "window_secs");   march_jw_i64(w, ex.window_secs);
                march_jw_key(w, "restarts_held"); march_jw_i64(w, ex.n_restarts);
                march_jw_obj_end(w);
            } else {
                march_jw_null(w);
            }
        }
        march_jw_obj_end(w);
    }
    march_jw_arr_end(w);
    march_jw_obj_end(w);
    free(e);
    free(by_pid);
    march_obs_actors_free(before, nb);
    march_obs_actors_free(rows, n);
    return NULL;
}

/* ── observe_query: the same envelope, in-process ─────────────────────── */

/* observe_query : String -> String (stdlib-only; Recon is its caller). */
void *march_observe_query(void *line) {
    march_string *s = (march_string *)line;
    march_jw out;
    march_jw_init(&out, ((size_t)16 << 20) + 4096);
    tl_in_process = 1;
    march_observe_handle(s->data, (size_t)s->len, &out);
    tl_in_process = 0;
    void *r = march_jw_ok(&out)
        ? march_string_lit(march_jw_text(&out), (int64_t)out.len)
        : march_string_lit("{\"proto\":\"march.observe/1\",\"error\":\"out_of_memory\"}", 51);
    march_jw_free(&out);
    return r;
}

/* ── Crash dumps (MARCH_CRASH_DUMP, R7.4 of the observe plan) ─────────────
 *
 * MARCH_CRASH_DUMP=<path> makes a fatal exit leave one JSON document at
 * <path>, written to <path>.tmp and renamed, so <path> is either absent or
 * complete:
 *
 *   {"proto":"march.observe.dump/1","reason":"panic"|<runtime function>,
 *    "at_ms":…,"pid":…,
 *    "snapshot":<the SNAPSHOT envelope, every section>,
 *    "crashes_full":[{seq,kind,pid,type,code_epoch,supervisor,restart,at_ms,message}…]}
 *
 * crashes_full carries the panic MESSAGE text, which no observe verb does
 * (C7): the file is operator-owned (mode 0600), not served on a socket.
 *
 * What triggers it: an unsupervised panic (march_panic, before its exit(1))
 * and the runtime's own abort() sites, which are march_abort(why) (see
 * march_reclaim.h), and only when the caller is outside a reclamation critical
 * section and not on a signal stack.  NO signal handler writes a dump: a
 * SIGSEGV/SIGBUS/SIGILL/SIGFPE, an external SIGKILL, an OOM kill, or an
 * abort() in the C library or a linked library (glibc's malloc checks, an
 * ASAN report) produces none.  The JSON writer allocates, which is not
 * async-signal-safe, and a handler can interrupt the very lock or allocator
 * the writer would need.
 *
 * Even on the permitted paths the writer may need a lock the dying thread
 * holds (the actor table's, the allocator's).  So the work is never done on
 * the dying thread: it is handed, through a pipe, to a helper thread created
 * at startup (from the main OS thread, never from a green thread), and the
 * dying thread waits for it at most MARCH_CRASH_DUMP_TIMEOUT_MS (default
 * 3000), then proceeds to die regardless.  A helper stuck behind a held
 * lock therefore costs the dump, not the process's exit; a timed-out dump
 * leaves at most a <path>.tmp, never a truncated <path>.  The helper builds
 * the whole document in memory first, so the file write is the last step. */
#define CRASH_DUMP_LIMIT ((size_t)64 << 20)

static char          g_cd_path[1024];
static char          g_cd_tmp[1024 + 8];
static char          g_cd_why[128];
static int           g_cd_pipe[2] = { -1, -1 };
static int           g_cd_timeout_ms = 3000;
static _Atomic int   g_cd_state;   /* 0 idle, 1 requested, 2 finished */

static void cd_write_all(int fd, const char *p, size_t n) {
    while (n > 0) {
        ssize_t k = write(fd, p, n);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return;
        p += k;
        n -= (size_t)k;
    }
}

static void cd_crash_entry(march_jw *w, const march_obs_crash *c) {
    march_jw_obj_begin(w);
    march_jw_key(w, "seq");        march_jw_u64(w, c->seq);
    march_jw_key(w, "kind");       march_jw_str(w, crash_kind_name(c->kind));
    march_jw_key(w, "pid");
    if (c->pid >= 0) march_jw_i64(w, c->pid); else march_jw_null(w);
    march_jw_key(w, "type");
    if (c->type[0]) march_jw_str(w, c->type); else march_jw_null(w);
    march_jw_key(w, "code_epoch"); march_jw_u64(w, c->code_epoch);
    march_jw_key(w, "supervisor");
    if (c->supervisor >= 0) march_jw_i64(w, c->supervisor); else march_jw_null(w);
    march_jw_key(w, "restart");    march_jw_i64(w, c->restart);
    march_jw_key(w, "at_ms");      march_jw_i64(w, c->at_ms);
    march_jw_key(w, "message");    march_jw_strn(w, c->message, c->message_len);
    march_jw_obj_end(w);
}

/* Build and publish the document.  Runs on the helper thread. */
static void cd_write_dump(const char *why) {
    march_jw snap, doc;
    march_jw_init(&snap, ((size_t)16 << 20) + 4096);
    march_observe_handle("SNAPSHOT", 8, &snap);

    march_obs_crash *ring = (march_obs_crash *)malloc(MARCH_CRASH_RING * sizeof *ring);
    int nring = 0;
    uint64_t total = 0;
    if (ring) nring = march_obs_crashes(ring, MARCH_CRASH_RING, &total);

    march_jw_init(&doc, CRASH_DUMP_LIMIT);
    march_jw_obj_begin(&doc);
    march_jw_key(&doc, "proto");  march_jw_str(&doc, "march.observe.dump/1");
    march_jw_key(&doc, "reason"); march_jw_str(&doc, why);
    march_jw_key(&doc, "at_ms");  march_jw_i64(&doc, march_unix_time_ms());
    march_jw_key(&doc, "pid");    march_jw_i64(&doc, (int64_t)getpid());
    march_jw_key(&doc, "snapshot");
    if (march_jw_ok(&snap)) march_jw_raw(&doc, march_jw_text(&snap), snap.len);
    else march_jw_null(&doc);
    march_jw_key(&doc, "crashes_total"); march_jw_u64(&doc, total);
    march_jw_key(&doc, "crashes_full");
    march_jw_arr_begin(&doc);
    for (int i = 0; i < nring; i++) cd_crash_entry(&doc, &ring[i]);
    march_jw_arr_end(&doc);
    march_jw_obj_end(&doc);

    if (march_jw_ok(&doc)) {
        int fd = open(g_cd_tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (fd >= 0) {
            cd_write_all(fd, march_jw_text(&doc), doc.len);
            cd_write_all(fd, "\n", 1);
            int synced = fsync(fd) == 0;
            int closed = close(fd) == 0;
            if (synced && closed && rename(g_cd_tmp, g_cd_path) != 0)
                unlink(g_cd_tmp);
        }
    }
    march_jw_free(&doc);
    march_jw_free(&snap);
    free(ring);
}

static _Thread_local int tl_cd_helper;   /* this thread is the dump writer */

static void *cd_helper(void *arg) {
    (void)arg;
    tl_cd_helper = 1;
    sigset_t all;
    sigfillset(&all);
    pthread_sigmask(SIG_BLOCK, &all, NULL);
    char c;
    for (;;) {
        ssize_t k = read(g_cd_pipe[0], &c, 1);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) return NULL;
        break;
    }
    cd_write_dump(g_cd_why);
    atomic_store_explicit(&g_cd_state, 2, memory_order_release);
    return NULL;
}

/* The march_abort hook: ask the helper, wait a bounded time.  Only the
 * first caller sends the request; every caller waits, so a second thread
 * dying at the same moment cannot cut the first one's dump short. */
static void cd_request(const char *why) {
    /* The writer itself hit a fatal error: it cannot wait for itself. */
    if (tl_cd_helper) return;
    int idle = 0;
    if (atomic_compare_exchange_strong(&g_cd_state, &idle, 1)) {
        snprintf(g_cd_why, sizeof g_cd_why, "%s", why ? why : "fatal");
        cd_write_all(g_cd_pipe[1], "x", 1);
    }
    for (int waited = 0;
         atomic_load_explicit(&g_cd_state, memory_order_acquire) != 2
             && waited < g_cd_timeout_ms;
         waited++) {
        struct timespec ms = { 0, 1000000 };
        nanosleep(&ms, NULL);
    }
}

static void crash_dump_init(void) {
    const char *path = getenv("MARCH_CRASH_DUMP");
    if (!path || !*path) return;
    if (strlen(path) >= sizeof g_cd_path) {
        fprintf(stderr, "march: MARCH_CRASH_DUMP path too long (max %zu bytes): crash dumps off\n",
                sizeof g_cd_path - 1);
        return;
    }
    const char *t = getenv("MARCH_CRASH_DUMP_TIMEOUT_MS");
    if (t && *t && atoi(t) > 0) g_cd_timeout_ms = atoi(t);
    snprintf(g_cd_path, sizeof g_cd_path, "%s", path);
    snprintf(g_cd_tmp, sizeof g_cd_tmp, "%s.tmp", path);
    if (pipe(g_cd_pipe) != 0) {
        fprintf(stderr, "march: crash dump pipe: %s: crash dumps off\n", strerror(errno));
        return;
    }
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    int rc = pthread_create(&th, &at, cd_helper, NULL);
    pthread_attr_destroy(&at);
    if (rc != 0) {
        fprintf(stderr, "march: crash dump thread: %s: crash dumps off\n", strerror(rc));
        close(g_cd_pipe[0]); close(g_cd_pipe[1]);
        g_cd_pipe[0] = g_cd_pipe[1] = -1;
        return;
    }
    march_fatal_set_hook(cd_request);
}

/* ── Registration ─────────────────────────────────────────────────────── */

static const march_observe_verb snapshot_verbs[] = {
    { "SNAPSHOT", "observe", "[actors,tree,names,sched,mem,epochs,crashes]",
      "several sections from one actor walk (default: all)", verb_snapshot },
    { "ACTORS", "observe", "[mbox|status|epoch|pid] [n]",
      "live actors, sorted, at most n (default 100, max 10000)", verb_actors },
    { "ACTOR", "observe", "<pid>",
      "one actor: row, children, supervisor config, death kind", verb_actor },
    { "TREE", "observe", "", "the supervision tree and the unsupervised actors", verb_tree },
    { "NAMES", "observe", "", "registered names and their pids", verb_names },
    { "SCHED", "observe", "[window_ms]",
      "scheduler threads, utilisation over window_ms (default 200, 0 = lifetime only), counters", verb_sched },
    { "MEM", "observe", "", "RSS, peak RSS, live heap objects, queued messages", verb_mem },
    { "EPOCHS", "observe", "", "hot-reload epochs, pins, slots and counters", verb_epochs },
    { "WHICH", "observe", "<name>",
      "the version of a reloadable function this node runs: impl_hash, baseline, epoch, activated_at_ms",
      verb_which },
    { "CRASHES", "observe", "[n]",
      "the last n crashes, newest first (default 20, max 256): kind, pid, type, supervisor, restart; no message",
      verb_crashes },
    { "TOP", "observe", "mbox|crashes|stack|slices|msgs_in|msgs_out <n> [window_ms]",
      "the n actors highest on an attribute; slices/msgs_* rank the change over window_ms (default 1000; 0 = cumulative)",
      verb_top },
};

/* The signed debug verbs (march_observe_debug.c).  This weak no-op stands in
 * when a C harness links the snapshot verbs without that file (and without
 * tweetnacl, which it needs); the driver links it, and its definition wins. */
__attribute__((weak)) void march_observe_debug_install(void) {}

void march_observe_snapshot_install(void) {
    static int done;
    if (done) return;
    done = 1;
    (void)march_observe_add_verbs(snapshot_verbs,
                                  sizeof snapshot_verbs / sizeof snapshot_verbs[0]);
    march_observe_debug_install();
    crash_dump_init();
}

/* march_dispatch.c — Hot Code Reload versioned dispatch table (HCR Phase 2/4).
 * See march_dispatch.h and specs/hot-code-reload.md Part 3. */
#include "march_dispatch.h"
#include "march_trace.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

/* Test seam: when set, slot_release_handle calls this INSTEAD of retiring the
 * handle, so a unit test can observe the exact moment the ring lets go of a
 * handle (and what a reader can still reach at that moment) without loading
 * real shared objects. */
static void (*g_close_hook)(void *handle) = NULL;

void march_dispatch_set_close_hook(void (*hook)(void *handle)) {
    g_close_hook = hook;
}

/* A patch image is NEVER unmapped.  When the ring reclaims a version, only
 * the slot's bookkeeping is recycled; the .so stays mapped for the life of
 * the process.  A version's `refs` counts calls in progress, but its image
 * is also reachable from values it handed out and nothing counts: closures
 * (apply code pointer at +16, kept in actor state, a Vault, a callback),
 * immortal statics, and the capture-release entries its __march_init put in
 * the runtime's closure-drop table (march_clo_register_drops), whose keys
 * are never removed.  dlclose'ing it turned any later call of such a closure
 * into a jump into unmapped code (SIGSEGV, pc == fault address).  Cost: one
 * mapped image per deploy, until restart.
 * specs/progress/2026-10-13-hcr-reclaimed-patch-unmaps-live-closure-code.md */
static _Atomic(uint64_t) g_retained_images = 0;

uint64_t march_dispatch_retained_images(void) {
    return atomic_load_explicit(&g_retained_images, memory_order_relaxed);
}

void march_dispatch_retain_image(void *handle) {
    if (!handle) return;
    atomic_fetch_add_explicit(&g_retained_images, 1, memory_order_relaxed);
    /* Deliberately no dlclose: see above. */
}

/* Distinct patch images committed since start (SLOTS images:).  A handle
 * seen before is not counted again: two functions of one image, and a
 * retried deploy that re-opens the same file, get the same handle.
 * Writers are serialised by the reload server (g_req_lock, or replay before
 * the server starts); the count is read on any thread. */
static void          **g_noted_images;
static size_t          g_noted_n, g_noted_cap;
static _Atomic(uint64_t) g_mapped_images = 0;

void march_dispatch_note_image(void *handle) {
    if (!handle) return;
    for (size_t i = 0; i < g_noted_n; i++)
        if (g_noted_images[i] == handle) return;
    if (g_noted_n == g_noted_cap) {
        size_t nc = g_noted_cap ? g_noted_cap * 2 : 16;
        void **n = (void **)realloc(g_noted_images, nc * sizeof(*n));
        if (!n) {   /* counted, not remembered: a later note counts it again */
            atomic_fetch_add_explicit(&g_mapped_images, 1, memory_order_relaxed);
            return;
        }
        g_noted_images = n; g_noted_cap = nc;
    }
    g_noted_images[g_noted_n++] = handle;
    atomic_fetch_add_explicit(&g_mapped_images, 1, memory_order_relaxed);
}

uint64_t march_dispatch_mapped_images(void) {
    return atomic_load_explicit(&g_mapped_images, memory_order_relaxed);
}

static void slot_release_handle(void *handle) {
    if (!handle) return;
    if (g_close_hook) { g_close_hook(handle); return; }
    march_dispatch_retain_image(handle);
}

typedef struct {
    void             (*on_stop_fn)(void *);
    void              *fn_ptr;          /* native code or trampoline thunk */
    _Atomic(uint64_t)  refs;            /* callers currently pinned to THIS version */
    char               impl_hash[65];   /* 64 hex chars + NUL */
    char               sig_hash[65];    /* 64 hex chars + NUL (Phase 4) */
    uint8_t            kind;            /* MARCH_NATIVE | MARCH_TRAMPOLINE */
    _Atomic(uint8_t)   live;            /* 1 once this ring slot holds a version.
                                           Publication gate: publish release-stores
                                           this LAST (after fn_ptr etc.); enter
                                           acquire-loads it before trusting the slot,
                                           so a concurrent reader never observes a
                                           zeroed/half-written slot. */
    _Atomic(uint32_t)  epoch;           /* Phase 9: deploy epoch; 0 = pre-Phase-9.
                                           Written before the `live` release-store
                                           (relaxed; the release orders it), read
                                           by enter_gen's scan after acquiring
                                           `live`.  Atomic because the scan can
                                           read a slot a reclaim is rewriting. */
    void              *handle;          /* dlopen handle for this .so; NULL for baseline */
    uint8_t            keep_for_older;  /* see march_dispatch_set_keep_for_older */
    uint8_t            staged;          /* 1 between march_dispatch_stage and commit/
                                           unstage: occupied but not yet live.  Read
                                           and written by the publisher only (the
                                           reload thread, or startup). */
} MarchFnVersion;

typedef struct {
    _Atomic(uint32_t) current;                        /* live ring index */
    _Atomic(uint32_t) traced;                         /* R8: bit i set = trace session i watches
                                                         this slot.  Shares a cache line with
                                                         `current` (it fills what was padding),
                                                         so the check costs no extra load of a
                                                         new line.  Written by march_trace.c
                                                         only. */
    MarchFnVersion    ring[MARCH_MAX_LIVE_VERSIONS];
    char              baseline_impl_hash[65];          /* Phase 4: set on first publish, never changed */
    long long         activated_at_ms;                 /* Phase 7: Unix ms of last ACTIVATE */
    char              signer_hex[65];                  /* Phase 7: pubkey hex of last ACTIVATE signer */
    char             *callers_str;                     /* Phase 8: comma-separated caller names, or NULL */
    _Atomic(const char *) name;                        /* id->name reverse lookup (Phase 4).  A base
                                                          slot's points into rodata (not owned); a
                                                          grown slot's is publish_name's copy, freed
                                                          by shutdown.  Atomic: status listings can
                                                          read it while a writer publishes it. */
    _Atomic(uint32_t) msg_schema_epoch;                /* D30: epoch of the actor's last message-type
                                                          change (0 = never); see march_dispatch.h */
    _Atomic(uint32_t) born_epoch;                      /* D4: the deploy epoch that registered this
                                                          (grown) slot; 0 for a base slot.  Written
                                                          before publish_name (release). */
} MarchDispatchSlot;

/* Two regions of ids (D1):
 *
 *   [0, g_base_count)        the array march_dispatch_init allocated (g_slots).
 *                            g_slots and g_base_count are written once per init.
 *   [g_base_count, g_count)  ids reserved at runtime (march_dispatch_reserve_slot),
 *                            in chunks of MARCH_DISPATCH_CHUNK_SLOTS reached
 *                            through the fixed directory g_chunks.  A chunk is
 *                            calloc'd by ensure_capacity and never moved or freed
 *                            until shutdown.
 *
 * Every accessor goes through slot_at (enter/enter_gen: base_slot_at, then
 * slot_at on their cold path), which use acquire loads only:
 *  - init stores g_slots and g_count, then release-stores g_base_count (the
 *    gate); a reader that acquire-loads a non-zero g_base_count sees the
 *    g_slots pointer and the calloc-zeroed slots.  A base id costs exactly
 *    these two acquire loads and one branch, as before the table could grow.
 *  - ensure_capacity release-stores each new chunk pointer, and reserve_slot
 *    release-stores g_count after it; an accessor acquire-loads g_count before
 *    touching an id at or above g_base_count, then acquire-loads the chunk.
 * Writers (ensure_capacity, reserve_slot, publish_name, register_name) are
 * serialised by their callers: startup, or g_req_lock in march_reload.c (D2).
 * init/shutdown run with no concurrent writer. */
static _Atomic(MarchDispatchSlot *) g_slots      = NULL;
static _Atomic(uint32_t)            g_base_count = 0;   /* base ids, incl. the sentinel */
static _Atomic(uint32_t)            g_count      = 0;   /* base + reserved ids */

#define MARCH_DISPATCH_CHUNKS (MARCH_DISPATCH_MAX_SLOTS / MARCH_DISPATCH_CHUNK_SLOTS)
static _Atomic(MarchDispatchSlot *) g_chunks[MARCH_DISPATCH_CHUNKS];
/* Total-id limit; written by init and the test seam (writer side only). */
static uint32_t g_max_slots = MARCH_DISPATCH_MAX_SLOTS;

/* The grown region: kept out of line so slot_at's base-id path stays as
 * small as it was. */
__attribute__((noinline)) static MarchDispatchSlot *slot_at_grown(uint32_t id) {
    uint32_t base = atomic_load_explicit(&g_base_count, memory_order_acquire);
    if (id < base || id >= atomic_load_explicit(&g_count, memory_order_acquire))
        return NULL;
    uint32_t off = id - base;
    if (off >= MARCH_DISPATCH_MAX_SLOTS) return NULL;
    MarchDispatchSlot *chunk = atomic_load_explicit(
        &g_chunks[off / MARCH_DISPATCH_CHUNK_SLOTS], memory_order_acquire);
    return chunk ? &chunk[off % MARCH_DISPATCH_CHUNK_SLOTS] : NULL;
}

/* A base id's slot, or NULL when [id] is not a base id (it may still be a
 * grown one: slot_at).  The hot accessors (enter, enter_gen) call this and
 * tail-call a cold path on NULL, so a base-slot call compiles to exactly the
 * code it did before the table could grow: no frame, no NULL test of the
 * result.  g_slots is non-NULL whenever base > 0 (init), which tells the
 * compiler the result needs no second test. */
static inline MarchDispatchSlot *base_slot_at(uint32_t id) {
    uint32_t base = atomic_load_explicit(&g_base_count, memory_order_acquire);
    if (__builtin_expect(id >= base, 0)) return NULL;
    MarchDispatchSlot *slots = atomic_load_explicit(&g_slots, memory_order_acquire);
    if (!slots) __builtin_unreachable();
    return &slots[id];
}

/* The ONE place that knows how a slot id maps to a slot (with base_slot_at
 * and slot_at_grown): NULL when the id is out of range (see the note above
 * for the loads it makes). */
static inline MarchDispatchSlot *slot_at(uint32_t id) {
    MarchDispatchSlot *s = base_slot_at(id);
    if (__builtin_expect(s != NULL, 1)) return s;
    return slot_at_grown(id);
}

uint32_t march_dispatch_count(void) {
    return atomic_load_explicit(&g_count, memory_order_acquire);
}
uint32_t march_dispatch_base_count(void) {
    return atomic_load_explicit(&g_base_count, memory_order_acquire);
}

size_t march_dispatch_slot_bytes(void) { return sizeof(MarchDispatchSlot); }

uint32_t march_dispatch_max_slots(void) { return g_max_slots; }

void march_dispatch_set_max_slots_for_test(uint32_t max) {
    g_max_slots = (max == 0 || max > MARCH_DISPATCH_MAX_SLOTS)
                      ? MARCH_DISPATCH_MAX_SLOTS : max;
}

int march_dispatch_ensure_capacity(uint32_t n) {
    uint32_t count = atomic_load_explicit(&g_count, memory_order_relaxed);
    uint32_t base  = atomic_load_explicit(&g_base_count, memory_order_relaxed);
    if (n == 0) return 0;
    if (count > g_max_slots || n > g_max_slots - count) return MARCH_DISPATCH_CAP_LIMIT;
    /* Chunks covering grown offsets [count - base, count - base + n). */
    uint32_t first = (count - base) / MARCH_DISPATCH_CHUNK_SLOTS;
    uint32_t last  = (count - base + n - 1) / MARCH_DISPATCH_CHUNK_SLOTS;
    if (last >= MARCH_DISPATCH_CHUNKS) return MARCH_DISPATCH_CAP_LIMIT;
    /* Allocated chunks always form a prefix of g_chunks, so the ones this
     * call allocates are [mine, last]. */
    uint32_t mine = last + 1;
    for (uint32_t c = first; c <= last; c++) {
        if (atomic_load_explicit(&g_chunks[c], memory_order_relaxed)) continue;
        if (mine > c) mine = c;
        MarchDispatchSlot *chunk = calloc(MARCH_DISPATCH_CHUNK_SLOTS, sizeof(MarchDispatchSlot));
        if (!chunk) {
            /* Undo this call's chunks.  No reader reaches them: count never
             * covered their ids, and slot_at checks count first. */
            for (uint32_t u = mine; u < c; u++) {
                free(atomic_load_explicit(&g_chunks[u], memory_order_relaxed));
                atomic_store_explicit(&g_chunks[u], NULL, memory_order_relaxed);
            }
            return MARCH_DISPATCH_CAP_ALLOC;
        }
        atomic_store_explicit(&g_chunks[c], chunk, memory_order_release);
    }
    return 0;
}

uint32_t march_dispatch_reserve_slot(void) {
    uint32_t id = atomic_load_explicit(&g_count, memory_order_relaxed);
    uint32_t base = atomic_load_explicit(&g_base_count, memory_order_relaxed);
    uint32_t off = id - base;
    if (id >= g_max_slots || off >= MARCH_DISPATCH_MAX_SLOTS
            || !atomic_load_explicit(&g_chunks[off / MARCH_DISPATCH_CHUNK_SLOTS],
                                     memory_order_relaxed)) {
        fputs("march: dispatch slot reserved without ensure_capacity\n", stderr);
        abort();
    }
    /* Release: a reader that sees the new count sees the chunk pointer. */
    atomic_store_explicit(&g_count, id + 1, memory_order_release);
    return id;
}

/* ── Name registry ──────────────────────────────────────────────────────── */

#define MARCH_NAME_BUCKETS 1024   /* must be power of two */

typedef struct NameEntry {
    const char       *name;
    uint32_t          id;
    struct NameEntry *next;   /* immutable once the entry is published */
} NameEntry;

/* Lock-free reads: an entry is fully written, then release-stored as its
 * bucket's head; a reader acquire-loads the head and walks plain `next`s. */
static _Atomic(NameEntry *) g_name_buckets[MARCH_NAME_BUCKETS];

static uint32_t name_hash(const char *s) {
    uint32_t h = 2166136261u;
    while (*s) { h ^= (uint8_t)*s++; h *= 16777619u; }
    return h & (MARCH_NAME_BUCKETS - 1);
}

/* [name] must outlive the registry (rodata, or a copy the slot owns).
 * 0, or -1 if the entry could not be allocated (nothing changed). */
static int name_insert(uint32_t id, const char *name) {
    uint32_t b = name_hash(name);
    NameEntry *e = (NameEntry *)malloc(sizeof(NameEntry));
    if (!e) return -1;
    e->name = name;
    e->id   = id;
    e->next = atomic_load_explicit(&g_name_buckets[b], memory_order_relaxed);
    atomic_store_explicit(&g_name_buckets[b], e, memory_order_release);
    return 0;
}

void march_dispatch_register_name(uint32_t id, const char *name) {
    /* Base ids only: a grown slot's name is publish_name's copy, which
     * shutdown frees -- a caller-owned pointer stored there would be freed
     * too. */
    if (!name || id >= atomic_load_explicit(&g_base_count, memory_order_relaxed)) return;
    /* id→name reverse lookup (Phase 4) */
    MarchDispatchSlot *slot = slot_at(id);
    if (slot) atomic_store_explicit(&slot->name, name, memory_order_release);
    (void)name_insert(id, name);   /* points into the binary's rodata — stable lifetime */
}

/* publish_name runs after a born slot's first version is committed, where
 * an activation can no longer fail (D3): running out of memory there is a
 * fail-stop, like the activation's other late allocations. */
static void publish_name_oom(void) {
    fputs("march: out of memory publishing a dispatch slot name\n", stderr);
    abort();
}

void march_dispatch_publish_name(uint32_t id, const char *name) {
    /* Reserved slots only (shutdown frees the copy of a grown slot's name),
     * and once: a slot's name never changes. */
    if (id < atomic_load_explicit(&g_base_count, memory_order_relaxed)) return;
    MarchDispatchSlot *slot = slot_at(id);
    if (!name || !slot || atomic_load_explicit(&slot->name, memory_order_relaxed))
        return;
    char *copy = strdup(name);   /* the caller's string lives in a request buffer */
    if (!copy) publish_name_oom();
    atomic_store_explicit(&slot->name, copy, memory_order_release);
    if (name_insert(id, copy) != 0) publish_name_oom();
}

int march_dispatch_name_to_id(const char *name, uint32_t *out_id) {
    if (!name) return 0;
    uint32_t b = name_hash(name);
    for (NameEntry *e = atomic_load_explicit(&g_name_buckets[b], memory_order_acquire);
         e; e = e->next) {
        if (strcmp(e->name, name) == 0) {
            if (out_id) *out_id = e->id;
            return 1;
        }
    }
    return 0;
}

void march_dispatch_resolve_cell(const char *name, _Atomic(uint32_t) *cell) {
    uint32_t id;
    if (cell && march_dispatch_name_to_id(name, &id))
        atomic_store_explicit(cell, id, memory_order_release);
}

void march_dispatch_init(uint32_t n_slots) {
    march_dispatch_shutdown();
    const char *lim = getenv("MARCH_TEST_DISPATCH_MAX_SLOTS");
    march_dispatch_set_max_slots_for_test(lim ? (uint32_t)strtoul(lim, NULL, 10) : 0);
    MarchDispatchSlot *slots = (MarchDispatchSlot *)calloc(n_slots, sizeof(MarchDispatchSlot));
    if (!slots) n_slots = 0;
    /* Store the slot array and the count (relaxed) BEFORE the gate. */
    atomic_store_explicit(&g_slots, slots, memory_order_relaxed);
    atomic_store_explicit(&g_count, n_slots, memory_order_relaxed);
    /* Publish the table with a release store on g_base_count: this is the gate.
     * A worker's first boundary call acquire-loads g_base_count (in slot_at)
     * and, seeing a non-zero count, is guaranteed to also see the g_slots pointer
     * and the calloc-zeroed slot contents written above. */
    atomic_store_explicit(&g_base_count, n_slots, memory_order_release);
}

/* Free what a slot owns; its .so handles stay mapped (slot_release_handle):
 * exit handlers and other threads can still drop or call a closure a patch
 * built. */
static void slot_release(MarchDispatchSlot *s, int owns_name) {
    free(s->callers_str);
    s->callers_str = NULL;
    for (uint32_t v = 0; v < MARCH_MAX_LIVE_VERSIONS; v++) {
        slot_release_handle(s->ring[v].handle);
        s->ring[v].handle = NULL;
    }
    if (owns_name)
        free((char *)atomic_load_explicit(&s->name, memory_order_relaxed));
    atomic_store_explicit(&s->name, NULL, memory_order_relaxed);
}

void march_dispatch_shutdown(void) {
    /* Close the gates first so no reader indexes a slot we are about to free.
     * (Shutdown runs at process teardown, single-threaded in practice.) */
    uint32_t base  = atomic_load_explicit(&g_base_count, memory_order_acquire);
    uint32_t count = atomic_load_explicit(&g_count, memory_order_acquire);
    MarchDispatchSlot *slots = atomic_load_explicit(&g_slots, memory_order_acquire);
    atomic_store_explicit(&g_base_count, 0, memory_order_release);
    atomic_store_explicit(&g_count, 0, memory_order_release);
    for (uint32_t i = 0; i < base; i++) slot_release(&slots[i], 0);
    for (uint32_t id = base; id < count; id++) {
        MarchDispatchSlot *chunk = atomic_load_explicit(
            &g_chunks[(id - base) / MARCH_DISPATCH_CHUNK_SLOTS], memory_order_relaxed);
        if (chunk) slot_release(&chunk[(id - base) % MARCH_DISPATCH_CHUNK_SLOTS], 1);
    }
    for (uint32_t c = 0; c < MARCH_DISPATCH_CHUNKS; c++) {
        free(atomic_load_explicit(&g_chunks[c], memory_order_relaxed));
        atomic_store_explicit(&g_chunks[c], NULL, memory_order_relaxed);
    }
    free(slots);
    atomic_store_explicit(&g_slots, NULL, memory_order_relaxed);
    for (int i = 0; i < MARCH_NAME_BUCKETS; i++) {
        NameEntry *e = atomic_load_explicit(&g_name_buckets[i], memory_order_relaxed);
        while (e) { NameEntry *nx = e->next; free(e); e = nx; }
        atomic_store_explicit(&g_name_buckets[i], NULL, memory_order_relaxed);
    }
}

/* ── Ring-slot selection (II.4.2) ─────────────────────────────────────── */

/* True if ring version [i] can never be selected by enter_gen because another
 * live version has the same epoch and wins the tie (the current one, else the
 * lowest index -- enter_gen's scan order). */
static int version_shadowed(MarchDispatchSlot *s, uint32_t i, uint32_t cur,
                            uint32_t ep) {
    for (uint32_t j = 0; j < MARCH_MAX_LIVE_VERSIONS; j++) {
        if (j == i) continue;
        if (!atomic_load_explicit(&s->ring[j].live, memory_order_acquire)) continue;
        if (atomic_load_explicit(&s->ring[j].epoch, memory_order_relaxed) != ep) continue;
        if (i == cur) return 0;
        if (j == cur || j < i) return 1;
    }
    return 0;
}

/* The epoch of the next newer live version than [i] in this slot, or
 * UINT32_MAX when [i] is the newest. */
static uint32_t next_newer_epoch(MarchDispatchSlot *s, uint32_t i, uint32_t ep) {
    uint32_t best = UINT32_MAX;
    for (uint32_t j = 0; j < MARCH_MAX_LIVE_VERSIONS; j++) {
        if (j == i) continue;
        if (!atomic_load_explicit(&s->ring[j].live, memory_order_acquire)) continue;
        uint32_t ej = atomic_load_explicit(&s->ring[j].epoch, memory_order_relaxed);
        if (ej > ep && ej < best) best = ej;
    }
    return best;
}

/* Reclaim condition, per slot: refs == 0 and no pinned epoch in
 * [e, e_next).  The current version is never reclaimed: the current epoch
 * always holds its role pin, and current's interval reaches it. */
static int version_reclaimable(MarchDispatchSlot *s, uint32_t i, uint32_t cur) {
    MarchFnVersion *v = &s->ring[i];
    if (i == cur || v->staged) return 0;
    if (!atomic_load_explicit(&v->live, memory_order_acquire)) return 0;
    if (atomic_load_explicit(&v->refs, memory_order_acquire) != 0) return 0;
    uint32_t ep = atomic_load_explicit(&v->epoch, memory_order_relaxed);
    if (v->keep_for_older && ep > 0 && march_epoch_pinned_in(1, ep)) return 0;
    if (version_shadowed(s, i, cur, ep)) return 1;
    return !march_epoch_pinned_in(ep, next_newer_epoch(s, i, ep));
}

/* A ring slot that holds nothing live, nothing staged and no racing reader. */
static int version_free(MarchDispatchSlot *s, uint32_t i) {
    MarchFnVersion *v = &s->ring[i];
    return !v->staged
        && !atomic_load_explicit(&v->live, memory_order_acquire)
        && atomic_load_explicit(&v->refs, memory_order_acquire) == 0;
}

/* Pick the ring slot a stage would use: a free one first, else the
 * reclaimable version with the lowest epoch.  -1: none (the activation
 * waits). *out_reclaim is 1 when the choice holds a live version. */
static int pick_ring_slot(MarchDispatchSlot *s, int *out_reclaim) {
    uint32_t cur = atomic_load_explicit(&s->current, memory_order_acquire);
    *out_reclaim = 0;
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++)
        if (version_free(s, i)) return (int)i;
    int best = -1;
    uint32_t best_ep = 0;
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++) {
        if (!version_reclaimable(s, i, cur)) continue;
        uint32_t ep = atomic_load_explicit(&s->ring[i].epoch, memory_order_relaxed);
        if (best < 0 || ep < best_ep) { best = (int)i; best_ep = ep; }
    }
    if (best >= 0) *out_reclaim = 1;
    return best;
}

int march_dispatch_can_stage(uint32_t name_id) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return 0;
    int any_live = 0;
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++)
        if (atomic_load_explicit(&s->ring[i].live, memory_order_relaxed)
                || s->ring[i].staged)
            { any_live = 1; break; }
    if (!any_live) return 1;
    int reclaim;
    return pick_ring_slot(s, &reclaim) >= 0;
}

int march_dispatch_live(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return 0;
    return atomic_load_explicit(&s->ring[version].live,
                                memory_order_acquire) != 0;
}

int march_dispatch_stage(uint32_t name_id, void *fn_ptr,
                         const char *impl_hash, const char *sig_hash,
                         uint8_t kind, uint32_t epoch) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return -1;

    int any_live = 0;
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++)
        if (atomic_load_explicit(&s->ring[i].live, memory_order_relaxed)
                || s->ring[i].staged)
            { any_live = 1; break; }

    int idx;
    if (!any_live) {
        idx = 0;  /* first publish into a fresh slot */
        /* Capture baseline_impl_hash (never overwritten on subsequent
         * publishes).  A slot registered at runtime (id >= base_count) has
         * no baseline: its first version is a deploy's (D5). */
        if (name_id >= atomic_load_explicit(&g_base_count, memory_order_relaxed)) {
            s->baseline_impl_hash[0] = '\0';
        } else if (impl_hash) {
            strncpy(s->baseline_impl_hash, impl_hash, 64);
            s->baseline_impl_hash[64] = '\0';
        } else {
            s->baseline_impl_hash[0] = '\0';
        }
    } else {
        int reclaim;
        idx = pick_ring_slot(s, &reclaim);
        if (idx < 0) return -1;
        MarchFnVersion *old = &s->ring[idx];
        if (reclaim) {
            /* Retire, THEN re-check refs, THEN recycle the slot.  The refs==0
             * test in pick_ring_slot is only a filter: a reader
             * (enter/enter_gen) that passed its live-check just before it can
             * still pin afterwards, and its post-pin re-validation would pass
             * as long as `live` is still 1 -- handing it a version whose slot
             * we are about to rewrite (the image itself stays mapped:
             * slot_release_handle).  So store live=0 first; after that, any
             * reader that pins either shows up in the refs re-check below or
             * sees live==0 on re-validation and backs out without touching
             * fn_ptr.
             *
             * This is a store-buffering (Dekker) pair: we store `live` then
             * load `refs`; the reader RMWs `refs` then loads `live`.
             * Release/acquire does NOT forbid both sides reading the stale
             * value, so all four accesses are seq_cst; the single total order
             * then guarantees at least one side observes the other.
             *
             * If a reader did pin in the window, leave the handle open: the
             * version is retired (no new reader can select it), and a later
             * stage reuses it as a free slot once those pins drain. */
            atomic_store_explicit(&old->live, 0, memory_order_seq_cst);
            if (atomic_load_explicit(&old->refs, memory_order_seq_cst) != 0)
                return -1;
        }
        /* A free slot can still hold the handle of a version retired while a
         * racing reader held it (the -1 above, on an earlier stage). */
        slot_release_handle(old->handle);
        old->handle = NULL;
    }

    MarchFnVersion *v = &s->ring[idx];
    /* Not live while its fields are rewritten (reclaim: retired above; fresh
     * or free: already 0). */
    atomic_store_explicit(&v->live, 0, memory_order_release);
    v->fn_ptr = fn_ptr;
    /* Do NOT reset `refs` here.  It is already 0 on a fresh (calloc'd) slot and
       was verified 0 on reclaim -- but a reader can still be mid-back-out
       (pinned, about to see live==0 and fetch_sub).  A plain store of 0 would
       erase its increment and its decrement would then wrap refs to
       UINT64_MAX, pinning the slot forever. */
    v->kind = kind;
    if (impl_hash) {
        strncpy(v->impl_hash, impl_hash, 64);
        v->impl_hash[64] = '\0';
    } else {
        v->impl_hash[0] = '\0';
    }
    if (sig_hash) {
        strncpy(v->sig_hash, sig_hash, 64);
        v->sig_hash[64] = '\0';
    } else {
        v->sig_hash[0] = '\0';
    }
    /* The epoch is written before the version can become live (commit's
       release store of `live` orders it), so enter_gen never selects this
       slot by its previous occupant's epoch (#551's fix, kept by
       construction). */
    atomic_store_explicit(&v->epoch, epoch, memory_order_relaxed);
    v->on_stop_fn = NULL;
    v->keep_for_older = 0;
    v->staged = 1;
    return idx;
}

void march_dispatch_commit(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return;
    MarchFnVersion *v = &s->ring[version];
    if (!v->staged) return;
    v->staged = 0;
    /* The slot-level publication point: enter/enter_gen acquire-load `live`
       and only trust the slot once they observe this store. */
    atomic_store_explicit(&v->live, 1, memory_order_release);
    atomic_store_explicit(&s->current, version, memory_order_release);
}

void march_dispatch_set_keep_for_older(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return;
    s->ring[version].keep_for_older = 1;
}

void march_dispatch_unstage(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return;
    MarchFnVersion *v = &s->ring[version];
    if (!v->staged) return;
    v->staged = 0;
    v->handle = NULL;   /* the caller still owns (and closes) its handle */
}

/* epoch == NULL: a plain (epoch-less) publish, ring epoch 0 -- the baseline's
 * epoch.  Stage and commit in one step. */
static int publish_impl(uint32_t name_id, void *fn_ptr,
                        const char *impl_hash, const char *sig_hash,
                        uint8_t kind, const uint32_t *epoch) {
    int idx = march_dispatch_stage(name_id, fn_ptr, impl_hash, sig_hash, kind,
                                   epoch ? *epoch : 0);
    if (idx < 0) return -1;
    march_dispatch_commit(name_id, (uint32_t)idx);
    return idx;
}

int march_dispatch_publish(uint32_t name_id, void *fn_ptr,
                           const char *impl_hash, const char *sig_hash,
                           uint8_t kind) {
    return publish_impl(name_id, fn_ptr, impl_hash, sig_hash, kind, NULL);
}

/* Trace hook (R8).  WEAK so a C harness that links only this file (test_dispatch)
 * still builds; the driver links march_trace.c, whose definition wins. */
__attribute__((weak)) void march_trace_hit(uint32_t name_id, uint32_t mask, uint32_t epoch) {
    (void)name_id; (void)mask; (void)epoch;
}

/* Set the session bits in [set] and clear those in [clear] on slot
 * [name_id]'s trace mask.  The new mask, or -1 for a slot that does not
 * exist.  Only march_trace.c calls this. */
int march_dispatch_trace_mask(uint32_t name_id, uint32_t set, uint32_t clear) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return -1;
    if (set) atomic_fetch_or_explicit(&s->traced, set, memory_order_seq_cst);
    if (clear) atomic_fetch_and_explicit(&s->traced, ~clear, memory_order_seq_cst);
    return (int)atomic_load_explicit(&s->traced, memory_order_relaxed);
}

/* The tail of a successful enter/enter_gen on a traced slot (R8).  Out of
 * line and tail-called, so the untraced path needs no stack frame. */
__attribute__((noinline)) static void *enter_traced(MarchDispatchSlot *s,
                                                    uint32_t name_id, uint32_t v,
                                                    uint32_t tm, uint32_t ep,
                                                    uint32_t *out_version) {
    /* The display epoch (march_dispatch_display_epoch): [v] is live and
     * pinned here, so a ring epoch of 0 on a born slot is its first version,
     * reported at the epoch that registered it.  Off the untraced path. */
    if (!ep) ep = atomic_load_explicit(&s->born_epoch, memory_order_relaxed);
    march_trace_hit(name_id, tm, ep);
    if (out_version) *out_version = v;
    return s->ring[v].fn_ptr;
}

/* march_dispatch_enter's body, for a slot already found. */
__attribute__((always_inline))
static inline void *enter_in(MarchDispatchSlot *s, uint32_t name_id,
                             uint32_t *out_version) {
    uint32_t v = atomic_load_explicit(&s->current, memory_order_acquire);
    /* Publication gate.  During the startup warmup window a worker thread can
       reach this slot before its first march_dispatch_publish has run (or before
       that publish is visible to this thread): `current` and ring[0] are still
       calloc-zero, so a naive read returns fn_ptr == NULL and the generated call
       site jumps to address 0.  Acquire-load `live`; if the slot is not yet
       published, report version 0 and return NULL WITHOUT pinning — the caller's
       generated code falls back to a direct static call to the baseline symbol.
       The acquire here pairs with the release store of `live` in publish, so a
       live==1 observation guarantees fn_ptr and all fields are fully visible. */
    if (!atomic_load_explicit(&s->ring[v].live, memory_order_acquire)) {
        if (out_version) *out_version = 0;
        return NULL;
    }
    /* Pin before use, then re-validate: if a concurrent reclaim retired this
       slot between the live check and the pin, back out and fall back.  The
       pin and the re-validation are seq_cst because they form a Dekker pair
       with the reclaimer's retire-store/refs-load (see march_dispatch_publish):
       either the reclaimer sees our pin and keeps the .so open, or we see
       live==0 here and never read fn_ptr. */
    atomic_fetch_add_explicit(&s->ring[v].refs, 1, memory_order_seq_cst);
    if (!atomic_load_explicit(&s->ring[v].live, memory_order_seq_cst)) {
        atomic_fetch_sub_explicit(&s->ring[v].refs, 1, memory_order_acq_rel);
        if (out_version) *out_version = 0;
        return NULL;
    }
    { /* R8: see march_dispatch_enter_gen. */
        uint32_t tm = atomic_load_explicit(&s->traced, memory_order_relaxed);
        if (__builtin_expect(tm != 0, 0))
            return enter_traced(s, name_id, v, tm,
                                atomic_load_explicit(&s->ring[v].epoch, memory_order_relaxed),
                                out_version);
    }
    if (out_version) *out_version = v;
    return s->ring[v].fn_ptr;
}

/* Not a base id: a grown slot, or out of range. */
__attribute__((noinline)) static void *enter_other(uint32_t name_id,
                                                   uint32_t *out_version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) {
        if (out_version) *out_version = 0;
        return NULL;
    }
    return enter_in(s, name_id, out_version);
}

void *march_dispatch_enter(uint32_t name_id, uint32_t *out_version) {
    /* Acquire-load the gate: a non-zero count synchronises-with the release
       store in march_dispatch_init, so g_slots is guaranteed published.  A
       base id stays on this path; anything else tail-calls enter_other. */
    MarchDispatchSlot *s = base_slot_at(name_id);
    if (__builtin_expect(!s, 0)) return enter_other(name_id, out_version);
    return enter_in(s, name_id, out_version);
}

void *march_dispatch_enter_version(uint32_t name_id, uint32_t version,
                                   uint32_t *out_version) {
    if (out_version) *out_version = 0;
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS)
        return NULL;
    MarchFnVersion *v = &s->ring[version];
    if (!atomic_load_explicit(&v->live, memory_order_acquire)) return NULL;
    /* Pin, then re-validate: the same seq_cst Dekker pair with the
       reclaimer's retire-store/refs-load as march_dispatch_enter. */
    atomic_fetch_add_explicit(&v->refs, 1, memory_order_seq_cst);
    if (!atomic_load_explicit(&v->live, memory_order_seq_cst)) {
        atomic_fetch_sub_explicit(&v->refs, 1, memory_order_acq_rel);
        return NULL;
    }
    if (out_version) *out_version = version;
    return v->fn_ptr;
}

static void frame_dispatch_leave(uint32_t name_id, uint32_t version);

void march_dispatch_leave_unit(uint32_t name_id, uint32_t version) {
    frame_dispatch_leave(name_id, version);
    march_dispatch_leave(name_id, version);
}

void march_dispatch_leave(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return;
    atomic_fetch_sub_explicit(&s->ring[version].refs, 1, memory_order_acq_rel);
}

void march_dispatch_set_on_stop(uint32_t id, uint32_t version, void (*fn)(void *)) {
    MarchDispatchSlot *s = slot_at(id);
    if (s && version < MARCH_MAX_LIVE_VERSIONS)
        s->ring[version].on_stop_fn = fn;
}
void march_dispatch_set_initial_on_stop(uint32_t id, void (*fn)(void *)) {
    march_dispatch_set_on_stop(id, march_dispatch_current(id), fn);
}
void (*march_dispatch_on_stop(uint32_t id, uint32_t version))(void *) {
    MarchDispatchSlot *s = slot_at(id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return NULL;
    return s->ring[version].on_stop_fn;
}
int march_dispatch_has_on_stop(uint32_t id) {
    MarchDispatchSlot *s = slot_at(id);
    if (!s) return 0;
    return s->ring[march_dispatch_current(id)].on_stop_fn != NULL;
}

uint32_t march_dispatch_current(uint32_t name_id) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return 0;
    return atomic_load_explicit(&s->current, memory_order_acquire);
}

uint64_t march_dispatch_refs(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return 0;
    return atomic_load_explicit(&s->ring[version].refs, memory_order_acquire);
}

const char *march_dispatch_impl_hash(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return NULL;
    return s->ring[version].impl_hash;
}

const char *march_dispatch_sig_hash(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return NULL;
    return s->ring[version].sig_hash;
}

const char *march_dispatch_baseline_hash(uint32_t name_id) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return NULL;
    return s->baseline_impl_hash;
}

const char *march_dispatch_id_to_name(uint32_t name_id) {
    MarchDispatchSlot *s = slot_at(name_id);
    return s ? atomic_load_explicit(&s->name, memory_order_acquire) : NULL;
}

void march_dispatch_set_activation(uint32_t name_id, long long ts_ms,
                                    const char *signer_hex) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return;
    s->activated_at_ms = ts_ms;
    if (signer_hex) {
        strncpy(s->signer_hex, signer_hex, 64);
        s->signer_hex[64] = '\0';
    } else {
        s->signer_hex[0] = '\0';
    }
}

long long march_dispatch_activated_at(uint32_t name_id) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return 0;
    return s->activated_at_ms;
}

const char *march_dispatch_signer_hex(uint32_t name_id) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return NULL;
    return s->signer_hex;
}

/* Phase 8: per-slot caller-set storage for coordinated upgrade gate. */
void march_dispatch_set_callers(uint32_t name_id, const char *callers_str) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return;
    free(s->callers_str);
    s->callers_str = (callers_str && callers_str[0])
        ? strdup(callers_str) : NULL;
}

const char *march_dispatch_callers(uint32_t name_id) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return NULL;
    return s->callers_str;
}

/* Store the dlopen handle for a ring slot so the slot can let go of it when
 * it is reclaimed (retained, never dlclose'd: slot_release_handle).  Called
 * by the ACTIVATE handler after a successful publish.
 * Baseline publishes (from the main binary's startup code) never call this —
 * their slots keep handle = NULL (calloc'd to zero). */
void march_dispatch_set_handle(uint32_t name_id, uint32_t version, void *handle) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return;
    s->ring[version].handle = handle;
}

/* Phase 9: publish with explicit epoch tag. */
int march_dispatch_publish_epoch(uint32_t name_id, void *fn_ptr,
                                 const char *impl_hash, const char *sig_hash,
                                 uint8_t kind, uint32_t epoch) {
    return publish_impl(name_id, fn_ptr, impl_hash, sig_hash, kind, &epoch);
}

/* Phase 9: read the deploy epoch stored in a ring slot version.
 * Used by VERSIONS_DETAIL to include the epoch in the server response. */
uint32_t march_dispatch_epoch(uint32_t name_id, uint32_t version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s || version >= MARCH_MAX_LIVE_VERSIONS) return 0;
    return atomic_load_explicit(&s->ring[version].epoch, memory_order_relaxed);
}

void march_dispatch_set_born_epoch(uint32_t id, uint32_t epoch) {
    MarchDispatchSlot *s = slot_at(id);
    if (s) atomic_store_explicit(&s->born_epoch, epoch, memory_order_relaxed);
}

uint32_t march_dispatch_born_epoch(uint32_t id) {
    MarchDispatchSlot *s = slot_at(id);
    return s ? atomic_load_explicit(&s->born_epoch, memory_order_relaxed) : 0;
}

uint32_t march_dispatch_display_epoch(uint32_t id, uint32_t version) {
    /* Only a born slot's LIVE epoch-0 version (its first one) reports the
     * born epoch; an empty or reclaimed ring index reports its ring epoch. */
    uint32_t ep = march_dispatch_epoch(id, version);
    if (ep || !march_dispatch_live(id, version)) return ep;
    return march_dispatch_born_epoch(id);
}

/* march_dispatch_enter_gen's body, for a slot already found. */
__attribute__((always_inline))
static inline void *enter_gen_in(MarchDispatchSlot *s, uint32_t name_id,
                                 uint32_t caller_epoch, uint32_t *out_version) {
    /* Scan the ring for the best match: live, epoch <= caller_epoch,
     * maximum epoch value.  MARCH_MAX_LIVE_VERSIONS iterations, no lock. */
    int    best_idx   = -1;
    uint32_t best_ep = 0;
    uint32_t cur = atomic_load_explicit(&s->current, memory_order_acquire);
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++) {
        /* Acquire-load `live`: same publication gate as march_dispatch_enter, so
           a slot's epoch/fn_ptr are only read once the publishing release-store
           of `live` is visible. */
        if (!atomic_load_explicit(&s->ring[i].live, memory_order_acquire)) continue;
        uint32_t ep = atomic_load_explicit(&s->ring[i].epoch, memory_order_relaxed);
        /* Equal epochs (epoch-less publishes all carry 0): the current
           version wins, so an epoch-less redeploy behaves as it always did. */
        if (ep <= caller_epoch
                && (best_idx < 0 || ep > best_ep || (ep == best_ep && i == cur))) {
            best_idx = (int)i;
            best_ep  = ep;
        }
    }
    if (best_idx < 0)
        return march_dispatch_enter(name_id, out_version);  /* no match: use current */

    uint32_t v = (uint32_t)best_idx;
    /* Pin, then re-validate (mirror of march_dispatch_enter, including the
       seq_cst Dekker pairing with the reclaimer): a concurrent reclaim that
       retired this slot means we must back out and fall back. */
    atomic_fetch_add_explicit(&s->ring[v].refs, 1, memory_order_seq_cst);
    /* ...and the slot must still hold the version it was SELECTED by: a
       reclaim can retire it, restage it with a newer epoch and commit it
       between the scan and the pin, and `live` alone would then accept the
       new occupant -- code from after the caller's epoch (the ABA twin of
       #551).  Epochs only grow, so an unchanged epoch is the same version.
       Unreachable for a caller that pins its epoch (the reclaim condition
       keeps the selected version), which every compiled unit does; this
       keeps enter_gen correct without that argument. */
    if (!atomic_load_explicit(&s->ring[v].live, memory_order_seq_cst)
            || atomic_load_explicit(&s->ring[v].epoch, memory_order_relaxed) != best_ep) {
        atomic_fetch_sub_explicit(&s->ring[v].refs, 1, memory_order_acq_rel);
        if (out_version) *out_version = 0;
        return NULL;
    }
    { /* R8: one relaxed load of a word on the line `current` is on, and a
         never-taken branch while no trace session watches this slot. */
        uint32_t tm = atomic_load_explicit(&s->traced, memory_order_relaxed);
        if (__builtin_expect(tm != 0, 0))
            return enter_traced(s, name_id, v, tm, best_ep, out_version);
    }
    if (out_version) *out_version = v;
    return s->ring[v].fn_ptr;
}

/* Not a base id: a grown slot, or out of range. */
__attribute__((noinline)) static void *enter_gen_other(uint32_t name_id,
                                                       uint32_t caller_epoch,
                                                       uint32_t *out_version) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) {
        if (out_version) *out_version = 0;
        return NULL;
    }
    return enter_gen_in(s, name_id, caller_epoch, out_version);
}

/* Phase 9: epoch-aware enter.
 * Find the newest live slot whose epoch <= caller_epoch.
 * If caller_epoch == 0 or no such slot, fall back to march_dispatch_enter. */
void *march_dispatch_enter_gen(uint32_t name_id, uint32_t caller_epoch,
                               uint32_t *out_version) {
    if (caller_epoch == 0)
        return march_dispatch_enter(name_id, out_version);
    /* Acquire the publication gate (see march_dispatch_enter); a non-base id
       tail-calls the cold path, as there. */
    MarchDispatchSlot *s = base_slot_at(name_id);
    if (__builtin_expect(!s, 0))
        return enter_gen_other(name_id, caller_epoch, out_version);
    return enter_gen_in(s, name_id, caller_epoch, out_version);
}


/* ── The unified epoch model (see march_dispatch.h) ─────────────────────── */

/* Entry word: epoch in the high 32 bits, pinned-unit count in the low 32.
 * One atomic word per entry, so "is this entry still epoch E" and "take a
 * pin" are a single CAS. */
static inline uint32_t pin_epoch(uint64_t w) { return (uint32_t)(w >> 32); }
static inline uint32_t pin_count(uint64_t w) { return (uint32_t)w; }
static inline uint64_t pin_word(uint32_t e, uint32_t c) {
    return ((uint64_t)e << 32) | (uint64_t)c;
}

static _Atomic(uint64_t) g_epoch_pins[MARCH_EPOCH_PIN_SLOTS] = {
    ((uint64_t)MARCH_EPOCH_BASE << 32) | 1u    /* the current role's pin */
};
static _Atomic(uint32_t) g_current_epoch = MARCH_EPOCH_BASE;

static _Atomic int g_main_reservation;
void march_dispatch_reserve_main(void) {
    if (!atomic_exchange_explicit(&g_main_reservation, 1, memory_order_acq_rel)
            && march_epoch_pin(MARCH_EPOCH_BASE) != 0) {
        fputs("march: baseline main epoch retired before startup replay\n", stderr);
        abort();
    }
}
void march_dispatch_release_main_reservation(void) {
    if (atomic_exchange_explicit(&g_main_reservation, 0, memory_order_acq_rel))
        march_epoch_unpin(MARCH_EPOCH_BASE);
}

uint32_t march_epoch_current(void) {
    return atomic_load_explicit(&g_current_epoch, memory_order_acquire);
}

uint32_t march_epoch_next(uint32_t requested) {
    uint32_t cur = march_epoch_current();
    return requested > cur ? requested : cur + 1;
}

int march_epoch_pin(uint32_t epoch) {
    if (!epoch) return -1;
    for (int i = 0; i < MARCH_EPOCH_PIN_SLOTS; i++) {
        uint64_t w = atomic_load_explicit(&g_epoch_pins[i], memory_order_acquire);
        while (pin_epoch(w) == epoch && pin_count(w) > 0) {
            if (atomic_compare_exchange_weak_explicit(
                    &g_epoch_pins[i], &w, w + 1,
                    memory_order_seq_cst, memory_order_acquire))
                return 0;
        }
    }
    return -1;
}

void march_epoch_unpin(uint32_t epoch) {
    if (!epoch) return;
    for (int i = 0; i < MARCH_EPOCH_PIN_SLOTS; i++) {
        uint64_t w = atomic_load_explicit(&g_epoch_pins[i], memory_order_acquire);
        while (pin_epoch(w) == epoch && pin_count(w) > 0) {
            if (atomic_compare_exchange_weak_explicit(
                    &g_epoch_pins[i], &w, w - 1,
                    memory_order_seq_cst, memory_order_acquire))
                return;
        }
    }
    fprintf(stderr, "march: epoch %u unpinned more times than pinned\n", epoch);
}

int64_t march_epoch_pins(uint32_t epoch) {
    for (int i = 0; i < MARCH_EPOCH_PIN_SLOTS; i++) {
        uint64_t w = atomic_load_explicit(&g_epoch_pins[i], memory_order_acquire);
        if (pin_epoch(w) == epoch && pin_count(w) > 0) return pin_count(w);
    }
    return 0;
}

int march_epoch_reserve(uint32_t epoch) {
    if (!epoch) return -1;
    for (int i = 0; i < MARCH_EPOCH_PIN_SLOTS; i++) {
        uint64_t w = atomic_load_explicit(&g_epoch_pins[i], memory_order_acquire);
        /* count 0: no holder, so no march_epoch_pin can race this CAS into a
           win (it requires count > 0). */
        if (pin_count(w) == 0
                && atomic_compare_exchange_strong_explicit(
                       &g_epoch_pins[i], &w, pin_word(epoch, 1),
                       memory_order_seq_cst, memory_order_acquire))
            return 0;
    }
    return -1;
}

/* STRONG in march_scheduler.c; weak for the standalone dispatch tests. */
__attribute__((weak)) void march_sched_hosts_drop_pins(void) { }

void march_epoch_advance(uint32_t epoch) {
    uint32_t old = atomic_exchange_explicit(&g_current_epoch, epoch,
                                            memory_order_seq_cst);
    if (old != epoch) march_epoch_unpin(old);
    if (old != epoch) march_sched_hosts_drop_pins();
}

int march_epoch_pin_table(uint32_t *epochs, int64_t *counts, int max) {
    int n = 0;
    for (int i = 0; i < MARCH_EPOCH_PIN_SLOTS && n < max; i++) {
        uint64_t w = atomic_load_explicit(&g_epoch_pins[i], memory_order_acquire);
        if (pin_count(w) == 0) continue;
        epochs[n] = pin_epoch(w);
        counts[n] = pin_count(w);
        n++;
    }
    return n;
}

int march_epoch_pinned_in(uint32_t lo, uint32_t hi) {
    for (int i = 0; i < MARCH_EPOCH_PIN_SLOTS; i++) {
        uint64_t w = atomic_load_explicit(&g_epoch_pins[i], memory_order_seq_cst);
        if (pin_count(w) == 0) continue;
        uint32_t e = pin_epoch(w);
        if (e >= lo && (hi == UINT32_MAX || e < hi)) return 1;
    }
    return 0;
}

void march_epoch_reset_for_test(void) {
    for (int i = 0; i < MARCH_EPOCH_PIN_SLOTS; i++)
        atomic_store_explicit(&g_epoch_pins[i], 0, memory_order_seq_cst);
    atomic_store_explicit(&g_epoch_pins[0], pin_word(MARCH_EPOCH_BASE, 1),
                          memory_order_seq_cst);
    atomic_store_explicit(&g_current_epoch, MARCH_EPOCH_BASE,
                          memory_order_seq_cst);
}

/* The running proc's code epoch.  The STRONG definition is in
 * march_scheduler.c; this WEAK one (0 = no proc, follow current) lets the
 * dispatch table link on its own (test/test_dispatch.c) -- the same weak
 * discipline as march_signal_drain in march_scheduler.c. */
__attribute__((weak)) uint32_t march_sched_current_epoch(void) { return 0; }
__attribute__((weak)) uint32_t march_sched_work_epoch(void) { return 0; }

/* Heap nodes, rather than pointers into C frames: longjmp and task reaping
 * may run after those stack frames have ceased to exist. */
typedef struct march_code_frame {
    struct march_code_frame *previous;
    uint32_t epoch, slot, version;
    /* Fresh work (march_work_fresh_enter): the newest epoch this frame's
     * boundary calls may be promoted to, or 0.  Pinned while the frame lives. */
    uint32_t fresh;
    int dispatch;
    void *owned_closure;
    uint32_t owned_closure_refs;
} march_code_frame;
static _Thread_local void *foreign_frames;
__attribute__((weak)) void **march_sched_frame_slot(void) { return &foreign_frames; }

void *march_frame_mark(void) { return *march_sched_frame_slot(); }
uint32_t march_frame_epoch(void) {
    march_code_frame *f = march_frame_mark();
    return f ? f->epoch : 0;
}
void march_frame_enter(uint32_t epoch) {
    void **head = march_sched_frame_slot();
    if (!epoch) epoch = march_sched_current_epoch();
    if (!epoch) {
        do { epoch = march_epoch_current(); } while (march_epoch_pin(epoch) != 0);
    } else if (march_epoch_pin(epoch) != 0) {
        fputs("march: cannot enter retired code epoch\n", stderr);
        abort();
    }
    march_code_frame *f = calloc(1, sizeof(*f));
    if (!f) abort();
    f->previous = *head;
    f->epoch = epoch;
    *head = f;
}
__attribute__((weak)) void march_frame_drop_closure(void *closure) { (void)closure; }
void march_frame_own_closure(void *closure) {
    if (!closure) return;
    march_code_frame *f = march_frame_mark();
    if (!f || (f->owned_closure && f->owned_closure != closure)) abort();
    f->owned_closure = closure;
    f->owned_closure_refs++;
}
void march_frame_disown_closure(void *closure) {
    march_code_frame *f = march_frame_mark();
    if (closure && f && f->owned_closure == closure && f->owned_closure_refs > 0
            && --f->owned_closure_refs == 0)
        f->owned_closure = NULL;
}
static void frame_pop(void **head) {
    march_code_frame *f = *head;
    if (!f) return;
    /* Cleanup executes under this frame's routing epoch too. Clear owned
     * resources first so a destructor that unwinds cannot release twice. */
    void *closure = f->owned_closure;
    uint32_t refs = f->owned_closure_refs;
    f->owned_closure = NULL;
    f->owned_closure_refs = 0;
    for (uint32_t i = 0; i < refs; i++) march_frame_drop_closure(closure);
    *head = f->previous;
    if (f->dispatch) {
        MarchDispatchSlot *s = slot_at(f->slot);
        if (s)
            atomic_fetch_sub_explicit(&s->ring[f->version].refs,
                                      1, memory_order_acq_rel);
    }
    march_epoch_unpin(f->epoch);
    if (f->fresh) march_epoch_unpin(f->fresh);
    free(f);
}
void march_frame_leave(void) { frame_pop(march_sched_frame_slot()); }

/* Carry an enclosing fresh-work promotion into a nested frame [f] whose code
 * is older than it.  The outer frame holds a pin on outer->fresh, so this pin
 * cannot fail. */
static void frame_inherit_fresh(march_code_frame *f, march_code_frame *outer) {
    if (!outer || !outer->fresh || outer->fresh <= f->epoch) return;
    if (march_epoch_pin(outer->fresh) != 0) return;
    f->fresh = outer->fresh;
}

void march_frame_enter_closure(uint32_t epoch) {
    march_code_frame *outer = march_frame_mark();
    march_frame_enter(epoch);
    frame_inherit_fresh(march_frame_mark(), outer);
}

int march_work_fresh_enter(void) {
    /* Plain builds have no dispatch slots: nothing to promote, no frame. */
    if (atomic_load_explicit(&g_base_count, memory_order_acquire) == 0) return 0;
    march_frame_enter(0);
    march_code_frame *f = march_frame_mark();
    uint32_t cur;
    do { cur = march_epoch_current(); } while (march_epoch_pin(cur) != 0);
    /* Kept even when equal to f->epoch (a foreign thread enters current):
     * closures entered below run older epochs and inherit it from here. */
    f->fresh = cur;
    return 1;
}

/* Fresh work: [*fn]/[*version] were selected at the frame's own epoch.  If the
 * version the fresh epoch selects has the same ABI, switch to it and move the
 * frame to the fresh epoch; its code then runs exactly as a new request's
 * would.  An ABI change keeps the old version (and keeps checking nested calls
 * one by one), so old code never passes arguments to an incompatible callee. */
static void frame_promote(march_code_frame *f, uint32_t name_id,
                          void **fn, uint32_t *version) {
    uint32_t fresh = f->fresh;
    if (!fresh || fresh <= f->epoch) return;
    uint32_t v2;
    void *fn2 = march_dispatch_enter_gen(name_id, fresh, &v2);
    if (!fn2) return;
    MarchDispatchSlot *slot = slot_at(name_id);   /* non-NULL: enter_gen succeeded */
    const char *old_sig = slot->ring[*version].sig_hash;
    const char *new_sig = slot->ring[v2].sig_hash;
    int same = v2 == *version
        || (old_sig[0] && new_sig[0] && strcmp(old_sig, new_sig) == 0);
    if (!same) { march_dispatch_leave(name_id, v2); return; }
    /* f->fresh already holds a pin on [fresh], so this one cannot fail. */
    if (march_epoch_pin(fresh) != 0) { march_dispatch_leave(name_id, v2); return; }
    march_dispatch_leave(name_id, *version);
    march_epoch_unpin(f->epoch);
    f->epoch = fresh;
    *fn = fn2;
    *version = v2;
}
void march_frame_unwind(void *mark) {
    void **head = march_sched_frame_slot();
    while (*head != mark) {
        if (!*head) { fputs("march: invalid code frame watermark\n", stderr); abort(); }
        frame_pop(head);
    }
}
void march_frame_clear(void **head) { while (*head) frame_pop(head); }
static void frame_dispatch_leave(uint32_t slot, uint32_t version) {
    march_code_frame *f = march_frame_mark();
    if (f && f->dispatch && f->slot == slot && f->version == version) {
        f->dispatch = 0; /* the public leave releases the direct ref */
        march_frame_leave();
    }
}
void *march_dispatch_enter_unit(uint32_t name_id, uint32_t *out_version) {
    march_code_frame *outer = march_frame_mark();
    march_frame_enter(0);
    march_code_frame *f = march_frame_mark();
    frame_inherit_fresh(f, outer);
    uint32_t version;
    void *fn = march_dispatch_enter_gen(name_id, f->epoch, &version);
    if (fn) frame_promote(f, name_id, &fn, &version);
    if (out_version) *out_version = version;
    if (!fn) { march_frame_leave(); return NULL; }
    f->dispatch = 1;
    f->slot = name_id;
    f->version = version;
    return fn;
}

void *march_dispatch_enter_work_compatible(uint32_t name_id,
                                          const char *expected_sig_hash,
                                          uint32_t *out_version) {
    uint32_t epoch = march_sched_work_epoch();
    if (!epoch || !expected_sig_hash || !expected_sig_hash[0]) return NULL;
    /* The proc pins this epoch; retain it for the adapter even when an
     * enclosing saved closure is running under an older epoch. */
    march_frame_enter(epoch);
    march_code_frame *f = march_frame_mark();
    uint32_t version;
    void *fn = march_dispatch_enter_gen(name_id, epoch, &version);
    if (!fn) { march_frame_leave(); return NULL; }
    /* The acquired reference prevents reuse of the ABI fields while checked. */
    if (strcmp(slot_at(name_id)->ring[version].sig_hash, expected_sig_hash) != 0) {
        march_dispatch_leave(name_id, version);
        march_frame_leave();
        return NULL;
    }
    f->dispatch = 1; f->slot = name_id; f->version = version;
    if (out_version) *out_version = version;
    return fn;
}

void *march_dispatch_enter_version_frame(uint32_t id, uint32_t version,
                                         uint32_t *out_version) {
    void *fn = march_dispatch_enter_version(id, version, out_version);
    if (!fn) return NULL;
    uint32_t epoch = march_dispatch_epoch(id, version);
    /* Old-format messages may outlive the epoch. If its dependencies are
     * already retired, report unavailable so the mailbox policy drops it. */
    if (epoch && march_epoch_pin(epoch) != 0) {
        atomic_fetch_sub_explicit(&slot_at(id)->ring[version].refs, 1, memory_order_acq_rel);
        return NULL;
    }
    march_frame_enter(epoch);
    if (epoch) march_epoch_unpin(epoch);
    march_code_frame *f = march_frame_mark();
    f->dispatch = 1; f->slot = id; f->version = version;
    return fn;
}

void march_dispatch_set_msg_schema_epoch(uint32_t name_id, uint32_t epoch) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return;
    atomic_store_explicit(&s->msg_schema_epoch, epoch, memory_order_release);
}

uint32_t march_dispatch_msg_schema_epoch(uint32_t name_id) {
    MarchDispatchSlot *s = slot_at(name_id);
    if (!s) return 0;
    return atomic_load_explicit(&s->msg_schema_epoch, memory_order_acquire);
}

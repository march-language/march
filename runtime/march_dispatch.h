/* march_dispatch.h — Hot Code Reload versioned dispatch table (HCR Phase 2/4/7).
 *
 * A dense array of dispatch slots, indexed by NAME_ID (see
 * lib/tir/hot_reload.ml Name_table). Each slot holds a small ring of code
 * versions, each tagged by its impl_hash and a refcount of callers currently
 * executing it. A boundary->boundary call emitted by Llvm_emit does:
 *
 *     uint32_t v;
 *     fn  = march_dispatch_enter(NAME_ID, &v);   // pin the active version
 *     r   = fn(args);
 *     march_dispatch_leave(NAME_ID, v);          // unpin THAT version
 *
 * Publishing a new version (initial load or a hot reload) advances the slot's
 * "current" pointer; in-flight callers stay pinned to the version they entered.
 * See specs/hot-code-reload.md Part 3.
 *
 * Phase 4 additions:
 *   - sig_hash per version (for ABI compatibility checking)
 *   - baseline_impl_hash per slot (for crash-restart drift detection)
 *   - id→name reverse lookup array (for VERSIONS and ABI_QUERY responses)
 *   - march_dispatch_sig_hash(), march_dispatch_baseline_hash(), march_dispatch_id_to_name()
 *
 * Phase 7 additions:
 *   - activated_at_ms and signer_hex per slot (for VERSIONS_DETAIL and audit log)
 *   - march_dispatch_set_activation(), march_dispatch_activated_at(), march_dispatch_signer_hex()
 */
#ifndef MARCH_DISPATCH_H
#define MARCH_DISPATCH_H

#include <stdint.h>
#include <stddef.h>

/* Live code versions per slot (D13/D32): three, so one drain can overlap the
 * next deploy.  A publish that finds no free or reclaimable ring version does
 * not fail silently: the reload server queues the activation and answers WAIT
 * (see march_dispatch_can_stage and specs/plans/2026-09-21-distributed-
 * authority-and-deploys-plan.md, II.4.2). */
#ifndef MARCH_MAX_LIVE_VERSIONS
#define MARCH_MAX_LIVE_VERSIONS 3
#endif

/* Version kind: native code vs interpreter trampoline (Model A, later phase). */
enum { MARCH_NATIVE = 0, MARCH_TRAMPOLINE = 1 };

/* Allocate the global table with [n_slots] slots (idempotent: re-init frees
 * any prior table first). */
void march_dispatch_init(uint32_t n_slots);
void march_dispatch_shutdown(void);
/* Generated startup reserves the baseline entry before persisted replay;
 * spawning main transfers this reservation to the proc's lifetime pin. */
void march_dispatch_reserve_main(void);
void march_dispatch_release_main_reservation(void);

/* Publish [fn_ptr] as the new current version of slot [name_id].
 * [sig_hash] is the ABI signature hash (64 hex chars); stored per-version for
 * the sig_hash compatibility gate in forge deploy hot.
 * Returns the ring index used, or -1 if [name_id] is out of range or no
 * free or reclaimable ring slot exists (see the reclaim condition under
 * "The unified epoch model" below).  The version gets ring epoch 0, the
 * baseline's; the reload server stages epoch-tagged versions instead. */
int march_dispatch_publish(uint32_t name_id, void *fn_ptr,
                           const char *impl_hash, const char *sig_hash,
                           uint8_t kind);

/* Pin the current version of [name_id]; return its fn_ptr and write the pinned
 * ring index to *out_version, so a later leave targets the same version even if
 * a concurrent publish advances "current". Returns NULL if out of range. */
void *march_dispatch_enter(uint32_t name_id, uint32_t *out_version);

/* Pin one SPECIFIC ring version of [name_id] (not "current"), for a caller
 * that must keep running an older version after a newer one is published:
 * a hot-reload actor stays on the code its state layout belongs to until it
 * reaches its migrate marker (march_actor_publish_migrating).  Returns NULL,
 * pinning nothing, if the version is out of range or not live. */
void *march_dispatch_enter_version(uint32_t name_id, uint32_t version,
                                   uint32_t *out_version);

/* Runtime migration callback: explicit version, with its routing epoch and
 * direct ref owned by the unwindable frame stack. */
void *march_dispatch_enter_version_frame(uint32_t name_id, uint32_t version,
                                         uint32_t *out_version);

/* Unpin a version previously returned by enter. */
void march_dispatch_leave(uint32_t name_id, uint32_t version);
/* Pair enter_unit/enter_version_frame with this, never the raw leave. */
void march_dispatch_leave_unit(uint32_t name_id, uint32_t version);

/* Introspection (tests / tooling / reload server). */
uint32_t    march_dispatch_current(uint32_t name_id);
void march_dispatch_set_on_stop(uint32_t name_id, uint32_t version, void (*fn)(void *));
void march_dispatch_set_initial_on_stop(uint32_t name_id, void (*fn)(void *));
void (*march_dispatch_on_stop(uint32_t name_id, uint32_t version))(void *);
int march_dispatch_has_on_stop(uint32_t name_id);
uint64_t    march_dispatch_refs(uint32_t name_id, uint32_t version);
const char *march_dispatch_impl_hash(uint32_t name_id, uint32_t version);
const char *march_dispatch_sig_hash(uint32_t name_id, uint32_t version);
const char *march_dispatch_baseline_hash(uint32_t name_id);  /* Phase 4 */
const char *march_dispatch_id_to_name(uint32_t name_id);     /* Phase 4 */

/* Ids in use, including the sentinel slot: 4 after march_dispatch_init(4).
 * base_count is the number of ids the binary was built with (fixed by init);
 * count also includes every id reserved since (march_dispatch_reserve_slot),
 * published or not. */
uint32_t march_dispatch_count(void);
uint32_t march_dispatch_base_count(void);

/* ── Runtime slot registration: the table grows ─────────────────────────────
 * Ids below base_count live in the array init allocated.  Ids from
 * base_count up live in chunks of MARCH_DISPATCH_CHUNK_SLOTS slots, calloc'd
 * on demand and never moved or freed until shutdown, so a slot pointer (and
 * its name) stays valid while the table grows.  Readers on any thread need no
 * lock; every accessor below follows the same rules as for a base slot.
 *
 * WRITERS (ensure_capacity, reserve_slot, publish_name, and staging into a
 * reserved slot) must be serialised by the caller: the reload server holds
 * g_req_lock (march_reload.c) around every call.  Registration order (D3):
 * ensure_capacity, then reserve_slot, then stage + commit the first version,
 * then publish_name -- so a name is never findable before its slot holds a
 * version. */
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
/* Give a reserved slot its name (copied) and make it findable by name.
 * Ignores a base id and an already-named slot.  Called after the slot's
 * first version is committed, where an activation can no longer fail (D3),
 * so an allocation failure here (the copy or the name entry) prints one line
 * to stderr and aborts: a fail-stop, never a half-published name. */
void     march_dispatch_publish_name(uint32_t id, const char *name);
/* Store [name]'s id into [cell] if the name is known; else leave it. */
void     march_dispatch_resolve_cell(const char *name, _Atomic(uint32_t) *cell);
/* sizeof one slot, for capacity reporting and the test's size bound. */
size_t   march_dispatch_slot_bytes(void);
/* Lower the total-id limit (count may not pass it); 0 restores
 * MARCH_DISPATCH_MAX_SLOTS.  march_dispatch_init applies the test-only
 * environment variable MARCH_TEST_DISPATCH_MAX_SLOTS the same way. */
void     march_dispatch_set_max_slots_for_test(uint32_t max);
/* The total-id limit in force (MARCH_DISPATCH_MAX_SLOTS unless lowered):
 * count never passes it.  Read by the reload server's SLOTS and
 * ERR slot_limit answers (writer side, under g_req_lock). */
uint32_t march_dispatch_max_slots(void);

/* Phase 7: per-slot activation metadata for VERSIONS_DETAIL. */
void        march_dispatch_set_activation(uint32_t name_id, long long ts_ms,
                                          const char *signer_hex);
long long   march_dispatch_activated_at(uint32_t name_id);
const char *march_dispatch_signer_hex(uint32_t name_id);

/* Name registry: maps function name strings → dispatch slot IDs.
 * Populated at startup by @main alongside march_dispatch_publish (register_name
 * keeps the caller's string: rodata; base ids only, any other id is ignored),
 * and later by march_dispatch_publish_name (copies it).  Lookups are lock-free on any thread; writers are serialised
 * (startup, or under g_req_lock). */
void march_dispatch_register_name(uint32_t id, const char *name);
int  march_dispatch_name_to_id(const char *name, uint32_t *out_id);

/* Phase 8: per-slot caller-set for coordinated upgrade gate.
 * set_callers stores a comma-separated caller-name string (strdup'd internally).
 * Pass NULL or "" to clear. callers() returns NULL when no callers are stored. */
void        march_dispatch_set_callers(uint32_t name_id, const char *callers_str);
const char *march_dispatch_callers(uint32_t name_id);

/* Store the dlopen handle associated with a ring slot so the dispatch table
 * can let go of it when the slot is reclaimed (it is retained, never
 * dlclose'd: march_dispatch_retain_image).  Call after a
 * successful march_dispatch_publish / march_dispatch_publish_epoch.
 * Baseline slots (main binary) never call this; their handle stays NULL. */
void march_dispatch_set_handle(uint32_t name_id, uint32_t version, void *handle);

/* Test seam: when hook is non-NULL, reclaiming a ring slot calls hook(handle)
 * INSTEAD of retiring it.  Lets a unit test observe the exact moment a
 * handle is released without loading real shared objects.  NULL restores the
 * default.  Not for production use. */
void march_dispatch_set_close_hook(void (*hook)(void *handle));

/* A patch image is never dlclose'd: a reclaimed version's closures, statics
 * and closure-drop table entries can still point into it.  retain_image is
 * where a handle the runtime lets go of ends up (it stays mapped until the
 * process exits); retained_images counts them (one per handle reference,
 * i.e. per (deploy, slot)). */
void     march_dispatch_retain_image(void *handle);
uint64_t march_dispatch_retained_images(void);

/* Distinct patch images committed since start, replay included (the reload
 * server's SLOTS images:).  note_image is called once per successful
 * activation for each distinct handle it committed; a handle noted before
 * is not counted again.  Writers serialised by the reload server. */
void     march_dispatch_note_image(void *handle);
uint64_t march_dispatch_mapped_images(void);

/* Phase 9: epoch-tagged dispatch.
 *
 * Each MarchFnVersion now carries a uint32_t epoch (0 = pre-Phase-9 / no epoch).
 * The epoch is assigned by the reload server at ACTIVATE time and stamped into
 * the deployed .so via __march_init(epoch).  Boundary call sites in .so files
 * read the per-.so __march_hcr_epoch cell (set by __march_init) and pass it to
 * march_dispatch_enter_gen so they always call the newest compatible version.
 *
 * march_dispatch_publish_epoch — same as march_dispatch_publish but also sets
 *   ring[idx].epoch = epoch.  Use this when the epoch is known (ACTIVATE with
 *   an "epoch:<N>" field).  The plain march_dispatch_publish leaves epoch = 0.
 *
 * march_dispatch_enter_gen — epoch-aware enter.
 *   Scans both ring slots; returns the fn_ptr from the newest live slot whose
 *   epoch <= caller_epoch.  Falls back to the current slot when caller_epoch == 0
 *   or no slot matches (backward-compat with pre-Phase-9 code).
 *
 * march_dispatch_epoch — read the epoch of a specific ring slot version.
 *   Returns 0 if name_id or version is out of range.
 *   Used by VERSIONS_DETAIL to include the epoch in the server response. */
int      march_dispatch_publish_epoch(uint32_t name_id, void *fn_ptr,
                                      const char *impl_hash, const char *sig_hash,
                                      uint8_t kind, uint32_t epoch);
void    *march_dispatch_enter_gen(uint32_t name_id, uint32_t caller_epoch,
                                  uint32_t *out_version);
uint32_t march_dispatch_epoch(uint32_t name_id, uint32_t version);

/* A slot registered at runtime (D4) stages its first version at ring epoch
 * 0, so it serves every epoch older than its next version, as a base slot's
 * baseline does; the deploy epoch that registered it is kept as born_epoch.
 * born_epoch is 0 for a base slot.  display_epoch is the epoch to report for
 * a version (status, snapshot, SOURCE, trace hits): its ring epoch, or the
 * slot's born_epoch for a born slot's LIVE epoch-0 version, so no view shows
 * 0 (an empty or reclaimed ring index reports its ring epoch). */
void     march_dispatch_set_born_epoch(uint32_t id, uint32_t epoch);
uint32_t march_dispatch_born_epoch(uint32_t id);
uint32_t march_dispatch_display_epoch(uint32_t id, uint32_t version);

/* ── The unified epoch model (D12, D32, D33; plan II.4.1-II.4.2) ─────────
 *
 * Every unit of work (a proc: actor, task, session party) carries a code
 * epoch, march_proc.code_epoch.  A boundary call resolves against it:
 * march_dispatch_enter_unit picks the newest live version whose epoch is at or
 * before the running frame's routing epoch, inherited from its caller or
 * proc. The compiled main pins its entry epoch too: an indefinitely running
 * old frame can intentionally block retirement, never cross to a newer ABI.
 *
 * Epoch numbering.  g_current_epoch starts at MARCH_EPOCH_BASE (1): every proc
 * spawned before the first deploy is pinned to it, and baseline versions carry
 * ring epoch 0, which is <= 1.  A deploy gets a runtime epoch strictly above
 * the current one (march_epoch_next), so two activations never share an epoch
 * even when a client reuses the server's GET_EPOCH value.
 *
 * Pins (D32).  A small table of MARCH_EPOCH_PIN_SLOTS entries counts the units
 * pinned to each epoch, separately from a version's per-call `refs`.  Every
 * pin has a live holder: a frame, closure, proc (taken at spawn, moved when an actor advances,
 * dropped at the reap), a queued marker (moved to the actor that consumes it),
 * or the "current" role itself (the current epoch always holds one pin, so a
 * spawn that reads g_current_epoch can always pin it).  An entry whose count is
 * 0 has no holder, so nothing but march_epoch_reserve can revive it.
 *
 * Reclaim condition (II.4.2, per slot): ring version V with epoch e is
 * reclaimable iff refs == 0 and no pinned epoch E satisfies e <= E < e_next,
 * where e_next is the epoch of the next newer live version in the same slot
 * (infinity for the newest).  A unit pinned to epoch 5 calling a function last
 * changed at epoch 2 resolves to the epoch-2 version, so that version is in use
 * although epoch 2 itself may have no pins. */

#define MARCH_EPOCH_BASE      1u
#define MARCH_EPOCH_PIN_SLOTS 8

/* Pin the ring version the running proc's epoch selects (see above).  The
 * base binary and every .so call this at a boundary call. */
void    *march_dispatch_enter_unit(uint32_t name_id, uint32_t *out_version);
/* Generated service adapters may enter their request's epoch only when the
 * complete ABI (including captured nominal layouts) matches. NULL leaves the
 * frame stack unchanged. Never falls through to global latest. */
void *march_dispatch_enter_work_compatible(uint32_t name_id,
                                          const char *expected_sig_hash,
                                          uint32_t *out_version);

/* Frame context. An explicit epoch must already have a live holder. Zero
 * inherits the enclosing frame/proc, or pins current on a foreign thread.
 * A watermark survives longjmp; unwind releases nested dispatch refs too. */
void march_frame_enter(uint32_t epoch);
void march_frame_leave(void);
/* A closure's apply frame: march_frame_enter(epoch), keeping any enclosing
 * fresh-work promotion (march_work_fresh_enter). */
void march_frame_enter_closure(uint32_t epoch);
/* Fresh work.  Long-lived servers call one boot-time closure per request
 * (HttpServer's pipeline), and a closure runs the code of the epoch that
 * created it, so a deploy would never reach request handling.  This pushes a
 * frame that marks what runs inside it as new work: each boundary call made
 * under it goes to the version the newest epoch selects when that version's
 * ABI (sig_hash) equals the one the caller was built against, and stays on
 * the caller's version otherwise.  Closures entered inside inherit it.
 * Returns 1 if it pushed a frame (pair with march_frame_leave), 0 in a build
 * without dispatch slots. */
int march_work_fresh_enter(void);
/* Apply wrappers transfer their callee-owned environment reference here
 * until the compiler emits its normal release. Unwind releases it once. */
void march_frame_own_closure(void *closure);
void march_frame_disown_closure(void *closure);
void *march_frame_mark(void);
void march_frame_unwind(void *mark);
void march_frame_clear(void **head);
uint32_t march_frame_epoch(void);
void **march_sched_frame_slot(void);

uint32_t march_epoch_current(void);
/* The runtime epoch for an activation the client tagged [requested]:
 * max(requested, current + 1). */
uint32_t march_epoch_next(uint32_t requested);
/* Take one pin on [epoch] if it has a live entry (count > 0).  0 on success,
 * -1 if the epoch has no holder (the caller picks another epoch). */
int      march_epoch_pin(uint32_t epoch);
void     march_epoch_unpin(uint32_t epoch);
/* Pinned units of [epoch] (0 if it has no entry). */
int64_t  march_epoch_pins(uint32_t epoch);
/* Allocate an entry for a NEW epoch with count 1 (the activation's "current"
 * role pin, taken before any marker is sent).  -1 if all entries are in use:
 * the activation waits. */
int      march_epoch_reserve(uint32_t epoch);
/* Make [epoch] current and drop the previous current's role pin.  [epoch]
 * must already be reserved. */
void     march_epoch_advance(uint32_t epoch);
/* Snapshot of the pin table (entries with count > 0), for PINS.  Returns the
 * number written (<= max). */
int      march_epoch_pin_table(uint32_t *epochs, int64_t *counts, int max);
/* 1 iff some pinned epoch E satisfies lo <= E < hi (hi == UINT32_MAX: no upper
 * bound).  The reclaim condition's pin scan. */
int      march_epoch_pinned_in(uint32_t lo, uint32_t hi);
/* Tests only: reset to a fresh process's state (current = MARCH_EPOCH_BASE,
 * one role pin). */
void     march_epoch_reset_for_test(void);

/* Staged activation (II.4.6 step 1 and 3).  stage writes a version into a free
 * or reclaimable ring slot with live = 0 and returns its index (-1: nothing
 * reclaimable, the activation must wait); readers cannot select it.  commit
 * makes it live and current; unstage discards a staged version. */
int  march_dispatch_stage(uint32_t name_id, void *fn_ptr,
                          const char *impl_hash, const char *sig_hash,
                          uint8_t kind, uint32_t epoch);
void march_dispatch_commit(uint32_t name_id, uint32_t version);
void march_dispatch_unstage(uint32_t name_id, uint32_t version);
/* 1 iff a stage into [name_id] would find a ring slot now (no side effects).
 * The reload server checks every slot of a batch before staging any. */
int  march_dispatch_can_stage(uint32_t name_id);
/* Mark a ring version as carrying a migration (its .so holds a
 * migrate_state or migrate_msg an older actor has yet to run): it is then
 * also kept while ANY epoch older than its own is pinned, on top of the
 * reclaim condition.  Cleared when the version is reused. */
void march_dispatch_set_keep_for_older(uint32_t name_id, uint32_t version);
/* 1 iff ring version [version] of [name_id] is live. */
int  march_dispatch_live(uint32_t name_id, uint32_t version);

/* Per-slot message-schema epoch (D30, II.4.6): the epoch at which the actor
 * whose dispatch function is [name_id] last changed its message type.  Set by
 * an activation whose deploy changed the handler signatures; 0 = never. */
void     march_dispatch_set_msg_schema_epoch(uint32_t name_id, uint32_t epoch);
uint32_t march_dispatch_msg_schema_epoch(uint32_t name_id);

#endif /* MARCH_DISPATCH_H */

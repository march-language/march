/* test_hcr_migrate_order.c -- hot-reload actor migration under the unified
 * epoch model (specs/plans/2026-09-21-distributed-authority-and-deploys-plan.md,
 * II.4; first slice specs/progress/2026-09-21-hcr-migrate-order-and-snapshot-cap.md).
 *
 * Drives REAL actor green threads through the real receive loop
 * (actor_green_thread) and the real activation (march_hcr_activate, which
 * runtime/march_reload.c calls), with C stand-ins for the compiled
 * <Actor>_dispatch v1/v2/v3, __migrate_<Actor> and __migrate_msg_<Actor>.
 *
 * State record layouts (the tag word tells them apart):
 *   v1: [rc][tag=1][count]
 *   v2: [rc][tag=2][sentinel][count]
 * Each dispatch checks the tag before touching a field and counts a layout
 * mismatch instead of reading out of bounds, which is what compiled code
 * would do.  Message formats: v1 reads MSG_INC; a "message-type change" deploy
 * (msgs_changed) makes v2 read MSG_INC2 instead, and v2 counts an MSG_INC as a
 * format mismatch.
 *
 * Cases: queued messages run on the pinned (old) version; 2100 actors all
 * advance; the soft drain deadline forces the marker (compatible messages run
 * on the new code, old-format ones are dropped and counted); a second deploy
 * while the first drains is accepted and the actor applies both migrations
 * in order; a held proc defers its marker and newer-format messages; a
 * sender that already advanced keeps FIFO through the early advance (D30);
 * migrate_msg converts old-format messages sent after the advance; a v1
 * message two message-type changes old is converted through v2's and v3's
 * migrate_msg in turn, and dropped and counted when a link answers None or
 * is missing (H6, specs/progress/2026-11-08-hcr-chained-migrate-msg.md); a
 * DROP_NEW actor with a full mailbox at deploy time still runs its
 * pre-deploy messages on the old version (the #564 gap); the hard deadline
 * kills an actor pinned to the drained epoch; the counters report all of it;
 * a killed actor gives its pins back; no marker leaks. */
#include "march_runtime.h"
#include "march_scheduler.h"
#include "march_dispatch.h"
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/* march_runtime.c; no header declaration. */
void march_actor_set_mbox_limit(void *actor, int64_t limit, int64_t policy);

static int g_pass = 0, g_fail = 0;
#define CHECK(cond, name) \
    do { if (cond) { printf("  PASS  %s\n", name); g_pass++; } \
         else { printf("  FAIL  %s  (line %d)\n", name, __LINE__); g_fail++; } } while (0)

#define MSG_INC     ((void *)(intptr_t)3)
#define MSG_GATE    ((void *)(intptr_t)5)
#define MSG_INC2    ((void *)(intptr_t)7)    /* the v2 message format */
#define MSG_HOLD    ((void *)(intptr_t)9)    /* handler takes an epoch hold */
#define MSG_RELEASE ((void *)(intptr_t)11)   /* handler releases it */
#define MSG_SPAWN_PLAIN ((void *)(intptr_t)13) /* handler spawns a child, then sends it MSG_HOLD */
#define MSG_SPAWN_HELD  ((void *)(intptr_t)15) /* handler spawns a child held from the spawn */
#define MSG_PROBE       ((void *)(intptr_t)17) /* handler records its proc's epoch */
#define MSG_NESTED  ((void *)(intptr_t)19)   /* handler blocks in a nested receive() */
#define MSG_SPAWN   ((void *)(intptr_t)21)   /* handler spawns g_old_child on g_spawn_slot */

static _Atomic int g_gate_open;
static _Atomic long g_gate_entered;   /* handlers that reached the gate's wait */
static _Atomic uint32_t g_probe_epoch;
static _Atomic long g_holds_taken;    /* MSG_HOLDs handled */
static void *g_child;
static void *new_actor_fwd(uint32_t slot);
static void send_fwd(void *actor, void *msg);
#define SLOT_CHILD_FWD 14   /* == SLOT_CHILD below */
static _Atomic long g_v1_handled, g_v2_handled, g_v1_mismatch, g_v2_mismatch;
static _Atomic long g_migrations, g_v2_fmt_mismatch;
static _Atomic int  g_v2_new_format;   /* 1: v2 reads MSG_INC2, not MSG_INC */
static void *_Atomic g_old_child;      /* MSG_SPAWN's child */
static _Atomic uint32_t g_spawn_slot;

static long now_ms(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static int64_t *state_of(void *actor) { return (int64_t *)(uintptr_t)((int64_t *)actor)[4]; }

static int control_msg(void *msg) {
    if (msg == MSG_GATE) {
        atomic_fetch_add(&g_gate_entered, 1);
        while (!atomic_load(&g_gate_open)) march_sched_yield();
        return 1;
    }
    if (msg == MSG_HOLD)    { march_epoch_hold(); atomic_fetch_add(&g_holds_taken, 1); return 1; }
    if (msg == MSG_RELEASE) { march_epoch_release(); return 1; }
    if (msg == MSG_NESTED)  { (void)march_actor_recv(); return 1; }
    if (msg == MSG_SPAWN)   {
        void *new_actor(uint32_t slot);
        atomic_store(&g_old_child, new_actor(atomic_load(&g_spawn_slot)));
        return 1;
    }
    if (msg == MSG_PROBE)   { atomic_store(&g_probe_epoch, march_sched_current_epoch()); return 1; }
    if (msg == MSG_SPAWN_PLAIN || msg == MSG_SPAWN_HELD) {
        if (msg == MSG_SPAWN_HELD) march_sched_hold_next_spawn();
        void *c = new_actor_fwd(SLOT_CHILD_FWD);
        if (msg == MSG_SPAWN_PLAIN) send_fwd(c, MSG_HOLD);
        send_fwd(c, MSG_PROBE);
        atomic_store((_Atomic(void *) *)&g_child, c);
        return 1;
    }
    return 0;
}

static void v1_dispatch(void *actor, void *msg) {
    if (control_msg(msg)) { atomic_fetch_add(&g_v1_handled, 1); return; }
    int64_t *s = state_of(actor);
    if (s[1] != 1 || msg != MSG_INC) { atomic_fetch_add(&g_v1_mismatch, 1); return; }
    s[2] += 1;
    atomic_fetch_add(&g_v1_handled, 1);
}

static void v2_dispatch(void *actor, void *msg) {
    if (control_msg(msg)) return;
    int64_t *s = state_of(actor);
    if (s[1] != 2) { atomic_fetch_add(&g_v2_mismatch, 1); return; }
    void *want = atomic_load(&g_v2_new_format) ? MSG_INC2 : MSG_INC;
    if (msg != want) { atomic_fetch_add(&g_v2_fmt_mismatch, 1); return; }
    s[3] += 1;
    atomic_fetch_add(&g_v2_handled, 1);
}

static void *migrate_v1_v2(void *old) {
    int64_t *o = (int64_t *)old;
    int64_t *n = (int64_t *)march_alloc(32);
    n[1] = 2; n[2] = 0xBEEF; n[3] = (o[1] == 1) ? o[2] : -1000;
    atomic_fetch_add(&g_migrations, 1);
    return n;
}

/* v2 -> v2 (a later deploy that keeps the layout): count it, keep state. */
static void *migrate_v2_v2(void *old) {
    atomic_fetch_add(&g_migrations, 1);
    return old;
}

/* __migrate_msg: MSG_INC (old format) -> MSG_INC2; anything else -> None. */
static void *migrate_msg_inc(void *msg, void *none) {
    return msg == MSG_INC ? MSG_INC2 : none;
}

void *new_actor(uint32_t slot) {
    int64_t *a = (int64_t *)march_alloc(48);
    a[3] = 1;                                   /* $alive */
    uint32_t epoch = march_sched_current_epoch();
    if (!epoch) epoch = march_epoch_current();
    uint32_t version;
    void *body = march_dispatch_enter_gen(slot, epoch, &version);
    int newer = body == (void *)v2_dispatch;
    if (body) march_dispatch_leave(slot, version);
    int64_t *s = (int64_t *)march_alloc(newer ? 32 : 24);
    s[1] = newer ? 2 : 1; s[2] = newer ? 0x1234 : 0;
    if (newer) s[3] = 0;
    a[4] = (int64_t)(uintptr_t)s;
    march_actor_set_dispatch_id(a, slot, epoch);
    march_spawn(a);
    return a;
}

static void send(void *actor, void *msg) { march_decrc(march_send(actor, msg)); }

/* Park [actor] inside a v1 handler, and only return once it is THERE.  A
 * deadline armed while the gate is still queued treats the gate like any
 * other old-stamped message (dropped as old-format once the slot's message
 * type changed), which on a slow runner made a "5 dropped" check see 6. */
static void gate(void *actor) {
    long before = atomic_load(&g_gate_entered);
    send(actor, MSG_GATE);
    long end = now_ms() + 5000;
    while (atomic_load(&g_gate_entered) == before && now_ms() < end) march_sched_yield();
}
/* Take a hold in [actor], and only return once it HAS it, as gate() does.
 * After a fixed 20 ms, a busy macOS runner had not run the actor yet: the
 * activation's soft deadline then advanced it before the hold (CI job
 * 162179493474, four failures in test_held_proc_defers_marker). */
static void hold(void *actor) {
    long before = atomic_load(&g_holds_taken);
    send(actor, MSG_HOLD);
    long end = now_ms() + 5000;
    while (atomic_load(&g_holds_taken) == before && now_ms() < end) march_sched_yield();
}
static void *new_actor_fwd(uint32_t slot) { return new_actor(slot); }
static void send_fwd(void *actor, void *msg) { send(actor, msg); }

static void wait_until(_Atomic long *ctr, long want, long timeout_ms) {
    long end = now_ms() + timeout_ms;
    while (atomic_load(ctr) < want && now_ms() < end) march_sched_yield();
}

static void sleep_ms(long ms) {
    long end = now_ms() + ms;
    while (now_ms() < end) march_sched_yield();
}

static void wait_pins_zero(uint32_t epoch, long timeout_ms) {
    long end = now_ms() + timeout_ms;
    while (march_epoch_pins(epoch) != 0 && now_ms() < end) march_sched_yield();
}

enum { SLOT_ORDER = 1, SLOT_MANY, SLOT_DRAIN, SLOT_DRAIN_FMT, SLOT_BUSY,
       SLOT_HOLD, SLOT_EARLY, SLOT_CONVERT, SLOT_FULL, SLOT_HARD, SLOT_DEATH,
       SLOT_TASKS, SLOT_ORIGIN, SLOT_CHILD, SLOT_SPAWNER,
       SLOT_NESTED, SLOT_SPAWNOLD, SLOT_PLAINDEPLOY, SLOT_STOP, SLOT_STOP_CALLBACK,
       SLOT_CHAIN, SLOT_CHAIN_GAP, SLOT_BORN_KNOWN, SLOT_BORN_WAIT,
       SLOT_BORN_LIMIT, N_SLOTS };
#define N_MANY 2100   /* > the old 2048-entry snapshot cap */

static void reset(void) {
    atomic_store(&g_gate_open, 0);
    atomic_store(&g_gate_entered, 0);
    atomic_store(&g_v1_handled, 0); atomic_store(&g_v2_handled, 0);
    atomic_store(&g_v1_mismatch, 0); atomic_store(&g_v2_mismatch, 0);
    atomic_store(&g_migrations, 0); atomic_store(&g_v2_fmt_mismatch, 0);
    atomic_store(&g_v2_new_format, 0);
}

/* The activation runtime/march_reload.c performs, for one function. */
static int activate_ex(uint32_t slot, void *fn, void *(*mig)(void *),
                       int msgs_changed, void *(*mig_msg)(void *, void *),
                       int64_t soft_ms, int64_t hard_ms) {
    march_hcr_unit u = {
        .slot = slot, .fn = fn, .impl_hash = "v2", .sig_hash = NULL,
        .kind = MARCH_NATIVE, .migrate_fn = mig, .migrate_msg_fn = mig_msg,
        .state_changed = mig != NULL, .msgs_changed = msgs_changed,
        .handle = NULL, .ring_idx = -1 };
    return march_hcr_activate(&u, 1, 0, soft_ms, hard_ms, NULL);
}

static int activate(uint32_t slot, void *fn, int64_t soft_ms) {
    return activate_ex(slot, fn, migrate_v1_v2, 0, NULL, soft_ms, 0);
}

static void test_queued_messages_run_on_old_code(void) {
    printf("-- messages queued before a migrating activation --\n");
    reset();
    void *a = new_actor(SLOT_ORDER);
    gate(a);                       /* holds the actor inside v1 */
    for (int i = 0; i < 5; i++) send(a, MSG_INC);   /* queued pre-switch */
    uint32_t old_e = march_epoch_current();
    int e = activate(SLOT_ORDER, (void *)v2_dispatch, 0);
    CHECK(e > (int)old_e, "activation advanced the epoch");
    for (int i = 0; i < 5; i++) send(a, MSG_INC);   /* queued post-switch */
    atomic_store(&g_gate_open, 1);
    wait_until(&g_v2_handled, 5, 5000);
    int64_t *s = state_of(a);
    printf("     v1 handled=%ld v2 handled=%ld v1 mismatch=%ld v2 mismatch=%ld migrations=%ld\n",
           atomic_load(&g_v1_handled), atomic_load(&g_v2_handled),
           atomic_load(&g_v1_mismatch), atomic_load(&g_v2_mismatch),
           atomic_load(&g_migrations));
    CHECK(atomic_load(&g_v2_mismatch) == 0, "new code never sees an old-layout state");
    CHECK(atomic_load(&g_v1_handled) == 6, "gate + 5 pre-switch messages ran on v1");
    CHECK(atomic_load(&g_v2_handled) == 5, "5 post-switch messages ran on v2");
    CHECK(atomic_load(&g_migrations) == 1, "state migrated exactly once");
    CHECK(s[1] == 2 && s[3] == 10, "final v2 state counts all 10 increments");
}

static void test_every_actor_is_migrated(void) {
    printf("-- %d live actors (> old snapshot cap) --\n", N_MANY);
    reset();
    atomic_store(&g_gate_open, 1);
    static void *actors[N_MANY];
    for (int i = 0; i < N_MANY; i++) actors[i] = new_actor(SLOT_MANY);
    uint32_t old_e = march_epoch_current();
    CHECK(activate(SLOT_MANY, (void *)v2_dispatch, 0) > 0, "activation published");
    wait_until(&g_migrations, N_MANY, 10000);
    for (int i = 0; i < N_MANY; i++) send(actors[i], MSG_INC);
    wait_until(&g_v2_handled, N_MANY, 10000);
    long unmigrated = 0;
    for (int i = 0; i < N_MANY; i++) if (state_of(actors[i])[1] != 2) unmigrated++;
    printf("     migrations=%ld unmigrated=%ld v2 mismatch=%ld\n",
           atomic_load(&g_migrations), unmigrated, atomic_load(&g_v2_mismatch));
    CHECK(atomic_load(&g_migrations) == N_MANY, "every live actor received its migration");
    CHECK(unmigrated == 0, "no actor is left on the old state layout");
    CHECK(atomic_load(&g_v2_mismatch) == 0, "new code never sees an old-layout state");
    wait_pins_zero(old_e, 2000);
    CHECK(march_epoch_pins(old_e) == 0, "the old epoch retired once every actor advanced");
}

/* DD review, step 6, item 1 (deviation 2): an actor spawned by a parent
 * still running at an older epoch inherits that epoch; hcr_spawn_marker
 * gives it a marker at once, so it moves to the current code before its
 * first message.  Without it the child never sees a marker and pins the
 * old epoch for ever.  (Checked red with hcr_spawn_marker returning at once:
 * specs/progress/2026-09-25-dd-review-step6-untested-behaviours.md.) */
static void test_old_epoch_spawn_gets_marker(void) {
    printf("-- an actor spawned at an older epoch advances before its first message --\n");
    reset();
    atomic_store(&g_spawn_slot, SLOT_SPAWNOLD);
    atomic_store(&g_old_child, NULL);
    void *parent = new_actor(SLOT_SPAWNOLD);
    send(parent, MSG_GATE);                    /* holds the parent inside v1 */
    send(parent, MSG_SPAWN);                   /* queued before the deploy: runs on v1 */
    uint32_t old_e = march_epoch_current();
    CHECK(activate(SLOT_SPAWNOLD, (void *)v2_dispatch, 0) > (int)old_e, "activation published");
    atomic_store(&g_gate_open, 1);
    long end = now_ms() + 5000;
    while (!atomic_load(&g_old_child) && now_ms() < end) march_sched_yield();
    void *child = atomic_load(&g_old_child);
    CHECK(child != NULL, "the parent spawned its child on v1");
    if (!child) return;
    send(child, MSG_INC);
    wait_until(&g_v2_handled, 1, 5000);
    CHECK(atomic_load(&g_v2_handled) == 1, "the child's first message ran on v2");
    CHECK(atomic_load(&g_v2_mismatch) == 0, "with its init state migrated");
    wait_pins_zero(old_e, 3000);
    CHECK(march_epoch_pins(old_e) == 0, "nothing pins the old epoch once parent and child moved");
}

/* A regular actor's closure dispatch: counts, and gates like control_msg. */
static _Atomic long g_plain_handled;
static void plain_apply(void *clo, void *actor, void *msg) {
    (void)actor;
    march_decrc(clo);          /* the loop's per-call incrc */
    if (msg == MSG_GATE) { while (!atomic_load(&g_gate_open)) march_sched_yield(); }
    atomic_fetch_add(&g_plain_handled, 1);
}

/* DD review, step 6, item 2 (deviation 2): markers go to EVERY live actor,
 * not only hot-reload ones.  A regular (closure-dispatched, no dispatch
 * slot) actor pins its spawn epoch like any unit; without a marker it would
 * pin it for ever.  (Checked red with hcr_mark_all skipping
 * dispatch_name_id == 0.) */
static void test_non_hcr_actor_advances(void) {
    printf("-- a regular (non-hot-reload) actor's pin moves to the new epoch --\n");
    reset();
    atomic_store(&g_plain_handled, 0);
    int64_t *clo = (int64_t *)march_alloc(24);
    void (*fnp)(void *, void *, void *) = plain_apply;
    memcpy(&clo[2], &fnp, sizeof fnp);
    int64_t *a = (int64_t *)march_alloc(48);
    a[2] = (int64_t)(uintptr_t)clo;
    a[3] = 1;
    int64_t *st = (int64_t *)march_alloc(24);
    a[4] = (int64_t)(uintptr_t)st;
    march_spawn(a);
    send(a, MSG_INC);
    wait_until(&g_plain_handled, 1, 3000);
    uint32_t old_e = march_epoch_current();
    CHECK(march_epoch_pins(old_e) >= 1, "the regular actor pins its epoch");
    CHECK(activate(SLOT_PLAINDEPLOY, (void *)v2_dispatch, 0) > (int)old_e,
          "a deploy of some other function");
    wait_pins_zero(old_e, 3000);
    CHECK(march_epoch_pins(old_e) == 0, "the regular actor took its marker and moved");
    send(a, MSG_INC);
    wait_until(&g_plain_handled, 2, 3000);
    CHECK(atomic_load(&g_plain_handled) == 2, "and still runs");
}

static void test_soft_deadline_forces_marker(void) {
    printf("-- soft drain deadline (compatible messages) --\n");
    reset();
    int64_t dropped0 = march_hcr_drain_dropped();
    march_hcr_counters c0; march_hcr_counters_get(&c0);
    void *a = new_actor(SLOT_DRAIN);
    gate(a);
    for (int i = 0; i < 5; i++) send(a, MSG_INC);   /* will miss the deadline */
    CHECK(activate(SLOT_DRAIN, (void *)v2_dispatch, 50) > 0, "activation published");
    for (int i = 0; i < 5; i++) send(a, MSG_INC);
    sleep_ms(200);                                  /* past the 50 ms deadline */
    atomic_store(&g_gate_open, 1);
    wait_until(&g_v2_handled, 10, 5000);
    march_hcr_counters c1; march_hcr_counters_get(&c1);
    int64_t *s = state_of(a);
    printf("     dropped=%lld v1 handled=%ld v2 handled=%ld forced=%lld\n",
           (long long)(march_hcr_drain_dropped() - dropped0),
           atomic_load(&g_v1_handled), atomic_load(&g_v2_handled),
           (long long)(c1.forced - c0.forced));
    CHECK(c1.forced - c0.forced == 1, "the soft deadline forced the marker");
    CHECK(atomic_load(&g_v1_handled) == 1, "only the in-flight gate message ran on v1");
    CHECK(march_hcr_drain_dropped() == dropped0,
          "same-format messages are not dropped: they run on the new code");
    CHECK(atomic_load(&g_v2_handled) == 10 && atomic_load(&g_v2_mismatch) == 0,
          "all 10 increments ran on v2 against the migrated state");
    CHECK(atomic_load(&g_migrations) == 1 && s[1] == 2 && s[3] == 10,
          "state migrated once, before the first v2 message");
}

static void test_soft_deadline_drops_old_format(void) {
    printf("-- soft drain deadline (message type changed, no migrate_msg) --\n");
    reset();
    int64_t dropped0 = march_hcr_drain_dropped();
    void *a = new_actor(SLOT_DRAIN_FMT);
    gate(a);
    for (int i = 0; i < 5; i++) send(a, MSG_INC);   /* old format, too late */
    CHECK(activate_ex(SLOT_DRAIN_FMT, (void *)v2_dispatch, migrate_v1_v2, 1,
                      NULL, 50, 0) > 0, "activation published");
    atomic_store(&g_v2_new_format, 1);
    for (int i = 0; i < 3; i++) send(a, MSG_INC2);  /* new format */
    sleep_ms(200);
    atomic_store(&g_gate_open, 1);
    wait_until(&g_v2_handled, 3, 5000);
    sleep_ms(50);
    int64_t *s = state_of(a);
    printf("     dropped=%lld v2 handled=%ld fmt mismatch=%ld\n",
           (long long)(march_hcr_drain_dropped() - dropped0),
           atomic_load(&g_v2_handled), atomic_load(&g_v2_fmt_mismatch));
    CHECK(march_hcr_drain_dropped() - dropped0 == 5,
          "the 5 old-format messages past the deadline were dropped and counted");
    CHECK(atomic_load(&g_v2_fmt_mismatch) == 0, "v2 never saw an old-format message");
    CHECK(atomic_load(&g_v2_handled) == 3 && s[3] == 3, "the 3 new-format messages ran on v2");
}

static void test_second_deploy_while_draining(void) {
    printf("-- a second migrating deploy while the first is draining --\n");
    reset();
    void *a = new_actor(SLOT_BUSY);
    gate(a);
    for (int i = 0; i < 2; i++) send(a, MSG_INC);        /* before deploy 1 */
    int e1 = activate(SLOT_BUSY, (void *)v2_dispatch, 0);
    for (int i = 0; i < 2; i++) send(a, MSG_INC);        /* between deploys */
    int e2 = activate_ex(SLOT_BUSY, (void *)v2_dispatch, migrate_v2_v2, 0,
                         NULL, 0, 0);
    CHECK(e1 > 0 && e2 > e1,
          "the second deploy is accepted while the actor is still at epoch e1-1 (3 live versions)");
    for (int i = 0; i < 2; i++) send(a, MSG_INC);        /* after deploy 2 */
    atomic_store(&g_gate_open, 1);
    wait_until(&g_v2_handled, 4, 5000);
    wait_until(&g_migrations, 2, 5000);
    int64_t *s = state_of(a);
    printf("     v1 handled=%ld v2 handled=%ld migrations=%ld count=%lld\n",
           atomic_load(&g_v1_handled), atomic_load(&g_v2_handled),
           atomic_load(&g_migrations), (long long)s[3]);
    CHECK(atomic_load(&g_v1_handled) == 3, "gate + the 2 pre-deploy messages ran on v1");
    CHECK(atomic_load(&g_migrations) == 2, "both migrations ran, once each");
    CHECK(atomic_load(&g_v2_handled) == 4 && s[1] == 2 && s[3] == 6,
          "the rest ran on the new code; no increment lost");
    CHECK(atomic_load(&g_v2_mismatch) == 0, "new code never sees an old-layout state");
}

static void test_held_proc_defers_marker(void) {
    printf("-- a held proc defers its marker --\n");
    reset();
    atomic_store(&g_gate_open, 1);
    march_hcr_counters c0; march_hcr_counters_get(&c0);
    void *a = new_actor(SLOT_HOLD);
    hold(a);                            /* the actor takes a hold */
    uint32_t old_e = march_epoch_current();
    CHECK(activate_ex(SLOT_HOLD, (void *)v2_dispatch, migrate_v1_v2, 1,
                      NULL, 30, 0) > 0, "message-type-changing activation published");
    /* Old-format messages from peers still at the old epoch (a session's
     * other party, say), after the marker. */
    for (int i = 0; i < 3; i++)
        march_decrc(march_hcr_test_send_stamped(a, MSG_INC, old_e));
    sleep_ms(150);                                   /* past the soft deadline */
    CHECK(atomic_load(&g_migrations) == 0,
          "held: no advance at the marker, nor at the soft deadline");
    wait_until(&g_v1_handled, 4, 5000);
    CHECK(atomic_load(&g_v1_handled) == 4, "held: old messages keep running on v1");
    /* A sender at the new epoch (main is unpinned: it stamps current). */
    atomic_store(&g_v2_new_format, 1);
    send(a, MSG_INC2);
    march_hcr_counters c1; march_hcr_counters_get(&c1);
    for (long end = now_ms() + 5000; c1.deferred == c0.deferred && now_ms() < end;
         march_hcr_counters_get(&c1)) march_sched_yield();
    CHECK(c1.deferred - c0.deferred == 1,
          "a newer-format message to a held actor is deferred, not dispatched");
    CHECK(atomic_load(&g_v1_mismatch) == 0, "v1 never saw the new-format message");
    march_decrc(march_hcr_test_send_stamped(a, MSG_RELEASE, old_e));  /* last hold */
    wait_until(&g_v2_handled, 1, 5000);
    int64_t *s = state_of(a);
    CHECK(atomic_load(&g_migrations) == 1, "advanced once the last hold was released");
    CHECK(atomic_load(&g_v2_handled) == 1 && s[3] == 4,
          "the deferred message replayed on v2, after the migration");
}

/* Deploy for the early-advance case: in the window before the markers go
 * out, a sender already at the new epoch puts new-format messages in the
 * receiver's mailbox, ahead of its marker. */
static void *g_early_target = NULL;
static void early_hook(uint32_t epoch) {
    (void)epoch;
    atomic_store(&g_v2_new_format, 1);
    for (int i = 0; i < 2; i++) send(g_early_target, MSG_INC2);
}

static void test_early_advance_keeps_fifo(void) {
    printf("-- a sender that already advanced (D30 early advance) --\n");
    reset();
    march_hcr_counters c0; march_hcr_counters_get(&c0);
    void *a = new_actor(SLOT_EARLY);
    gate(a);
    for (int i = 0; i < 3; i++) send(a, MSG_INC);   /* old format, pre-deploy */
    g_early_target = a;
    march_hcr_test_before_mark = early_hook;
    int e = activate_ex(SLOT_EARLY, (void *)v2_dispatch, migrate_v1_v2, 1, NULL, 0, 0);
    march_hcr_test_before_mark = NULL;
    CHECK(e > 0, "message-type-changing activation published");
    for (int i = 0; i < 2; i++) send(a, MSG_INC2);  /* after the marker */
    atomic_store(&g_gate_open, 1);
    wait_until(&g_v2_handled, 4, 5000);
    march_hcr_counters c1; march_hcr_counters_get(&c1);
    int64_t *s = state_of(a);
    printf("     v1 handled=%ld v2 handled=%ld early=%lld fmt mismatch=%ld\n",
           atomic_load(&g_v1_handled), atomic_load(&g_v2_handled),
           (long long)(c1.early - c0.early), atomic_load(&g_v2_fmt_mismatch));
    CHECK(atomic_load(&g_v1_handled) == 4, "gate + 3 old-format messages ran on v1, in order");
    CHECK(atomic_load(&g_v1_mismatch) == 0, "v1 never saw a new-format message");
    CHECK(c1.early - c0.early == 1, "the first new-format message advanced the actor early");
    CHECK(atomic_load(&g_v2_handled) == 4 && s[1] == 2 && s[3] == 7,
          "all 4 new-format messages ran on v2, after the migration; nothing dropped");
    CHECK(atomic_load(&g_migrations) == 1, "migrated once (the marker was a no-op)");
}

static void test_migrate_msg_converts(void) {
    printf("-- migrate_msg converts old-format messages sent after the advance --\n");
    reset();
    atomic_store(&g_gate_open, 1);
    march_hcr_counters c0; march_hcr_counters_get(&c0);
    void *a = new_actor(SLOT_CONVERT);
    uint32_t old_e = march_epoch_current();
    /* An old sender: a proc still pinned to the old epoch.  A second actor
     * held so that it never advances stands in for it. */
    void *sender = new_actor(SLOT_HOLD);
    hold(sender);
    CHECK(activate_ex(SLOT_CONVERT, (void *)v2_dispatch, migrate_v1_v2, 1,
                      migrate_msg_inc, 0, 0) > 0, "activation with a migrate_msg");
    atomic_store(&g_v2_new_format, 1);
    wait_until(&g_migrations, 1, 5000);
    CHECK(march_epoch_pins(old_e) >= 1, "the held sender keeps the old epoch pinned");
    /* Messages stamped with the old epoch, as the old sender's would be. */
    for (int i = 0; i < 3; i++)
        march_decrc(march_hcr_test_send_stamped(a, MSG_INC, old_e));
    wait_until(&g_v2_handled, 3, 5000);
    march_hcr_counters c1; march_hcr_counters_get(&c1);
    int64_t *s = state_of(a);
    printf("     converted=%lld v2 handled=%ld fmt mismatch=%ld\n",
           (long long)(c1.converted - c0.converted), atomic_load(&g_v2_handled),
           atomic_load(&g_v2_fmt_mismatch));
    CHECK(c1.converted - c0.converted == 3, "3 old-format messages converted");
    CHECK(atomic_load(&g_v2_fmt_mismatch) == 0 && s[3] == 3,
          "they ran on v2 in the new format");
    march_decrc(march_hcr_test_send_stamped(sender, MSG_RELEASE, old_e));
}

/* ── H6 / M7: two message-type changes compose ────────────────────────────
 * A message sent in the v1 format and dequeued after the actor has moved
 * past TWO message-type changes (v1 -> v2 -> v3) is converted through each
 * deploy's migrate_msg, oldest first.  These messages are heap cells (the
 * immediates above cannot show a leak): [rc][tag 0][format][payload].  Each
 * link consumes its input; the test keeps one extra reference to every
 * message it sends and to every link output, and at the end each must be
 * back to exactly that reference (rc 1): consumed once, never leaked, never
 * released twice (a second release would hit the RC-underflow abort). */
#define FMT1 101
#define FMT2 102
#define FMT3 103
#define POISON_LINK1 666   /* payload migrate_msg_12 answers None for */
#define POISON_LINK2 777   /* payload migrate_msg_23 answers None for */
#define N_KEPT 32
static _Atomic long g_link12_calls, g_link23_calls, g_v3_handled, g_v3_fmt_mismatch;
static _Atomic int64_t g_v3_sum;
static void *g_kept[N_KEPT];
static _Atomic int g_nkept;

static int is_fmt(void *m, int64_t fmt) {
    return (uintptr_t)m >= 4096 && ((uintptr_t)m & 7) == 0 && ((int64_t *)m)[2] == fmt;
}
static int64_t *mk_msg(int64_t fmt, int64_t payload) {
    int64_t *m = (int64_t *)march_alloc(32);
    m[2] = fmt; m[3] = payload;
    return m;
}
/* Keep one reference of our own to [m], to check its count at the end. */
static void keep(void *m) {
    int i = atomic_fetch_add(&g_nkept, 1);
    if (i < N_KEPT) { march_incrc(m); g_kept[i] = m; }
}
static void *link_step(void *msg, void *none, int64_t from, int64_t to,
                       int64_t poison) {
    if (!is_fmt(msg, from)) { march_decrc(msg); return none; }
    int64_t p = ((int64_t *)msg)[3];
    march_decrc(msg);                       /* the link consumes its input */
    if (p == poison) return none;
    int64_t *out = mk_msg(to, p);
    keep(out);
    return out;
}
static void *migrate_msg_12(void *msg, void *none) {
    atomic_fetch_add(&g_link12_calls, 1);
    return link_step(msg, none, FMT1, FMT2, POISON_LINK1);
}
static void *migrate_msg_23(void *msg, void *none) {
    atomic_fetch_add(&g_link23_calls, 1);
    return link_step(msg, none, FMT2, FMT3, POISON_LINK2);
}
static void v3_dispatch(void *actor, void *msg) {
    if (control_msg(msg)) return;
    int64_t *s = state_of(actor);
    if (s[1] != 2) { atomic_fetch_add(&g_v2_mismatch, 1); march_decrc(msg); return; }
    if (!is_fmt(msg, FMT3)) {
        atomic_fetch_add(&g_v3_fmt_mismatch, 1);
        march_decrc(msg);
        return;
    }
    s[3] += ((int64_t *)msg)[3];
    atomic_fetch_add(&g_v3_sum, ((int64_t *)msg)[3]);
    march_decrc(msg);                       /* the handler consumes it */
    atomic_fetch_add(&g_v3_handled, 1);
}

/* A delivery-failed hook: a C closure, as march_delivery_failed_watch
 * expects one (16-byte header, apply at +16). */
typedef struct { int64_t rc; int32_t tag, pad;
                 void *(*apply)(void *, int64_t, int64_t, void *); } c_hook;

/* The drop reasons the delivery-failed hook hears, by seq (connection 9). */
#define CHAIN_CONN 9
#define CHAIN_SEQ0 100
static char g_chain_reason[8][192];
static void *chain_hook(void *clo, int64_t conn, int64_t seq, void *reason) {
    (void)clo;
    march_string *r = (march_string *)reason;
    if (conn == CHAIN_CONN && seq >= CHAIN_SEQ0 && seq < CHAIN_SEQ0 + 8 && r) {
        size_t n = (size_t)r->len < 191 ? (size_t)r->len : 191;
        memcpy(g_chain_reason[seq - CHAIN_SEQ0], r->data, n);
        g_chain_reason[seq - CHAIN_SEQ0][n] = 0;
    }
    march_decrc(reason);
    return NULL;
}
static c_hook g_chain_hook = { MARCH_RC_IMMORTAL, 0, 0, chain_hook };

static void send_old(void *actor, void *msg, uint32_t epoch, int64_t seq) {
    keep(msg);
    march_sched_delivery_origin_set(CHAIN_CONN, seq);
    march_decrc(march_hcr_test_send_stamped(actor, msg, epoch));
    march_sched_delivery_origin_clear();
}

static void test_migrate_msg_chains(void) {
    printf("-- migrate_msg chains across two message-type changes (H6) --\n");
    reset();
    atomic_store(&g_gate_open, 1);
    atomic_store(&g_link12_calls, 0); atomic_store(&g_link23_calls, 0);
    atomic_store(&g_v3_handled, 0); atomic_store(&g_v3_fmt_mismatch, 0);
    atomic_store(&g_v3_sum, 0); atomic_store(&g_nkept, 0);
    memset(g_chain_reason, 0, sizeof g_chain_reason);
    march_delivery_failed_watch(&g_chain_hook);
    march_hcr_counters c0; march_hcr_counters_get(&c0);
    void *a = new_actor(SLOT_CHAIN);        /* v1 -> v2 -> v3, every link */
    void *b = new_actor(SLOT_CHAIN_GAP);    /* v1 -> v2 -> v3, v3 has no migrate_msg */
    uint32_t e0 = march_epoch_current();
    /* The old sender, as in test_migrate_msg_converts: held at e0. */
    void *sender = new_actor(SLOT_HOLD);
    hold(sender);
    int e1 = activate_ex(SLOT_CHAIN, (void *)v2_dispatch, migrate_v1_v2, 1,
                         migrate_msg_12, 0, 0);
    int e2 = activate_ex(SLOT_CHAIN, (void *)v3_dispatch, migrate_v2_v2, 1,
                         migrate_msg_23, 0, 0);
    int g1 = activate_ex(SLOT_CHAIN_GAP, (void *)v2_dispatch, migrate_v1_v2, 1,
                         migrate_msg_12, 0, 0);
    int g2 = activate_ex(SLOT_CHAIN_GAP, (void *)v3_dispatch, migrate_v2_v2, 1,
                         NULL, 0, 0);
    CHECK(e1 > (int)e0 && e2 > e1 && g1 > e2 && g2 > g1,
          "two message-type-changing deploys on each slot");
    wait_until(&g_migrations, 4, 5000);
    CHECK(atomic_load(&g_migrations) == 4, "both actors moved to v3 (two state migrations each)");
    CHECK(march_epoch_pins(e0) >= 1, "the held sender keeps e0 pinned");

    /* 1. v1-format messages, two changes old: converted through both links. */
    send_old(a, mk_msg(FMT1, 1), e0, CHAIN_SEQ0 + 0);
    send_old(a, mk_msg(FMT1, 2), e0, CHAIN_SEQ0 + 1);
    send_old(a, mk_msg(FMT1, 4), e0, CHAIN_SEQ0 + 2);
    /* 2. The second link answers None: dropped on purpose, counted. */
    send_old(a, mk_msg(FMT1, POISON_LINK2), e0, CHAIN_SEQ0 + 3);
    /* 3. The first link answers None: the second never runs. */
    send_old(a, mk_msg(FMT1, POISON_LINK1), e0, CHAIN_SEQ0 + 4);
    /* 4. A v2-format message, one change old: the one-link path. */
    send_old(a, mk_msg(FMT2, 8), (uint32_t)e1, CHAIN_SEQ0 + 5);
    /* 5. A chain with a missing link (b's v3 has no migrate_msg): dropped,
     *    counted, and the link that does exist is not run for nothing. */
    send_old(b, mk_msg(FMT1, 16), e0, CHAIN_SEQ0 + 6);

    long end = now_ms() + 5000;
    march_hcr_counters c1;
    do { march_sched_yield(); march_hcr_counters_get(&c1); }
    while ((atomic_load(&g_v3_handled) < 4 || c1.dropped - c0.dropped < 3)
           && now_ms() < end);
    sleep_ms(20);
    march_hcr_counters_get(&c1);
    int64_t *s = state_of(a);
    printf("     converted=%lld dropped=%lld v3 handled=%ld sum=%lld fmt mismatch=%ld "
           "link12=%ld link23=%ld\n",
           (long long)(c1.converted - c0.converted), (long long)(c1.dropped - c0.dropped),
           atomic_load(&g_v3_handled), (long long)atomic_load(&g_v3_sum),
           atomic_load(&g_v3_fmt_mismatch), atomic_load(&g_link12_calls),
           atomic_load(&g_link23_calls));
    for (int i = 0; i < 7; i++)
        if (g_chain_reason[i][0]) printf("     seq %d: %s\n", CHAIN_SEQ0 + i, g_chain_reason[i]);
    CHECK(atomic_load(&g_v3_handled) == 4 && s[3] == 1 + 2 + 4 + 8,
          "the three v1-format messages and the v2-format one ran on v3, converted");
    CHECK(atomic_load(&g_v3_fmt_mismatch) == 0, "v3 never saw an old-format message");
    CHECK(c1.converted - c0.converted == 4, "a chained conversion counts once");
    CHECK(c1.dropped - c0.dropped == 3, "the two None answers and the gap were dropped and counted");
    CHECK(atomic_load(&g_link12_calls) == 5,
          "link v1->v2 ran once per v1-format message to the full chain, never for the gap");
    CHECK(atomic_load(&g_link23_calls) == 5,
          "link v2->v3 ran for every message link 1 passed on, and the v2-format one");
    CHECK(strstr(g_chain_reason[3], "migrate_msg returned None (link 2 of 2)") != NULL,
          "the None from the second link is reported as such");
    CHECK(strstr(g_chain_reason[4], "migrate_msg returned None (link 1 of 2)") != NULL,
          "the None from the first link is reported as such");
    CHECK(strstr(g_chain_reason[6], "no migrate_msg for it (message-type change 2 of 2 has none)") != NULL,
          "the gap is reported with the change that has no migrate_msg");
    CHECK(!g_chain_reason[0][0] && !g_chain_reason[1][0] && !g_chain_reason[2][0]
          && !g_chain_reason[5][0], "converted messages report nothing");
    int nk = atomic_load(&g_nkept), bad = 0;
    CHECK(nk <= N_KEPT, "every message and link output was tracked");
    for (int i = 0; i < nk && i < N_KEPT; i++) {
        int64_t rc = ((int64_t *)g_kept[i])[0];
        if (rc != 1) { printf("     kept[%d] fmt=%lld rc=%lld\n", i,
                              (long long)((int64_t *)g_kept[i])[2], (long long)rc); bad++; }
        march_decrc(g_kept[i]);
    }
    printf("     tracked %d messages (sent + link outputs)\n", nk);
    CHECK(nk == 7 + 4 + 4 && bad == 0,
          "every message, original and intermediate, was released exactly once");
    march_delivery_failed_watch(NULL);
    march_decrc(march_hcr_test_send_stamped(sender, MSG_RELEASE, e0));
}

static void test_full_drop_new_mailbox(void) {
    printf("-- DROP_NEW actor whose mailbox is full at deploy time --\n");
    reset();
    int64_t dropped0 = march_hcr_drain_dropped();
    void *a = new_actor(SLOT_FULL);
    march_actor_set_mbox_limit(a, 4, MARCH_MBOX_DROP_NEW);
    gate(a);
    sleep_ms(20);                                   /* gate is being handled */
    for (int i = 0; i < 4; i++) send(a, MSG_INC);   /* fills the mailbox */
    send(a, MSG_INC);                                /* rejected by DROP_NEW */
    CHECK(activate(SLOT_FULL, (void *)v2_dispatch, 0) > 0, "activation published");
    atomic_store(&g_gate_open, 1);
    wait_until(&g_migrations, 1, 5000);
    sleep_ms(20);
    for (int i = 0; i < 2; i++) send(a, MSG_INC);
    wait_until(&g_v2_handled, 2, 5000);
    int64_t *s = state_of(a);
    printf("     v1 handled=%ld v2 handled=%ld migrations=%ld\n",
           atomic_load(&g_v1_handled), atomic_load(&g_v2_handled),
           atomic_load(&g_migrations));
    CHECK(atomic_load(&g_v1_handled) == 5,
          "gate + the 4 queued pre-deploy messages ran on the OLD version");
    CHECK(atomic_load(&g_migrations) == 1, "the marker got through a full mailbox");
    CHECK(atomic_load(&g_v2_handled) == 2 && s[3] == 6 && atomic_load(&g_v2_mismatch) == 0,
          "then migrated; later messages on v2");
    CHECK(march_hcr_drain_dropped() == dropped0, "no pre-deploy message was dropped");
}

static void test_hard_deadline_kills(void) {
    printf("-- the hard drain deadline kills an actor pinned to the old epoch --\n");
    reset();
    atomic_store(&g_gate_open, 1);
    march_hcr_counters c0; march_hcr_counters_get(&c0);
    void *a = new_actor(SLOT_HARD);
    hold(a);                             /* held for ever: never advances */
    uint32_t old_e = march_epoch_current();
    /* The soft/hard gap is the window the "left alone" check must land in.
     * It was 20/80: on a loaded macOS runner the yield loop below came back
     * >80 ms after the activation, the hard proc had already killed the
     * actor, and the check failed although the runtime was right (CI run
     * 36512671315).  Nothing observable marks "the soft deadline passed"
     * for a held actor, so the gap is widened instead: the check still runs
     * after the soft deadline, now ~1 s before the hard one. */
    enum { SOFT_MS = 20, HARD_MS = 1000 };
    long t_act = now_ms();
    CHECK(activate_ex(SLOT_HARD, (void *)v2_dispatch, migrate_v1_v2, 0, NULL,
                      SOFT_MS, HARD_MS) > 0, "activation with soft 20 ms, hard 1000 ms");
    sleep_ms(2 * SOFT_MS);
    long waited = now_ms() - t_act;
    int alive = march_is_alive(a);
    printf("     checked %ld ms after the activation (soft %d, hard %d)\n",
           waited, SOFT_MS, HARD_MS);
    CHECK(alive, "after the soft deadline a held actor is left alone");
    CHECK(march_hcr_epoch_draining(old_e), "the old epoch is draining");
    long end = now_ms() + HARD_MS + 5000;
    while (march_is_alive(a) && now_ms() < end) march_sched_yield();
    march_hcr_counters c1; march_hcr_counters_get(&c1);
    CHECK(!march_is_alive(a), "the hard deadline killed it");
    CHECK(c1.killed - c0.killed == 1, "and counted the kill");
}

/* ── Follow-up 4: a task pinned to the old epoch is CANCELLED at the hard
 * deadline, through its handle ── */

/* A capture-free March thunk, as march_task_spawn_thunk expects one: a
 * 16-byte header (rc, tag) and the apply function at +16.  Immortal, so the
 * trampoline's bookkeeping never frees it. */
typedef struct { int64_t rc; int32_t tag, pad; void *(*apply)(void *, int64_t); } c_thunk;

static _Atomic int g_task_stop;
static _Atomic long g_task_ticks, g_task_finished;

/* "Computing": never receives, only sleeps (a cancellation point). */
static void *busy_task(void *clo, int64_t arg) {
    (void)clo; (void)arg;
    uint32_t outer, inner;
    march_dispatch_enter_unit(SLOT_TASKS, &outer);
    march_dispatch_enter_unit(SLOT_TASKS, &inner);
    while (!atomic_load(&g_task_stop)) {
        atomic_fetch_add(&g_task_ticks, 1);
        march_sleep_ms(1);
    }
    march_dispatch_leave_unit(SLOT_TASKS, inner);
    march_dispatch_leave_unit(SLOT_TASKS, outer);
    atomic_fetch_add(&g_task_finished, 1);
    return (void *)7;
}
static c_thunk g_busy_thunk = { MARCH_RC_IMMORTAL, 0, 0, busy_task };

static void test_hard_deadline_cancels_tasks(void) {
    printf("-- the hard deadline cancels a task pinned to the old epoch through its handle --\n");
    reset();
    atomic_store(&g_gate_open, 1);
    atomic_store(&g_task_stop, 0);
    atomic_store(&g_task_ticks, 0); atomic_store(&g_task_finished, 0);
    int64_t cancelled0 = march_tasks_cancelled();
    /* An actor to activate on, held so the old epoch stays pinned. */
    void *a = new_actor(SLOT_TASKS);
    hold(a);
    /* The old task: pinned to the epoch current NOW. */
    void *old_task = march_task_spawn_thunk(&g_busy_thunk);
    /* Until it has run at all, not a fixed 20 ms: a loaded macOS runner
     * had not scheduled it yet (CI 2026-10-03, "the old task is running"). */
    wait_until(&g_task_ticks, 1, 5000);
    long ticks0 = atomic_load(&g_task_ticks);
    CHECK(ticks0 > 0, "the old task is running");
    CHECK(activate_ex(SLOT_TASKS, (void *)v2_dispatch, migrate_v1_v2, 0, NULL,
                      20, 80) > 0, "activation with soft 20 ms, hard 80 ms");
    /* A task spawned after the activation runs at the new epoch: untouched. */
    void *new_task = march_task_spawn_thunk(&g_busy_thunk);
    void *r = march_task_await(old_task);           /* returns once cancelled */
    CHECK(((march_hdr *)r)->tag == 1 /* Err */, "task_await of the old task is Err (cancelled)");
    march_hcr_counters c1; march_hcr_counters_get(&c1);
    CHECK(march_tasks_cancelled() - cancelled0 == 1, "exactly one task was cancelled");
    CHECK(atomic_load(&g_task_finished) == 0, "the old task did not run to completion");
    long ticks1 = atomic_load(&g_task_ticks);
    sleep_ms(30);
    CHECK(atomic_load(&g_task_ticks) > ticks1, "the new-epoch task keeps running");
    atomic_store(&g_task_stop, 1);
    void *r2 = march_task_await(new_task);
    CHECK(((march_hdr *)r2)->tag == 0 /* Ok */, "the new-epoch task finishes normally");
    CHECK(atomic_load(&g_task_finished) == 1, "and only it finished");
    CHECK(!march_is_alive(a), "the held actor was killed at the hard deadline");
    uint64_t refs = 0;
    for (uint32_t v = 0; v < MARCH_MAX_LIVE_VERSIONS; v++)
        refs += march_dispatch_refs(SLOT_TASKS, v);
    CHECK(refs == 0, "cancellation and normal return release nested dispatch refs");
    (void)c1;
}

/* ── Follow-up 1: a dropped REMOTE delivery answers DELIVERY_FAILED ──
 * The cluster node stamps (connection, seq) on every remote delivery it
 * routes (march_sched_delivery_origin_set around the route); the actor
 * loop's drop of an old-format message calls the hook the node installed
 * with them.  Here the hook is a C closure (c_hook, above) counting what it
 * is told. */
static _Atomic long g_hook_calls, g_hook_bad;
static void *origin_hook(void *clo, int64_t conn, int64_t seq, void *reason) {
    (void)clo;
    march_string *r = (march_string *)reason;
    int ok = conn == 7 && seq >= 42 && seq < 47
             && r && r->len > 0 && strstr(r->data, "no migrate_msg") != NULL;
    atomic_fetch_add(ok ? &g_hook_calls : &g_hook_bad, 1);
    return NULL;
}
static c_hook g_origin_hook = { MARCH_RC_IMMORTAL, 0, 0, origin_hook };

static void test_dropped_remote_delivery_reports_origin(void) {
    printf("-- a dropped remote delivery reports its (connection, seq) through the hook --\n");
    reset();
    atomic_store(&g_hook_calls, 0); atomic_store(&g_hook_bad, 0);
    int64_t reported0 = march_delivery_failed_reported();
    march_delivery_failed_watch(&g_origin_hook);
    void *a = new_actor(SLOT_ORIGIN);
    gate(a);
    /* Five old-format messages "from connection 7", seqs 42..46, and one
     * local one with no origin, all too late for the old code. */
    for (int i = 0; i < 5; i++) {
        march_sched_delivery_origin_set(7, 42 + i);
        send(a, MSG_INC);
        march_sched_delivery_origin_clear();
    }
    send(a, MSG_INC);
    CHECK(activate_ex(SLOT_ORIGIN, (void *)v2_dispatch, migrate_v1_v2, 1,
                      NULL, 50, 0) > 0, "activation published (message type changed)");
    atomic_store(&g_v2_new_format, 1);
    sleep_ms(200);
    atomic_store(&g_gate_open, 1);
    sleep_ms(200);
    long end = now_ms() + 3000;
    while (atomic_load(&g_hook_calls) < 5 && now_ms() < end) march_sched_yield();
    CHECK(atomic_load(&g_hook_calls) == 5, "the hook heard each remote drop with its connection, seq and reason");
    CHECK(atomic_load(&g_hook_bad) == 0, "and nothing else");
    CHECK(march_delivery_failed_reported() - reported0 == 5,
          "the local drop (no origin) was not reported");
    march_delivery_failed_watch(NULL);
}

/* ── A party's hold is part of the Endpoint's spawn, ahead of its marker ──
 * (review finding 2026-09-24-dd-review-party-hold-queued-behind-spawn-marker).
 * A held parent stays at the old epoch across a deploy; a child it spawns
 * inherits that epoch and gets a marker at spawn.  Held by a MESSAGE, the
 * child consumes the marker first and advances (the control); held from the
 * spawn (march_sched_hold_next_spawn), it stays at the parent's epoch. */
static void test_spawn_hold_precedes_marker(void) {
    printf("-- a hold taken at spawn precedes the child's spawn marker --\n");
    reset();
    atomic_store(&g_gate_open, 1);
    void *parent = new_actor(SLOT_SPAWNER);
    hold(parent);
    uint32_t old_e = march_epoch_current();
    CHECK(activate(SLOT_SPAWNER, (void *)v2_dispatch, 0) > 0, "activation published");
    uint32_t new_e = march_epoch_current();
    CHECK(new_e > old_e, "the current epoch moved on");
    /* Control: the old way, a hold sent as the child's first message. */
    atomic_store(&g_probe_epoch, 0);
    send(parent, MSG_SPAWN_PLAIN);
    long end = now_ms() + 3000;
    while (atomic_load(&g_probe_epoch) == 0 && now_ms() < end) march_sched_yield();
    CHECK(atomic_load(&g_probe_epoch) == new_e,
          "held by a message, the child advanced before holding (the defect)");
    void *plain = atomic_load((_Atomic(void *) *)&g_child);
    /* The fix: held from the spawn. */
    atomic_store(&g_probe_epoch, 0);
    send(parent, MSG_SPAWN_HELD);
    end = now_ms() + 3000;
    while (atomic_load(&g_probe_epoch) == 0 && now_ms() < end) march_sched_yield();
    CHECK(atomic_load(&g_probe_epoch) == old_e,
          "held from the spawn, the child stays at the parent's epoch");
    void *held = atomic_load((_Atomic(void *) *)&g_child);
    CHECK(march_epoch_pins(old_e) >= 2, "parent and child both pin the old epoch");
    /* The flag is bound to ONE spawn: a second spawn right after a held one
     * (no flag set again) is a plain spawn and advances. */
    atomic_store(&g_probe_epoch, 0);
    send(parent, MSG_SPAWN_PLAIN);
    end = now_ms() + 3000;
    while (atomic_load(&g_probe_epoch) == 0 && now_ms() < end) march_sched_yield();
    CHECK(atomic_load(&g_probe_epoch) == new_e, "the spawn after a held one is not held");
    void *plain2 = atomic_load((_Atomic(void *) *)&g_child);
    send(plain2, MSG_RELEASE);
    /* Release everything so the old epoch retires. */
    send(held, MSG_RELEASE); send(plain, MSG_RELEASE); send(parent, MSG_RELEASE);
    wait_pins_zero(old_e, 5000);
    CHECK(march_epoch_pins(old_e) == 0, "released, the old epoch retires");
}

/* A HELD actor that dies (a hosting actor killed or restarted with parked
 * endpoints, HostGone) gives its pin back at the reap: holds live on the
 * proc, and a dead proc's holds hold nothing. */
static void test_dead_held_actor_releases_pin(void) {
    printf("-- a held actor killed with its holds gives its epoch pin back --\n");
    reset();
    atomic_store(&g_gate_open, 1);
    void *a = new_actor(SLOT_DEATH);
    hold(a); hold(a);                               /* two parked endpoints' worth */
    uint32_t old_e = march_epoch_current();
    CHECK(activate(SLOT_DEATH, (void *)v2_dispatch, 0) > 0, "activation published");
    sleep_ms(50);
    CHECK(march_epoch_pins(old_e) >= 1, "the held actor keeps the old epoch pinned");
    march_kill(a);
    wait_pins_zero(old_e, 5000);
    CHECK(march_epoch_pins(old_e) == 0, "killed while holding, its pin is released at the reap");
}

static void test_dead_actor_releases_pins(void) {
    printf("-- actor killed before reaching its marker --\n");
    reset();
    void *a = new_actor(SLOT_DEATH);
    gate(a);
    for (int i = 0; i < 3; i++) send(a, MSG_INC);
    uint32_t old_e = march_epoch_current();
    int64_t before = march_epoch_pins(old_e);
    int e = activate(SLOT_DEATH, (void *)v2_dispatch, 0);
    CHECK(e > 0, "activation published");
    CHECK(march_epoch_pins(old_e) >= 1, "the actor keeps the old epoch pinned");
    march_kill(a);
    atomic_store(&g_gate_open, 1);
    long end = now_ms() + 5000;
    while (march_epoch_pins(old_e) >= before && now_ms() < end) march_sched_yield();
    CHECK(march_epoch_pins(old_e) < before, "a dead actor gives its epoch pin back");
    CHECK(atomic_load(&g_v2_mismatch) == 0, "new code never sees an old-layout state");
}

static int stop_old, stop_new, stop_latest;
static uint32_t stop_target_epoch;
static void *stop_migrate(void *state) {
    CHECK(march_sched_current_epoch() == stop_target_epoch,
          "migration callback routes nested calls at replacement epoch");
    return migrate_v1_v2(state);
}
static void old_stop(void *clo, void *actor) {
    (void)clo;
    stop_old++;
    CHECK(state_of(actor)[1] == 1, "old stop sees old state");
}
static void old_stop_bare(void *actor) { old_stop(NULL, actor); }
static void new_stop(void *actor) {
    stop_new++;
    CHECK(state_of(actor)[1] == 2, "new stop sees migrated state");
}
static void latest_stop(void *actor) {
    stop_latest++;
    CHECK(state_of(actor)[1] == 2, "callback-only patch sees unchanged migrated state");
}
static void test_stop_migration(void) {
    reset();
    int64_t dispatch_clo[] = {INT64_MAX, 0, 0};
    int64_t stop_clo[] = {INT64_MAX, 0, (int64_t)(uintptr_t)old_stop};
    march_register_actor_on_stop(dispatch_clo, stop_clo);
    void *a = new_actor(SLOT_STOP);
    ((int64_t *)a)[2] = (int64_t)(uintptr_t)dispatch_clo;
    uint32_t before = march_epoch_current();
    march_hcr_unit u = {.slot = SLOT_STOP, .fn = (void *)v2_dispatch,
        .impl_hash = "stop-v2", .migrate_fn = stop_migrate, .state_changed = 1};
    CHECK(march_hcr_activate(&u, 1, 0, 0, 0, NULL) == MARCH_HCR_ERROR,
          "state change without replacement on_stop refuses");
    CHECK(march_epoch_current() == before, "callback refusal leaves epoch unchanged");
    u.on_stop_fn = new_stop;
    stop_target_epoch = march_epoch_next(0);
    march_hcr_unit initial[] = {u, {.slot = SLOT_STOP_CALLBACK,
        .fn = (void *)new_stop, .impl_hash = "stop-v2-callback"}};
    CHECK(march_hcr_activate(initial, 2, 0, 0, 0, NULL) > (int)before,
          "state change with replacement on_stop activates");
    wait_until(&g_migrations, 1, 2000);
    march_hcr_unit callback = {.slot = SLOT_STOP_CALLBACK, .fn = (void *)latest_stop,
        .impl_hash = "stop-only-v3"};
    CHECK(march_hcr_activate(&callback, 1, 0, 0, 0, NULL) > (int)stop_target_epoch,
          "callback-only patch activates without replacing dispatch");
    sleep_ms(20);
    march_actor_stop(a, 2000);
    CHECK(stop_latest == 1 && stop_new == 0 && stop_old == 0,
          "migrated actor runs latest independent callback once");
}

/* ── An activation registers the functions it introduces ─────────────────
 * (specs/plans/2026-12-07-hcr-runtime-slot-registration-plan.md, Task 3:
 * D3, D4, D10.)  A born unit (born_name set) gets a reserved slot, its
 * first version at ring epoch 0, then its name; a refusal changes nothing. */
static void born_fn(void) {}
static void born_fn2(void) {}
static int g_resolved;
static void count_resolve(void) { g_resolved++; }
static void *born_migrate(void *old) { return old; }
static void born_stop(void *actor) { (void)actor; }

static march_hcr_unit born_unit(const char *name, void *fn) {
    march_hcr_unit u = { .fn = fn, .impl_hash = "born1", .kind = MARCH_NATIVE,
                         .ring_idx = -1, .born_name = name };
    return u;
}

static void test_activate_registers_born_unit(void) {
    printf("-- an activation registers its born units --\n");
    g_resolved = 0;
    uint32_t count0 = march_dispatch_count();
    march_hcr_unit u[3] = {
        { .slot = SLOT_BORN_KNOWN, .fn = (void *)v2_dispatch, .impl_hash = "known2",
          .kind = MARCH_NATIVE, .ring_idx = -1, .resolve_fn = count_resolve },
        born_unit("New.f", (void *)born_fn),
        born_unit("New.f2", (void *)born_fn2) };
    u[1].resolve_fn = count_resolve;   /* one image: one resolve function */
    u[2].resolve_fn = count_resolve;
    int e = march_hcr_activate(u, 3, 0, 0, 0, NULL);
    CHECK(e > 0, "the activation succeeds");
    uint32_t id = 0, id2 = 0;
    CHECK(march_dispatch_name_to_id("New.f", &id) && id >= march_dispatch_base_count(),
          "New.f is findable at an id past base_count");
    CHECK(march_dispatch_name_to_id("New.f2", &id2) && id2 == id + 1,
          "New.f2 at the next id");
    CHECK(u[1].slot == id && u[2].slot == id2, "the units' slots are filled in");
    CHECK(march_dispatch_count() == count0 + 2, "count grew by the two born units");
    CHECK(march_dispatch_epoch(id, march_dispatch_current(id)) == 0,
          "the first version is at ring epoch 0");
    CHECK(e > 0 && march_dispatch_born_epoch(id) == (uint32_t)e,
          "born_epoch is the activation's epoch");
    CHECK(e > 0 && march_dispatch_display_epoch(id, march_dispatch_current(id)) == (uint32_t)e,
          "and is the displayed epoch");
    const char *bh = march_dispatch_baseline_hash(id);
    CHECK(bh && bh[0] == '\0', "a born slot has no baseline hash");
    uint32_t v = 99;
    CHECK(march_dispatch_enter(id, &v) == (void *)born_fn, "enter reaches the born fn");
    march_dispatch_leave(id, v);
    CHECK(g_resolved == 1, "the image's resolve function ran once");
    CHECK(strcmp(march_dispatch_impl_hash(SLOT_BORN_KNOWN,
                                          march_dispatch_current(SLOT_BORN_KNOWN)),
                 "known2") == 0, "the known unit was committed too");
}

static void test_born_unit_keeps_its_setup(void) {
    printf("-- a born unit's on_stop and handle --\n");
    march_hcr_unit b = born_unit("New.g", (void *)born_fn);
    b.on_stop_fn = born_stop;
    b.handle = (void *)(uintptr_t)0x4a11;   /* never dlclose'd: retained */
    CHECK(march_hcr_activate(&b, 1, 0, 0, 0, NULL) > 0, "born New.g");
    uint32_t id = 0;
    CHECK(march_dispatch_name_to_id("New.g", &id), "New.g registered");
    CHECK(march_dispatch_on_stop(id, march_dispatch_current(id)) == born_stop,
          "the first version carries the unit's on_stop");
    march_hcr_unit k = { .slot = id, .fn = (void *)born_fn2, .impl_hash = "g2",
                         .kind = MARCH_NATIVE, .ring_idx = -1 };
    CHECK(march_hcr_activate(&k, 1, 0, 0, 0, NULL) > 0, "a second deploy of the now-known slot");
    CHECK(march_dispatch_current(id) == (uint32_t)k.ring_idx, "the second version is current");
    CHECK(march_dispatch_on_stop(id, march_dispatch_current(id)) == born_stop,
          "on_stop is copied forward from the first version");
}

static void test_born_units_skip_prechecks(void) {
    printf("-- a batch of only born units, with live non-HCR actors --\n");
    reset();
    atomic_store(&g_gate_open, 1);
    atomic_store(&g_plain_handled, 0);
    /* A regular actor (no dispatch slot: meta dispatch id 0) with an on_stop
     * registered: what hcr_snapshot(0) would find for a unit whose slot is
     * still 0. */
    int64_t *clo = (int64_t *)march_alloc(24);
    void (*fnp)(void *, void *, void *) = plain_apply;
    memcpy(&clo[2], &fnp, sizeof fnp);
    static int64_t stop_clo[] = {INT64_MAX, 0, 0};
    stop_clo[2] = (int64_t)(uintptr_t)old_stop;
    march_register_actor_on_stop(clo, stop_clo);
    int64_t *a = (int64_t *)march_alloc(48);
    a[2] = (int64_t)(uintptr_t)clo;
    a[3] = 1;
    int64_t *st = (int64_t *)march_alloc(24);
    a[4] = (int64_t)(uintptr_t)st;
    march_spawn(a);
    send(a, MSG_INC);
    wait_until(&g_plain_handled, 1, 3000);
    march_hcr_unit b[2] = { born_unit("New.h", (void *)born_fn),
                            born_unit("New.h2", (void *)born_fn2) };
    /* A state change with a migration and no on_stop: refused for a known
     * slot that has actors with on_stop callbacks; a born slot has none. */
    b[0].state_changed = 1; b[0].migrate_fn = born_migrate;
    int e = march_hcr_activate(b, 2, 0, 0, 0, NULL);
    CHECK(e > 0, "activates (no MARCH_HCR_ERROR from the on_stop pre-check)");
    uint32_t id = 0;
    CHECK(march_dispatch_name_to_id("New.h", &id) && id == b[0].slot, "New.h registered");
    send(a, MSG_INC);
    wait_until(&g_plain_handled, 2, 3000);
    sleep_ms(20);
    /* It does get the deploy's epoch marker, as every live actor does
     * (test_non_hcr_actor_advances); a slot-0 actor never runs a state
     * migration, so the born unit's migrate_fn cannot reach it either way. */
    CHECK(atomic_load(&g_plain_handled) == 2, "the regular actor still runs");
    march_kill(a);
}

static void test_wait_registers_nothing(void) {
    printf("-- an activation that waits registers nothing --\n");
    /* Fill the known slot's ring (baseline + two more) and pin every version:
     * no ring version is free or reclaimable, so the activation waits. */
    CHECK(march_dispatch_publish(SLOT_BORN_WAIT, (void *)v1_dispatch, "w-b", NULL, MARCH_NATIVE) >= 0
          && march_dispatch_publish(SLOT_BORN_WAIT, (void *)v1_dispatch, "w-c", NULL, MARCH_NATIVE) >= 0,
          "ring filled");
    uint32_t pinned[MARCH_MAX_LIVE_VERSIONS];
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++)
        CHECK(march_dispatch_enter_version(SLOT_BORN_WAIT, i, &pinned[i]) != NULL,
              "version pinned");
    uint32_t count0 = march_dispatch_count(), epoch0 = march_epoch_current();
    march_hcr_unit u[2] = {
        { .slot = SLOT_BORN_WAIT, .fn = (void *)v2_dispatch, .impl_hash = "wait2",
          .kind = MARCH_NATIVE, .ring_idx = -1 },
        born_unit("New.w", (void *)born_fn) };
    march_hcr_wait w;
    CHECK(march_hcr_activate(u, 2, 0, 0, 0, &w) == MARCH_HCR_WAIT, "the activation waits");
    uint32_t id = 0;
    CHECK(march_dispatch_count() == count0, "count is unchanged");
    CHECK(!march_dispatch_name_to_id("New.w", &id), "New.w is not findable");
    CHECK(march_epoch_current() == epoch0, "the epoch is unchanged");
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++)
        march_dispatch_leave(SLOT_BORN_WAIT, pinned[i]);
    u[1].slot = 0;
    int e = march_hcr_activate(u, 2, 0, 0, 0, NULL);
    CHECK(e > 0, "after the pins are released it activates");
    CHECK(march_dispatch_name_to_id("New.w", &id) && id == count0, "New.w registered at the next id");
    CHECK(march_dispatch_epoch(id, march_dispatch_current(id)) == 0, "at ring epoch 0");
    CHECK(e > 0 && march_dispatch_born_epoch(id) == (uint32_t)e, "born at the retry's epoch");
}

static void test_slot_limit_registers_nothing(void) {
    printf("-- an activation past the slot limit registers nothing --\n");
    uint32_t count0 = march_dispatch_count(), epoch0 = march_epoch_current();
    uint32_t cur0 = march_dispatch_current(SLOT_BORN_LIMIT);
    march_dispatch_set_max_slots_for_test(march_dispatch_base_count());
    march_hcr_unit u[2] = {
        { .slot = SLOT_BORN_LIMIT, .fn = (void *)v2_dispatch, .impl_hash = "limit2",
          .kind = MARCH_NATIVE, .ring_idx = -1 },
        born_unit("New.l", (void *)born_fn) };
    CHECK(march_hcr_activate(u, 2, 0, 0, 0, NULL) == MARCH_HCR_SLOT_LIMIT,
          "the activation answers MARCH_HCR_SLOT_LIMIT");
    march_dispatch_set_max_slots_for_test(0);
    int staged = 0;
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++) {
        const char *h = march_dispatch_impl_hash(SLOT_BORN_LIMIT, i);
        if (h && strcmp(h, "limit2") == 0) staged = 1;
    }
    CHECK(!staged, "the known unit's slot has no staged version");
    CHECK(march_dispatch_current(SLOT_BORN_LIMIT) == cur0, "its current version is unchanged");
    CHECK(march_dispatch_count() == count0, "count is unchanged");
    uint32_t id = 0;
    CHECK(!march_dispatch_name_to_id("New.l", &id), "New.l is not findable");
    CHECK(march_epoch_current() == epoch0, "the epoch is unchanged");
}

/* Step 0 refuses a born unit whose name is already registered, and two born
 * units with one name, before anything changes: no count growth, no epoch,
 * no staged version on the known unit's slot. */
static void test_born_name_guard(void) {
    printf("-- a born unit with a known or repeated name is refused --\n");
    uint32_t known = 0;
    CHECK(march_dispatch_name_to_id("New.f", &known), "New.f was registered earlier");
    uint32_t count0 = march_dispatch_count(), epoch0 = march_epoch_current();
    uint32_t cur0 = march_dispatch_current(SLOT_BORN_LIMIT);
    march_hcr_unit u[2] = {
        { .slot = SLOT_BORN_LIMIT, .fn = (void *)v2_dispatch, .impl_hash = "guard2",
          .kind = MARCH_NATIVE, .ring_idx = -1 },
        born_unit("New.f", (void *)born_fn2) };
    CHECK(march_hcr_activate(u, 2, 0, 0, 0, NULL) == MARCH_HCR_ERROR,
          "a born unit naming a registered function is refused");
    march_hcr_unit d[3] = {
        { .slot = SLOT_BORN_LIMIT, .fn = (void *)v2_dispatch, .impl_hash = "guard2",
          .kind = MARCH_NATIVE, .ring_idx = -1 },
        born_unit("New.dup", (void *)born_fn),
        born_unit("New.dup", (void *)born_fn2) };
    CHECK(march_hcr_activate(d, 3, 0, 0, 0, NULL) == MARCH_HCR_ERROR,
          "two born units with one name are refused");
    int staged = 0;
    for (uint32_t i = 0; i < MARCH_MAX_LIVE_VERSIONS; i++) {
        const char *h = march_dispatch_impl_hash(SLOT_BORN_LIMIT, i);
        if (h && strcmp(h, "guard2") == 0) staged = 1;
    }
    CHECK(!staged, "the known unit's slot has no staged version");
    CHECK(march_dispatch_current(SLOT_BORN_LIMIT) == cur0, "its current version is unchanged");
    CHECK(march_dispatch_count() == count0, "count is unchanged");
    uint32_t id = 0;
    CHECK(!march_dispatch_name_to_id("New.dup", &id), "New.dup is not findable");
    CHECK(march_dispatch_name_to_id("New.f", &id) && id == known, "New.f keeps its slot");
    CHECK(march_dispatch_enter(known, &id) == (void *)born_fn, "New.f still reaches its fn");
    march_dispatch_leave(known, id);
    CHECK(march_epoch_current() == epoch0, "the epoch is unchanged");
}

static void test_main(void) {
    /* This C harness is an external deployment controller, not compiled
     * March user code. Its fresh actors/sends intentionally follow current. */
    march_proc *controller = march_sched_current();
    uint32_t held = atomic_exchange(&controller->code_epoch, 0);
    march_epoch_unpin(held);
    test_stop_migration();
    test_queued_messages_run_on_old_code();
    test_every_actor_is_migrated();
    test_old_epoch_spawn_gets_marker();
    test_non_hcr_actor_advances();
    test_soft_deadline_forces_marker();
    test_soft_deadline_drops_old_format();
    test_second_deploy_while_draining();
    test_held_proc_defers_marker();
    test_early_advance_keeps_fifo();
    test_migrate_msg_converts();
    test_migrate_msg_chains();
    test_full_drop_new_mailbox();
    test_hard_deadline_kills();
    test_hard_deadline_cancels_tasks();
    test_dropped_remote_delivery_reports_origin();
    test_spawn_hold_precedes_marker();
    test_dead_held_actor_releases_pin();
    test_dead_actor_releases_pins();
    test_activate_registers_born_unit();
    test_born_unit_keeps_its_setup();
    test_born_units_skip_prechecks();
    test_wait_registers_nothing();
    test_slot_limit_registers_nothing();
    test_born_name_guard();
    march_hcr_counters c; march_hcr_counters_get(&c);
    printf("-- counters: deferred=%lld converted=%lld dropped=%lld killed=%lld "
           "advances=%lld early=%lld forced=%lld lost=%lld --\n",
           (long long)c.deferred, (long long)c.converted, (long long)c.dropped,
           (long long)c.killed, (long long)c.advances, (long long)c.early,
           (long long)c.forced, (long long)c.markers_lost);
    CHECK(c.markers_lost == 0, "the lost-marker fallback was never needed");
    /* Every marker consumed or disposed: nothing leaked. */
    long end = now_ms() + 2000;
    while (march_hcr_markers_live() != 0 && now_ms() < end) march_sched_yield();
    CHECK(march_hcr_markers_live() == 0, "no epoch marker leaked");
    CHECK(march_migrate_msgs_live() == 0, "no legacy migrate message leaked");
}

/* ── A deploy must not stop the process from exiting ─────────────────────
 * (specs/progress/2026-09-25-dd-review-marker-blocks-shutdown-in-nested-receive.md)
 * One actor's handler blocks in a nested receive(); main returns, either
 * straight away (the control) or after one activation, which queues a
 * marker behind the blocked handler.  A nested receive cannot take the
 * marker, so the shutdown endgame must still stop the actor: before the fix
 * the scheduler counted the marker as deliverable mail, never stopped the
 * daemon, and spun in its idle loop for ever.  Run in a child process (a
 * hang cannot be observed from inside), with alarm() turning it into
 * SIGALRM. */
static int g_nested_deploy;
static void nested_exit_main(void) {
    void *a = new_actor(SLOT_NESTED);
    send(a, MSG_NESTED);
    sleep_ms(20);                       /* the handler is parked in receive() */
    if (g_nested_deploy)
        activate_ex(SLOT_NESTED, (void *)v2_dispatch, NULL, 0, NULL, 0, 0);
    sleep_ms(20);
}

static int run_nested_exit_child(const char *self, const char *mode) {
    pid_t pid;
    char *argv[] = { (char *)self, (char *)mode, NULL };
    if (posix_spawn(&pid, self, NULL, NULL, argv, environ) != 0) return -1;
    int st = 0;
    if (waitpid(pid, &st, 0) < 0) return -1;
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    return 128 + (WIFSIGNALED(st) ? WTERMSIG(st) : 0);
}

static void register_slots(void) {
    static const char *names[N_SLOTS] = {
        NULL, "Ord_dispatch", "Many_dispatch", "Drain_dispatch",
        "DrainFmt_dispatch", "Busy_dispatch", "Hold_dispatch",
        "Early_dispatch", "Convert_dispatch", "Full_dispatch",
        "Hard_dispatch", "Death_dispatch", "Tasks_dispatch", "Origin_dispatch", "Child_dispatch", "Spawner_dispatch",
        "Nested_dispatch", "SpawnOld_dispatch", "PlainDeploy_dispatch", "Stop_dispatch", "Stop_on_stop",
        "Chain_dispatch", "ChainGap_dispatch", "BornKnown.f", "BornWait.f",
        "BornLimit.f" };
    march_dispatch_init(N_SLOTS);
    for (uint32_t i = 1; i < N_SLOTS; i++) {
        march_dispatch_register_name(i, names[i]);
        march_dispatch_publish(i, i == SLOT_STOP_CALLBACK ? (void *)old_stop_bare
                                                       : (void *)v1_dispatch,
                               "v1", NULL, MARCH_NATIVE);
    }
}

int main(int argc, char **argv) {
    if (argc > 1 && (strcmp(argv[1], "nested-exit") == 0
                     || strcmp(argv[1], "nested-exit-deploy") == 0)) {
        alarm(10);
        g_nested_deploy = strcmp(argv[1], "nested-exit-deploy") == 0;
        register_slots();
        march_spawn_main(nested_exit_main);
        march_run_scheduler();
        return 0;
    }
    printf("=== HCR epoch model: markers, drains, holds, early advance ===\n\n");
    register_slots();
    march_spawn_main(test_main);
    march_run_scheduler();
    printf("-- a process with an actor in a nested receive() exits after a deploy --\n");
    int control = run_nested_exit_child(argv[0], "nested-exit");
    int deploy = run_nested_exit_child(argv[0], "nested-exit-deploy");
    printf("     control exit=%d deploy exit=%d (142 = SIGALRM: hung)\n", control, deploy);
    CHECK(control == 0, "without a deploy the process exits");
    CHECK(deploy == 0, "after a deploy the process still exits");
    printf("\n=== Results: %d passed, %d failed ===\n", g_pass, g_fail);
    return g_fail ? 1 : 0;
}

/* Escaping closures retain their creation epoch until their last reference. */
#include "march_runtime.h"
#include "march_scheduler.h"
#include "march_dispatch.h"
#include <assert.h>
#include <stdio.h>
extern void march_panic(void *);
static int old_fn(void) { return 11; }
static int new_fn(void) { return 22; }
static void *make_closure(void *apply) {
    void *p = march_alloc(24);
    *(void **)((char *)p + 16) = apply;
    march_clo_capture_epoch(p);
    return p;
}
static int64_t apply(void *clo, int64_t ignored) {
    (void)ignored;
    march_clo_frame_enter(clo);
    uint32_t v;
    int (*f)(void) = march_dispatch_enter_unit(1, &v);
    int value = f();
    march_dispatch_leave_unit(1, v);
    march_frame_leave();
    return value;
}
static int64_t panic_apply(void *clo, int64_t ignored) {
    (void)ignored;
    march_clo_frame_enter(clo);
    march_frame_own_closure(clo);
    /* Recursive self aliases can own another reference in the same frame. */
    march_incrc(clo);
    march_frame_own_closure(clo);
    march_panic(march_string_lit("closure panic", 13));
    return 0;
}
static void run(void) {
    int64_t before = march_epoch_pins(1);
    void *clo = make_closure((void *)apply);
    assert(march_epoch_pins(1) == before + 1);
    assert(march_epoch_reserve(2) == 0);
    assert(march_dispatch_publish_epoch(1, (void *)new_fn, "new", "new ABI", 0, 2) >= 0);
    march_epoch_advance(2);
    before--; /* activation releases the former global current-epoch pin */
    march_frame_enter(2);
    assert(march_sched_current_epoch() == 2);
    assert(apply(clo, 0) == 11);
    assert(march_sched_current_epoch() == 2);
    void *new_clo = make_closure((void *)apply);
    assert(apply(new_clo, 0) == 22);
    march_clo_release(new_clo);
    march_frame_leave();
    march_clo_release(clo);
    assert(march_epoch_pins(1) == before);
    /* Unwinding an apply frame releases that call's pin, not the closure's. */
    void *bad = make_closure((void *)panic_apply);
    int64_t held = march_epoch_pins(1);
    march_incrc(bad); /* retain the test's reference across the consuming call */
    void *mark = march_frame_mark();
    void *result = march_try_call_val(bad);
    assert(((march_hdr *)result)->tag == 1);
    assert(march_frame_mark() == mark);
    assert(march_epoch_pins(1) == held);
    assert(march_rc_peek(bad) == 1);
    march_clo_release(bad);
    assert(march_epoch_pins(1) == before);
    void *unique_bad = make_closure((void *)panic_apply);
    result = march_try_call_val(unique_bad);
    assert(((march_hdr *)result)->tag == 1);
    assert(march_epoch_pins(1) == before);
    puts("closure creation epochs, fresh work, lifetime and panic cleanup passed");
}
static void pressure(void) {
    /* No actor/main frame protects epoch 1 here: the escaping closure is its
     * only holder after advancing current. Recycle the other ring slots. */
    march_dispatch_init(2);
    march_epoch_reset_for_test();
    march_dispatch_publish(1, (void *)old_fn, "old", "old ABI", 0);
    void *clo = make_closure((void *)apply);
    for (uint32_t e = 2; e < 32; e++) {
        assert(march_epoch_reserve(e) == 0);
        assert(march_dispatch_publish_epoch(1, (void *)new_fn, "new", "new ABI", 0, e) >= 0);
        march_epoch_advance(e);
        assert(march_epoch_pins(1) == 1);
        assert(apply(clo, 0) == 11);
    }
    march_clo_release(clo);
    assert(march_epoch_pins(1) == 0);
    puts("escaping closure alone survives repeated ring reclamation pressure");
}
/* Fresh work (march_work_fresh_enter): a server calls one boot-time closure per
 * request.  Inside a fresh-work frame its boundary calls reach the newest
 * version with the same ABI; an ABI change keeps the closure's own version. */
static int new_fn_epoch(void) { return 20 + (int)march_frame_epoch(); }
static int abi_changed_fn(void) { return 33; }
static int64_t apply_outer(void *clo, int64_t inner) {
    /* A plug closure calling another boot-time closure (HttpServer's pipeline
     * calling a plug): the inner apply frame keeps the promotion. */
    march_clo_frame_enter(clo);
    int64_t r = apply((void *)inner, 0);
    march_frame_leave();
    return r;
}
static int64_t fresh_call(void *clo) {
    void *mark = march_frame_mark();
    assert(march_work_fresh_enter() == 1);
    int64_t r = apply(clo, 0);
    march_frame_unwind(mark);
    assert(march_frame_mark() == mark);
    return r;
}
static void fresh_work(void) {
    march_dispatch_init(2);
    march_epoch_reset_for_test();
    march_dispatch_publish(1, (void *)old_fn, "old", "abi-A", 0);
    void *clo = make_closure((void *)apply);
    void *inner = make_closure((void *)apply);
    void *outer = make_closure((void *)apply_outer);

    assert(march_epoch_reserve(2) == 0);
    assert(march_dispatch_publish_epoch(1, (void *)new_fn_epoch, "new", "abi-A", 0, 2) >= 0);
    march_epoch_advance(2);
    int64_t pins1 = march_epoch_pins(1), pins2 = march_epoch_pins(2);

    /* Outside fresh work the closure still runs its creation epoch's code. */
    assert(apply(clo, 0) == 11);
    /* Fresh work: same ABI, so the epoch-2 version runs, in an epoch-2 frame. */
    assert(fresh_call(clo) == 22);
    /* Nested boot-time closures inherit the promotion. */
    {
        void *mark = march_frame_mark();
        assert(march_work_fresh_enter() == 1);
        assert(apply_outer(outer, (int64_t)inner) == 22);
        march_frame_unwind(mark);
    }
    assert(march_epoch_pins(1) == pins1 && march_epoch_pins(2) == pins2);

    /* An ABI change at the newest epoch: old code must not call it, so the
     * closure keeps its own version even inside fresh work. */
    assert(march_epoch_reserve(3) == 0);
    assert(march_dispatch_publish_epoch(1, (void *)abi_changed_fn, "abi", "abi-B", 0, 3) >= 0);
    march_epoch_advance(3);
    pins1 = march_epoch_pins(1);
    int64_t pins3 = march_epoch_pins(3);
    assert(fresh_call(clo) == 11);
    /* A closure built by epoch-3 code calls epoch-3 code either way. */
    march_frame_enter(3);
    void *new_clo = make_closure((void *)apply);
    march_frame_leave();
    assert(apply(new_clo, 0) == 33);
    assert(fresh_call(new_clo) == 33);
    assert(march_epoch_pins(1) == pins1 && march_epoch_pins(3) == pins3 + 1); /* new_clo */

    march_clo_release(clo);
    march_clo_release(outer);
    march_clo_release(inner);
    march_clo_release(new_clo);
    assert(march_epoch_pins(1) == 0);
    puts("fresh work promotes boot-time closures to the newest same-ABI version");
}
int main(void) {
    march_dispatch_init(2);
    march_dispatch_publish(1, (void *)old_fn, "old", "old ABI", 0);
    march_spawn_main(run);
    march_run_scheduler();
    pressure();
    fresh_work();
}

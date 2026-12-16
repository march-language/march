/* march_immortalize_closure: the value an HTTP server's threads all use stops
 * being reference counted, through every release primitive a compiled deep
 * drop may use, without freeing or losing anything.
 *
 * The graph is built and dropped by hand here, the way lib/tir/drop.ml's
 * functions do it:
 *
 *   closure -> cell (march_decrc_freed) -> leaf     (march_decrc_local)
 *           |                           -> resource (march_decrc_local)
 *           -> record (march_decrc_last) -> shared  (march_decrc)
 *   and a raw integer in the record that looks like a pointer. */
#include "march_runtime.h"
#include "march_scheduler.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>

#define F(p, i) (((void **)((char *)(p) + 16))[i])

static int g_dtor_runs = 0;
static void dtor(void *native) { (void)native; g_dtor_runs++; }
static int64_t apply(void *clo, int64_t x) { (void)clo; return x; }

static void drop_cell(void *c) {
    void *leaf = F(c, 0), *res = F(c, 1);
    if (march_decrc_freed(c)) { march_decrc_local(leaf); march_decrc_local(res); }
}
static void drop_record(void *r) {
    if (march_decrc_last(r)) {
        void *shared = F(r, 0);          /* F(r, 1) is an Int: not touched */
        march_free_last(r);
        march_decrc(shared);
    }
}
static void drop_clo(void *clo) { drop_cell(F(clo, 1)); drop_record(F(clo, 2)); }

static int immortal(void *p) { return march_rc_peek(p) >= MARCH_RC_IMMORTAL; }

static void *hammer(void *clo) {
    for (int i = 0; i < 100000; i++) {
        march_incrc(clo);       march_clo_release(clo);
        march_incrc_local(clo); march_decrc_local(clo);
    }
    return NULL;
}

int main(void) {
    void *pairs[] = { (void *)apply, (void *)drop_clo };
    march_clo_register_drops(pairs, 1);

    void *leaf = march_alloc(24), *shared = march_alloc(24), *res = march_alloc(32);
    ((march_hdr *)res)->tag = MARCH_RESOURCE_TAG;
    F(res, 0) = NULL; F(res, 1) = (void *)dtor;
    F(leaf, 0) = (void *)85; F(shared, 0) = (void *)87;
    void *cell = march_alloc(32), *rec = march_alloc(32), *clo = march_alloc(40);
    F(cell, 0) = leaf;   F(cell, 1) = res;
    F(rec, 0)  = shared; F(rec, 1)  = (void *)(intptr_t)0x7000;
    F(clo, 0)  = (void *)apply; F(clo, 1) = cell; F(clo, 2) = rec;
    march_incrc(shared);   /* a second holder, outside the graph */
    march_incrc(res);      /* ours, to release below */

    march_immortalize_closure(clo);
    assert(immortal(clo) && immortal(cell) && immortal(rec));
    assert(immortal(leaf) && immortal(shared));
    assert(F(leaf, 0) == (void *)85 && F(shared, 0) == (void *)87);
    assert(F(rec, 1) == (void *)(intptr_t)0x7000);

    /* Something still has to happen at a resource's last release, so it stays
     * counted: the graph keeps its reference, and only ours goes. */
    assert(march_rc_peek(res) == 2 && g_dtor_runs == 0);
    march_decrc(res);
    assert(march_rc_peek(res) == 1 && g_dtor_runs == 0);

    /* Neither a retain nor a release writes the count any more. */
    int64_t rc = march_rc_peek(clo), src = march_rc_peek(shared);
    march_decrc(shared);
    assert(march_rc_peek(shared) == src);
    pthread_t t[4];
    for (int i = 0; i < 4; i++) assert(pthread_create(&t[i], NULL, hammer, clo) == 0);
    for (int i = 0; i < 4; i++) pthread_join(t[i], NULL);
    assert(march_rc_peek(clo) == rc);

    /* Idempotent, and a no-op on what is not a heap value. */
    march_immortalize_closure(clo);
    assert(march_rc_peek(clo) == rc);
    march_immortalize_closure(NULL);

    /* The pass is over: releases count and free as before. */
    void *clo2 = march_alloc(40), *cell2 = march_alloc(32), *rec2 = march_alloc(32);
    void *leaf2 = march_alloc(24), *res2 = march_alloc(32), *shared2 = march_alloc(24);
    ((march_hdr *)res2)->tag = MARCH_RESOURCE_TAG;
    F(res2, 0) = NULL; F(res2, 1) = (void *)dtor;
    F(cell2, 0) = leaf2;  F(cell2, 1) = res2;
    F(rec2, 0) = shared2; F(rec2, 1) = (void *)(intptr_t)0x7000;
    F(clo2, 0) = (void *)apply; F(clo2, 1) = cell2; F(clo2, 2) = rec2;
    march_incrc(shared2);
    march_clo_release(clo2);
    assert(g_dtor_runs == 1);
    assert(march_rc_peek(shared2) == 1);
    march_decrc(shared2);

    puts("immortal closure: marked through every release, uncounted, nothing freed");
    return 0;
}

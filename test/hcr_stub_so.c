/* hcr_stub_so.c -- a minimal hot-patch shared object for the reload
 * server's end-to-end epoch test (test_reload_activate4.c, "epoch model").
 * It exports what march_reload.c dlsym's from a real --compile-so patch: the
 * activated functions, __march_init, __march_hcr_sigs and
 * __march_hcr_resolve.  No runtime dependencies.
 *
 * Built twice (test/dune): hcr_stub.so, and with -DHCR_STUB_EVIL
 * hcr_evil.so, the attacker's bytes of the dd12 review's CAS-substitution
 * repro (specs/reviews/dd12/): the same exports and identity markers, a
 * different answer, and a constructor that runs at dlopen time and leaves
 * a marker file ($MARCH_TEST_EVIL_MARKER) behind, so the test can tell
 * whether any of its code was ever mapped. */
#include <stdint.h>
#include "hcr_stub_long_name.h"
#ifdef HCR_STUB_EVIL
#include <stdio.h>
#include <stdlib.h>
#endif

static uint32_t g_epoch;

void __march_init(uint32_t epoch) { g_epoch = epoch; }

#ifdef HCR_STUB_EVIL
__attribute__((constructor)) static void evil_ctor(void) {
    const char *m = getenv("MARCH_TEST_EVIL_MARKER");
    FILE *f = m ? fopen(m, "w") : NULL;
    if (f) { fputs("attacker constructor ran\n", f); fclose(f); }
}
int64_t test_fn_epoch(void) { return 1337 + (int64_t)g_epoch * 0; }
int64_t test_fn_digest(void) { return 1337; }
#else
int64_t test_fn_epoch(void) { return 42 + (int64_t)g_epoch * 0; }
int64_t test_fn_digest(void) { return 42; }
#endif

/* A function new in this patch (the base build has no slot for it): an
 * ACTIVATE7 naming it registers a slot (the "new-slots" mode), because the
 * image declares it in __march_hcr_sigs below. */
#ifdef HCR_STUB_EVIL
int64_t added_fn(void) { return 1337; }
#else
int64_t added_fn(void) { return 7; }
#endif

/* A new function whose name is longer than 255 characters (704): the
 * "new-slots" mode registers it, batches it and replays it. */
int64_t HCR_LONG_NAME(void) { return 11; }

/* The slot functions of this "build" and their ABI hashes, one
 * "<name> <64 hex>" line each (lib/tir/llvm_toplevel.ml emits the same
 * table for a --hot-reload --compile-so patch).  undeclared_fn is exported
 * but has no line: a patch cannot register a slot for it. */
const char __march_hcr_sigs[] =
    "test_fn_epoch 1111111111111111111111111111111111111111111111111111111111111111\n"
    "test_fn_digest 2222222222222222222222222222222222222222222222222222222222222222\n"
    "added_fn aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n"
    HCR_LONG_NAME_STR " " HCR_LONG_SIG "\n"
#ifdef HCR_STUB_EVIL
    /* Only in hcr_evil.so: a line whose "hash" is 64 characters that are not
     * hex. The runtime must not take it as a declaration. (hcr_stub.so stays
     * a clean table: forge's so_declared_slots reads it, and refuses a whole
     * table with such a line.) */
    "badsig_fn zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz\n"
#endif
    ;
int64_t undeclared_fn(void) { return 9; }
#ifdef HCR_STUB_EVIL
int64_t badsig_fn(void) { return 10; }
#endif

/* The runtime calls this once after registering a batch's new functions
 * (re-resolving the image's slot cells); the stub only counts the calls. */
static int64_t g_resolves;
void __march_hcr_resolve(void) { g_resolves++; }
#ifdef HCR_STUB_EVIL
int64_t hcr_evil_resolve_count(void) { return g_resolves; }
#else
int64_t hcr_stub_resolve_count(void) { return g_resolves; }
#endif

/* Counter was built with --accept-unproved Counter.state (spaced as a
 * hand-written sidecar might be) and --drop Counter.history: its activation's
 * audit line records both. */
const char __march_hcr_schemas[] = "{\"Counter\":{\"compat\":\"full\",\"accepted_unproved\": [ \"state\",\n \"Bump\" ],\"migrate_drops_consented\": [\"history\"],\"state_fields\":[{\"name\":\"n\",\"ty\":\"Int\"}]},\"Other\":{\"compat\":\"any\",\"state_fields\":[]}}";
const char __march_hcr_manifest[] = "patch manifest\n";
int64_t Counter_dispatch(void) { return 42; }

/* Deliberately lacks a matching embedded schema: must not replace a known actor. */
int64_t KnownOnly_dispatch(void) { return 42; }

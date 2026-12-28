/* runtime/march_h2_fields.h — what HTTP/2 and HTTP/3 check alike.
 *
 * NOT part of the public API.  A request's fields arrive one at a time from
 * either protocol's header compression, are checked against RFC 9113 §8 (RFC
 * 9114 §4 says the same), and become one march_h2_request_t.  Defined in
 * march_h2_conn.c. */
#ifndef MARCH_H2_FIELDS_H
#define MARCH_H2_FIELDS_H

#include "march_h2_conn.h"
#include "march_hpack.h"

#include <stddef.h>
#include <stdint.h>

enum { PS_METHOD, PS_SCHEME, PS_PATH, PS_AUTHORITY, PS_N };

typedef struct { size_t no, nl, vo, vl; } hb_field_t;

/* The fields of one header block so far. */
typedef struct {
    int      trailers;     /* a trailer block: no pseudo-headers, nothing kept */
    int      malformed;
    int      regular_seen;
    march_hpack_buf_t bytes;
    hb_field_t *f; size_t nf, fcap;
    long     ps_off[PS_N]; size_t ps_len[PS_N];
    int      has_cl;
    uint64_t cl;
    size_t   list_bytes;   /* RFC 9113 §6.5.2 counting */
    size_t   cookie_bytes; size_t ncookies;
    int      nomem;
} march_h2_fields_t;

void march_h2_fields_init(march_h2_fields_t *x, int trailers);
void march_h2_fields_free(march_h2_fields_t *x);
/* Add one field ([ud] is the march_h2_fields_t).  Always 0: what is wrong with
 * it is in x->malformed and x->nomem, since the decoder must go on. */
int  march_h2_fields_emit(void *ud, const uint8_t *name, size_t nl,
                          const uint8_t *value, size_t vl, int never_indexed);

/* The request the fields describe, for stream [sid]; the caller owns it.
 * BUILD_400: well formed, but its host is missing, doubled or unusable. */
enum { BUILD_OK = 0, BUILD_MALFORMED, BUILD_400, BUILD_NOMEM };
int  march_h2_fields_request(const march_h2_fields_t *x, uint64_t sid, march_h2_request_t **out);

/* What becomes of a response field. */
enum {
    RF_STABLE = 0,    /* the same from one response to the next: indexed, and remembered */
    RF_DATE,          /* as RF_STABLE; and we add no Date of our own */
    RF_VARIES,        /* differs per response: never put in the table, where it would
                       * push out the fields that do repeat */
    RF_SECRET,        /* never indexed (RFC 7541 §7.1.3) */
    RF_DROP,          /* connection management, or replaced by ours */
};
int  march_h2_resp_field_kind(const march_h2_field_t *f, int head_only);
/* Whether a name or value holds CR, LF or NUL, or a name is empty. */
int  march_h2_fields_bad(const march_h2_field_t *f, size_t n);

/* The Date header's value for now.  Valid until this thread's next call. */
const char *march_http_date(size_t *len);

#endif

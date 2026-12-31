/* The byte form of a tree, written by the March side of lib/inproc and read by
   March_wire.Ast_bytes.  Linked into the frontend library, not into the
   compiler.  The format is described in lib/wire/gen/gen_wire.ml ("Bytes").

   One buffer per thread: a call runs on its own thread from start to end. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { int64_t rc; int32_t tag, pad; int64_t len; char data[]; } str; /* march_string */

static _Thread_local unsigned char *buf;
static _Thread_local size_t len, cap;
static _Thread_local const str *file; /* the file name of the last span */

static void grow(size_t n) {
    if (cap - len >= n) return;
    size_t c = cap ? cap : 65536;
    while (c - len < n) c *= 2;
    unsigned char *b = realloc(buf, c);
    if (!b) { fputs("march frontend: out of memory\n", stderr); abort(); }
    buf = b;
    cap = c;
}

static inline void varint(uint64_t v) {
    while (v >= 128) { buf[len++] = (unsigned char)(v | 128); v >>= 7; }
    buf[len++] = (unsigned char)v;
}
static inline uint64_t zigzag(int64_t n) { return ((uint64_t)n << 1) ^ (uint64_t)(n >> 63); }
static void bytes(const str *s) {
    grow((size_t)s->len + 10);
    varint((uint64_t)s->len);
    memcpy(buf + len, s->data, (size_t)s->len);
    len += (size_t)s->len;
}

void march_wire_tag(int64_t n) { grow(10); varint((uint64_t)n); }
void march_wire_int(int64_t n) { grow(10); varint(zigzag(n)); }
void march_wire_float(double d) { grow(8); memcpy(buf + len, &d, 8); len += 8; }
void march_wire_str(const str *s) { bytes(s); }

void march_wire_span(const str *f, int64_t l, int64_t c, int64_t el, int64_t ec) {
    grow(64);
    /* The tree being written holds `f`, so the same address is the same name. */
    if (f == file) buf[len++] = 0;
    else { buf[len++] = 1; bytes(f); file = f; grow(64); }
    varint(zigzag(l));
    varint(zigzag(c));
    varint(zigzag(el - l));
    varint(zigzag(ec));
}

/* Hand the buffer to the caller, who frees it, and start a new one. */
unsigned char *march_wire_take(size_t *n) {
    unsigned char *b = buf;
    *n = len;
    buf = NULL;
    len = cap = 0;
    file = NULL;
    return b;
}

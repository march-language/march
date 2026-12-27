/**
 * march_runtime_wasm.c — Minimal March runtime for wasm32-unknown-unknown.
 *
 * This is a stripped-down runtime for browser WASM targets.  It provides:
 *   - Bump allocator by default, with an opt-in host-driven tracing heap
 *   - Opt-in reference counts for native-array copy-on-write
 *   - String operations (lit, concat, eq, conversion, etc.)
 *   - `~H` holes, with the native runtime's own escapers (march_ctx_escape.c)
 *   - Math builtins (wasm intrinsics, or host imports with MARCH_WASM_HOST_MATH)
 *   - Float boxes, native float and int arrays, and __multi3
 *   - Panic (calls __wasm_unreachable)
 *   - No actors, no networking, no file I/O, no threads
 *
 * Compiled with: clang --target=wasm32-unknown-unknown -nostdlib -DMARCH_WASM
 */

#include <stdint.h>
#include <stddef.h>

/* ── Minimal libc stubs (no libc in wasm32-unknown-unknown -nostdlib) ── */

void *memset(void *s, int c, size_t n) {
    unsigned char *p = (unsigned char *)s;
    while (n--) *p++ = (unsigned char)c;
    return s;
}

void *memcpy(void *dst, const void *src, size_t n) {
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s2 = (const unsigned char *)src;
    while (n--) *d++ = *s2++;
    return dst;
}

void *memmove(void *dst, const void *src, size_t n) {
    unsigned char *d = (unsigned char *)dst;
    const unsigned char *s2 = (const unsigned char *)src;
    if (d < s2) {
        while (n--) *d++ = *s2++;
    } else {
        d += n; s2 += n;
        while (n--) *--d = *--s2;
    }
    return dst;
}

/* ── Memory management ──────────────────────────────────────────────── */

#if defined(MARCH_WASM_TRACING_HEAP)
#include "march_wasm_heap.h"
#elif defined(MARCH_WASM_EXTERNAL_ALLOC)
/* The embedder provides zeroed, 8-byte-aligned storage in this module's
   linear memory and is responsible for keeping live objects allocated. */
extern void *march_alloc(int64_t sz);
#else
/* Simple bump allocator over WASM linear memory.
   WASM pages are 64KB.  We grow as needed via __builtin_wasm_memory_grow. */

static unsigned char *heap_ptr = 0;
static unsigned char *heap_end = 0;

static void ensure_heap(size_t needed) {
    if (heap_ptr == 0) {
        /* First allocation: start at 1MB offset to avoid collisions with stack/data */
        int pages = __builtin_wasm_memory_size(0);
        heap_ptr = (unsigned char *)(pages * 65536);
        heap_end = heap_ptr;
    }
    while ((size_t)(heap_end - heap_ptr) + needed > (size_t)(heap_end - (unsigned char*)0)) {
        /* Simplified: just grow by enough pages */
        int grow_pages = (needed / 65536) + 2;
        int old = __builtin_wasm_memory_grow(0, grow_pages);
        if (old < 0) __builtin_trap();  /* OOM */
        heap_end = (unsigned char *)((old + grow_pages) * 65536);
    }
}

/* Bump allocator — allocated memory is never freed (GC TBD for WASM). */
void *march_alloc(int64_t sz) {
    size_t align_sz = (((size_t)sz + 7) & ~(size_t)7);  /* 8-byte align */
    if (heap_ptr == 0 || heap_ptr + align_sz > heap_end) {
        int grow_pages = (align_sz / 65536) + 2;
        int old_pages = __builtin_wasm_memory_size(0);
        int result = __builtin_wasm_memory_grow(0, grow_pages);
        if (result < 0) __builtin_trap();
        if (heap_ptr == 0) {
            heap_ptr = (unsigned char *)(old_pages * 65536);
        }
        heap_end = (unsigned char *)((old_pages + grow_pages) * 65536);
    }
    unsigned char *p = heap_ptr;
    heap_ptr += align_sz;
    /* Zero-initialize, then one reference as march_runtime.c gives (tag = 0,
       fields = 0). */
    for (size_t i = 0; i < align_sz; i++) p[i] = 0;
    if (align_sz >= 8) *(int64_t *)p = 1;
    return p;
}
#endif

/* Ownership counts, kept as the native runtime keeps them (march_runtime.c),
 * for every heap object: compiled code reuses a cell in place when its count
 * is one (FBIP's inline check), a native array set writes in place on the
 * same test, and a last-reference drop hands a record's fields their own
 * references back.  Counting only arrays left a shared record or constructor
 * cell at its birth count of one, so FBIP rebuilt it in place under another
 * holder, and a record's drop never released its fields, so an array read out
 * of a record was copied by every set.  The allocator still controls
 * reclamation: nothing here frees memory.  Follow the object header and
 * immortal count in march_runtime.h; a count of zero (a cell built by this
 * runtime without one) or an immortal one is never counted and so never
 * unique.  (MARCH_WASM_ARRAY_RC, which once enabled counting for arrays only,
 * is accepted and no longer changes anything.) */
static int64_t *heap_refs(void *p) {
    uintptr_t addr = (uintptr_t)p;
    if (addr == 0 || (addr & 7) != 0) return NULL;
    uint64_t memory_bytes = (uint64_t)__builtin_wasm_memory_size(0) << 16;
    if (memory_bytes < 16 || (uint64_t)addr > memory_bytes - 16) return NULL;
    int64_t *refs = p;
    return *refs > 0 && *refs < (INT64_C(1) << 40) ? refs : NULL;
}

void march_incrc(void *p) {
    int64_t *refs = heap_refs(p);
    if (refs) ++*refs;
}

/* One when this was the last reference: the caller releases the children. */
int64_t march_decrc_freed(void *p) {
    int64_t *refs = heap_refs(p);
    return refs && --*refs == 0;
}

void march_decrc(void *p) { (void)march_decrc_freed(p); }
void march_incrc_local(void *p) { march_incrc(p); }
void march_decrc_local(void *p) { march_decrc(p); }
int64_t march_decrc_last(void *p) { return march_decrc_freed(p); }
void    march_free_last(void *p) { (void)p; }

/* A deep drop past a fixed nesting depth (march_runtime.c): the outermost call
 * drains a queue and a call made while it does only queues, so releasing a
 * deeply nested value (a parsed JSON document) takes bounded stack.  A panic
 * traps the instance, so there is no interrupted drain to reset. */
typedef struct { void *p; void (*f)(void *); } wasm_drop_item;
static wasm_drop_item *drop_q;
static size_t drop_len, drop_cap;
static int drop_draining;
void march_drop_nested(void *child, void (*drop)(void *)) {
    if (drop_draining) {
        if (drop_len == drop_cap) {
            size_t cap = drop_cap ? drop_cap * 2 : 256;
            wasm_drop_item *q = march_alloc((int64_t)(cap * sizeof *q));
            memcpy(q, drop_q, drop_len * sizeof *q);
            drop_q = q;
            drop_cap = cap;
        }
        drop_q[drop_len++] = (wasm_drop_item){ child, drop };
        return;
    }
    drop_draining = 1;
    drop(child);
    while (drop_len > 0) {
        wasm_drop_item it = drop_q[--drop_len];
        it.f(it.p);
    }
    drop_draining = 0;
#ifdef MARCH_WASM_TRACING_HEAP
    /* Nothing roots the queue between calls, so a collection may take it. */
    drop_q = 0;
    drop_cap = 0;
#endif
}
void    march_drop_depth_reset(void) {}
void  march_clo_param_own(void *p) { (void)p; }
void  march_clo_release(void *p) { (void)p; }
void  march_clo_register_drops(void **pairs, int64_t n) { (void)pairs; (void)n; }
void *march_clo_float_arg(void *p) { (void)p; return 0; }
void  march_free(void *p) { (void)p; }
/* A TCO loop's pending-drop list (see march_runtime.h): every release it could
   record is a no-op here, so nothing is recorded and the drain does nothing. */
void *march_tco_defer_push(void *buf, void (*release)(void *), void *v) {
    (void)release; (void)v; return buf;
}
void  march_tco_defer_drain(void *buf) { (void)buf; }

/* ── String representation ──────────────────────────────────────────── */

/* March strings: 16-byte heap header + 8-byte length slot + 8-byte data ptr slot.
   This matches the object layout: offset 0 = RC (i64), offset 8 = tag (i32) + pad,
   offset 16 = field[0] (length as i64), offset 24 = field[1] (ptr to chars).

   For WASM island boundary, the JS glue uses a simpler 4-byte-prefix format
   for passing strings across the WASM/JS boundary.  The runtime strings are
   the internal representation; the island exports handle conversion. */

typedef struct {
    int64_t rc;
    int32_t tag;
    int32_t pad;
    int64_t length;
    char   *data;
} march_string;

/* Every string carries this tag, as natively, so that a value whose type was
 * erased can be told from a constructor cell.  Build a string only through
 * march_string_lit. */
#define MARCH_STRING_TAG ((int32_t)-1)

void *march_string_lit(const char *s, int64_t len) {
    march_string *str = (march_string *)march_alloc(sizeof(march_string));
    str->tag = MARCH_STRING_TAG;
    str->length = len;
    str->data = (char *)s;  /* string literals live in static data segment */
    return str;
}

/* Get-or-create the single shared march_string for one literal site — the
 * form codegen emits for `ALit (LitString _)`.  See march_runtime.h for why
 * literals must not allocate per evaluation. No atomics or immortal RC are
 * needed here because this runtime never releases the cached header.
 * Custom allocators that reclaim storage must keep cached headers live. */
void *march_string_lit_static(const char *s, int64_t len, void **cell) {
    if (*cell) return *cell;
    *cell = march_string_lit(s, len);
#ifdef MARCH_WASM_TRACING_HEAP
    march_wasm_heap_pin_literal(*cell);
#endif
    return *cell;
}

/* See march_runtime.h.  Single-threaded and never releases the cached
 * string, like march_string_lit_static above. */
void *march_module_let_string(void **cell, void *(*init)(void)) {
    if (*cell) return *cell;
    *cell = init();
#ifdef MARCH_WASM_TRACING_HEAP
    march_wasm_heap_pin_literal(*cell);
#endif
    return *cell;
}

/* See march_runtime.h.  The compiler does not emit a call of this for
 * wasm32 (Llvm_toplevel.once_fn): this runtime has no marking pass.  Kept so
 * the symbol exists; it computes the value each time. */
void *march_module_let_value(void **cell, void *(*init)(void), void (*drop)(void *)) {
    (void)cell; (void)drop;
    return init();
}

int64_t march_string_eq(void *a, void *b) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    if (sa->length != sb->length) return 0;
    for (int64_t i = 0; i < sa->length; i++) {
        if (sa->data[i] != sb->data[i]) return 0;
    }
    return 1;
}

void *march_string_concat(void *a, void *b) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    int64_t new_len = sa->length + sb->length;
    char *buf = (char *)march_alloc(new_len + 1);
    for (int64_t i = 0; i < sa->length; i++) buf[i] = sa->data[i];
    for (int64_t i = 0; i < sb->length; i++) buf[sa->length + i] = sb->data[i];
    buf[new_len] = '\0';
    return march_string_lit(buf, new_len);
}

/* Interpolation passes a borrowed array of strings. Copy each part once so
 * the bump allocator does not retain intermediate concatenated prefixes. */
void *march_string_concat_n(int64_t n, void **parts) {
    uint64_t length = 0;
    for (int64_t i = 0; i < n; i++) {
        const march_string *part = parts[i];
        if (part->length < 0 ||
            __builtin_add_overflow(length, (uint64_t)part->length, &length))
            __builtin_trap();
    }
    if (length > SIZE_MAX - 8 || length >= INT64_MAX) __builtin_trap();

    char *buffer = march_alloc(length + 1);
    char *out = buffer;
    for (int64_t i = 0; i < n; i++) {
        const march_string *part = parts[i];
        memcpy(out, part->data, part->length);
        out += part->length;
    }
    *out = '\0';
    return march_string_lit(buffer, length);
}

void *march_string_concat3(void *a, void *b, void *c) {
    void *parts[] = { a, b, c };
    return march_string_concat_n(3, parts);
}

int64_t march_string_byte_length(void *s) {
    return ((march_string *)s)->length;
}

/* The byte at [i], 0..255, or -1 when [i] is out of range (march_runtime.c). */
int64_t march_string_byte_at(void *s, int64_t i) {
    march_string *ss = (march_string *)s;
    if (!ss || i < 0 || i >= ss->length) return -1;
    return (int64_t)(unsigned char)ss->data[i];
}

int64_t march_string_is_empty(void *s) {
    return ((march_string *)s)->length == 0 ? 1 : 0;
}

/* ── Numeric → String conversion ────────────────────────────────────── */

/* Minimal int-to-string without libc sprintf */
static int i64_to_buf(int64_t n, char *buf) {
    if (n == 0) { buf[0] = '0'; return 1; }
    int neg = 0;
    uint64_t v;
    if (n < 0) { neg = 1; v = (uint64_t)(-n); } else { v = (uint64_t)n; }
    char tmp[21];
    int len = 0;
    while (v > 0) { tmp[len++] = '0' + (char)(v % 10); v /= 10; }
    int pos = 0;
    if (neg) buf[pos++] = '-';
    for (int i = len - 1; i >= 0; i--) buf[pos++] = tmp[i];
    return pos;
}

void *march_int_to_string(int64_t n) {
    char buf[22];
    int len = i64_to_buf(n, buf);
    char *data = (char *)march_alloc(len + 1);
    for (int i = 0; i < len; i++) data[i] = buf[i];
    data[len] = '\0';
    return march_string_lit(data, len);
}

/* march_float_to_string is below, after the big integers it needs. */

void *march_bool_to_string(int64_t b) {
    if (b) return march_string_lit("true", 4);
    return march_string_lit("false", 5);
}

/* ── String search/manipulation stubs ───────────────────────────────── */

/* march_string_to_int is with the other option-returning builtins below. */

/* Boxed List has a tag at byte 8 and fields at bytes 16 and 24. */
typedef struct wasm_string_list {
    int64_t rc;
    int32_t tag, pad;
    march_string *head;
#if UINTPTR_MAX == UINT32_MAX
    int32_t head_pad;
#endif
    struct wasm_string_list *tail;
} wasm_string_list;

_Static_assert(offsetof(wasm_string_list, head) == 16 &&
               offsetof(wasm_string_list, tail) == 24, "March List layout");

void *march_string_join(void *list, void *sep) {
    const wasm_string_list *first = list;
    if (!first->tag) return march_string_lit("", 0);
    const march_string *separator = sep;

    /* The bump allocator keeps every allocation. Size the result before
     * copying so no intermediate string retains a copy of an earlier prefix. */
    uint64_t length = first->head->length;
    for (const wasm_string_list *node = first->tail; node->tag; node = node->tail) {
        uint64_t added = (uint64_t)separator->length + (uint64_t)node->head->length;
        if (__builtin_add_overflow(length, added, &length)) __builtin_trap();
    }
    if (length > SIZE_MAX - 8 || length >= INT64_MAX) __builtin_trap();
    char *buffer = march_alloc(length + 1);
    char *out = buffer;
    for (const wasm_string_list *node = first; node->tag; node = node->tail) {
        if (node != first) {
            memcpy(out, separator->data, separator->length);
            out += separator->length;
        }
        memcpy(out, node->head->data, node->head->length);
        out += node->head->length;
    }
    *out = '\0';
    return march_string_lit(buffer, length);
}

/* Extended string builtins — minimal implementations */
int64_t march_string_contains(void *s, void *sub) {
    march_string *str = (march_string *)s;
    march_string *sub_s = (march_string *)sub;
    if (sub_s->length == 0) return 1;
    if (sub_s->length > str->length) return 0;
    for (int64_t i = 0; i <= str->length - sub_s->length; i++) {
        int match = 1;
        for (int64_t j = 0; j < sub_s->length; j++) {
            if (str->data[i+j] != sub_s->data[j]) { match = 0; break; }
        }
        if (match) return 1;
    }
    return 0;
}

int64_t march_string_starts_with(void *s, void *prefix) {
    march_string *str = (march_string *)s;
    march_string *pre = (march_string *)prefix;
    if (pre->length > str->length) return 0;
    for (int64_t i = 0; i < pre->length; i++) {
        if (str->data[i] != pre->data[i]) return 0;
    }
    return 1;
}

int64_t march_string_ends_with(void *s, void *suffix) {
    march_string *str = (march_string *)s;
    march_string *suf = (march_string *)suffix;
    if (suf->length > str->length) return 0;
    int64_t off = str->length - suf->length;
    for (int64_t i = 0; i < suf->length; i++) {
        if (str->data[off + i] != suf->data[i]) return 0;
    }
    return 1;
}

/* Remaining string stubs — return empty or identity for now */
void *march_string_slice(void *s, int64_t start, int64_t len) {
    march_string *str = (march_string *)s;
    /* Clamp exactly like march_string_slice in march_runtime.c (and the
       interpreter): a negative start is 0, start past the end is the end,
       a negative len is 0, an over-long len stops at the end. */
    int64_t slen = str->length;
    if (start < 0) start = 0;
    if (start > slen) start = slen;
    if (len < 0) len = 0;
    if (len > slen - start) len = slen - start;
    if (len == 0) return march_string_lit("", 0);
    char *data = (char *)march_alloc(len + 1);
    for (int64_t i = 0; i < len; i++) data[i] = str->data[start + i];
    data[len] = '\0';
    return march_string_lit(data, len);
}

/* ── String builtins that return new strings, lists or options ─────────────
 *
 * Each matches the function of the same name in march_runtime.c: the same
 * result for the same bytes.  Until 2026-12-16 these were stubs (split gave an
 * empty list, trim/replace/case/pad/repeat/reverse gave their input back,
 * to_float and last_index_of gave None), so a browser program that parsed
 * text computed wrong results without any error.
 *
 * Results use the representations compiled code reads, on every target:
 *   Option(Int)             None = null, Some(n) = the slot word for n (wasm_int_slot)
 *   Option(String / tuple)  None = null, Some(p) = p itself
 *   Option(Float)           a cell: tag 0 = None, tag 1 = Some(boxed Float)
 * A wasm32 pointer is 32 bits wide, so the tagged word holds 31 bits: an
 * Int outside [-2^30, 2^30) is a box there (wasm_int_slot), as compiled code
 * builds it.
 *
 * A result never points into its argument's bytes: with the tracing heap
 * (MARCH_WASM_TRACING_HEAP) a string's bytes are their own allocation. */

static void *wasm_nil(void);
static void *wasm_cons(void *head, void *tail);
void *march_alloc_float(double v);

/* A new string holding a copy of [len] bytes at [src]. */
static void *wasm_str_new(const char *src, int64_t len) {
    if (len <= 0) return march_string_lit("", 0);
    char *data = (char *)march_alloc(len + 1);
    memcpy(data, src, (size_t)len);
    data[len] = '\0';
    return march_string_lit(data, len);
}

/* A new string of [len] bytes for the caller to fill; [*out] is its buffer. */
static void *wasm_str_buf(int64_t len, char **out) {
    if (len < 0 || len >= INT64_MAX - 8 || (uint64_t)len > SIZE_MAX - 16) __builtin_trap();
    char *data = (char *)march_alloc(len + 1);
    data[len] = '\0';
    *out = data;
    return march_string_lit(data, len);
}

static int wasm_bytes_eq(const char *a, const char *b, int64_t n) {
    for (int64_t i = 0; i < n; i++) if (a[i] != b[i]) return 0;
    return 1;
}

/* Byte offset of the first [needle] in [hay] at or after [from], or -1.
 * [nlen] must be positive. */
static int64_t wasm_find(const char *hay, int64_t hlen, const char *needle,
                         int64_t nlen, int64_t from) {
    for (int64_t i = from; i + nlen <= hlen; i++)
        if (hay[i] == needle[0] && wasm_bytes_eq(hay + i, needle, nlen)) return i;
    return -1;
}

static void *wasm_int_slot(int64_t n);

/* Some(n): the slot word for n (a tagged word, or on wasm32 a box for an Int
 * outside [-2^30, 2^30)).  None when n is outside March's Int range. */
static void *wasm_some_int(int64_t n) {
    if (n < -(INT64_C(1) << 62) || n >= (INT64_C(1) << 62)) return (void *)0;
    return wasm_int_slot(n);
}

/* Returns Option(Int).  The grammar every backend shares: the whole string,
 * by length, is `[+-]?[0-9]+` (no whitespace, no `_`, no radix prefix). */
void *march_string_to_int(void *s) {
    march_string *str = (march_string *)s;
    const char *p = str->data, *e = str->data + str->length;
    int neg = 0;
    if (p < e && (*p == '+' || *p == '-')) { neg = *p == '-'; p++; }
    if (p == e) return (void *)0;
    uint64_t acc = 0;
    for (; p < e; p++) {
        if (*p < '0' || *p > '9') return (void *)0;
        uint64_t d = (uint64_t)(*p - '0');
        /* Past 2^62 the value is out of range on every target. Checked
         * BEFORE the multiply, so acc * 10 + d cannot wrap uint64. */
        if (acc > ((UINT64_C(1) << 62) - d) / 10) return (void *)0;
        acc = acc * 10 + d;
    }
    return wasm_some_int(neg ? -(int64_t)acc : (int64_t)acc);
}

/* Length of the UTF-8 piece at d[0..n): see march_utf8_piece_len in
 * march_runtime.c.  An invalid byte is a piece of its own. */
static int64_t wasm_utf8_piece_len(const unsigned char *d, int64_t n) {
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

/* The list is built front to back: each new cell is hung on the one before
 * it, and the last gets Nil.  No scratch array, which this runtime could not
 * give back. */
typedef struct { void *first; void *last; } wasm_list_builder;

static void wasm_list_push(wasm_list_builder *b, void *head) {
    void *cell = wasm_cons(head, (void *)0);
    if (b->last) *(void **)((char *)b->last + 24) = cell; else b->first = cell;
    b->last = cell;
}

static void *wasm_list_finish(wasm_list_builder *b) {
    void *nil = wasm_nil();
    if (!b->last) return nil;
    *(void **)((char *)b->last + 24) = nil;
    return b->first;
}

/* Returns List(String).  An empty separator splits into UTF-8 code points;
 * adjacent separators give empty fields; the result is never empty except
 * for ("", ""). */
void *march_string_split(void *s, void *sep) {
    march_string *ss = (march_string *)s;
    march_string *sp = (march_string *)sep;
    wasm_list_builder b = { 0, 0 };
    if (sp->length == 0) {
        const unsigned char *d = (const unsigned char *)ss->data;
        for (int64_t i = 0; i < ss->length; ) {
            int64_t k = wasm_utf8_piece_len(d + i, ss->length - i);
            wasm_list_push(&b, wasm_str_new(ss->data + i, k));
            i += k;
        }
        return wasm_list_finish(&b);
    }
    int64_t start = 0;
    for (;;) {
        int64_t at = wasm_find(ss->data, ss->length, sp->data, sp->length, start);
        if (at < 0) break;
        wasm_list_push(&b, wasm_str_new(ss->data + start, at - start));
        start = at + sp->length;
    }
    wasm_list_push(&b, wasm_str_new(ss->data + start, ss->length - start));
    return wasm_list_finish(&b);
}

/* Returns Option((String, String)): the text before and after the first
 * separator.  None when there is none, or when the separator is empty. */
void *march_string_split_first(void *s, void *sep) {
    march_string *ss = (march_string *)s;
    march_string *sp = (march_string *)sep;
    if (sp->length == 0) return (void *)0;
    int64_t at = wasm_find(ss->data, ss->length, sp->data, sp->length, 0);
    if (at < 0) return (void *)0;
    char *tup = march_alloc(32);            /* tag 0, two fields */
    *(void **)(tup + 16) = wasm_str_new(ss->data, at);
    *(void **)(tup + 24) = wasm_str_new(ss->data + at + sp->length,
                                         ss->length - at - sp->length);
    return tup;
}

/* Replace the first [old] (count 1) or every one (count -1).  An empty [old]
 * replaces nothing. */
static void *wasm_replace(march_string *ss, march_string *so, march_string *sn, int all) {
    if (so->length == 0) return wasm_str_new(ss->data, ss->length);
    int64_t hits = 0;
    for (int64_t i = 0; ; ) {
        int64_t at = wasm_find(ss->data, ss->length, so->data, so->length, i);
        if (at < 0) break;
        hits++;
        if (!all) break;
        i = at + so->length;
    }
    if (hits == 0) return wasm_str_new(ss->data, ss->length);
    int64_t grown, total;
    if (__builtin_mul_overflow(hits, sn->length - so->length, &grown) ||
        __builtin_add_overflow(ss->length, grown, &total)) __builtin_trap();
    char *out;
    void *r = wasm_str_buf(total, &out);
    int64_t i = 0;
    while (hits-- > 0) {
        int64_t at = wasm_find(ss->data, ss->length, so->data, so->length, i);
        memcpy(out, ss->data + i, (size_t)(at - i));
        out += at - i;
        memcpy(out, sn->data, (size_t)sn->length);
        out += sn->length;
        i = at + so->length;
    }
    memcpy(out, ss->data + i, (size_t)(ss->length - i));
    return r;
}

void *march_string_replace(void *s, void *old, void *new_) {
    return wasm_replace(s, old, new_, 0);
}

void *march_string_replace_all(void *s, void *old, void *new_) {
    return wasm_replace(s, old, new_, 1);
}

/* ASCII only, as natively: a byte of a multi-byte character is left alone. */
static void *wasm_map_case(march_string *ss, unsigned char first, int delta) {
    if (ss->length == 0) return march_string_lit("", 0);
    char *out;
    void *r = wasm_str_buf(ss->length, &out);
    for (int64_t i = 0; i < ss->length; i++) {
        unsigned char u = (unsigned char)ss->data[i];
        out[i] = (char)((unsigned char)(u - first) < 26u ? (unsigned char)(u + delta) : u);
    }
    return r;
}

void *march_string_to_lowercase(void *s) { return wasm_map_case(s, 'A', 32); }
void *march_string_to_uppercase(void *s) { return wasm_map_case(s, 'a', -32); }

static int wasm_is_ws(char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r'; }

static void *wasm_trim(march_string *ss, int front, int back) {
    int64_t start = 0, end = ss->length;
    if (front) while (start < end && wasm_is_ws(ss->data[start])) start++;
    if (back) while (end > start && wasm_is_ws(ss->data[end - 1])) end--;
    return wasm_str_new(ss->data + start, end - start);
}

void *march_string_trim(void *s) { return wasm_trim(s, 1, 1); }
void *march_string_trim_start(void *s) { return wasm_trim(s, 1, 0); }
void *march_string_trim_end(void *s) { return wasm_trim(s, 0, 1); }

void *march_string_repeat(void *s, int64_t n) {
    march_string *ss = (march_string *)s;
    if (n <= 0 || ss->length == 0) return march_string_lit("", 0);
    int64_t total;
    if (__builtin_mul_overflow(ss->length, n, &total)) __builtin_trap();
    char *out;
    void *r = wasm_str_buf(total, &out);
    for (int64_t i = 0; i < n; i++) memcpy(out + i * ss->length, ss->data, (size_t)ss->length);
    return r;
}

/* Byte order reversed, as natively (not code points). */
void *march_string_reverse(void *s) {
    march_string *ss = (march_string *)s;
    if (ss->length == 0) return march_string_lit("", 0);
    char *out;
    void *r = wasm_str_buf(ss->length, &out);
    for (int64_t i = 0; i < ss->length; i++) out[i] = ss->data[ss->length - 1 - i];
    return r;
}

/* Pad to [width] BYTES with the first byte of [fill] (a space if it is empty). */
static void *wasm_pad(march_string *ss, int64_t width, march_string *sf, int left) {
    if (ss->length >= width) return wasm_str_new(ss->data, ss->length);
    int64_t pad = width - ss->length;
    char fc = sf->length > 0 ? sf->data[0] : ' ';
    char *out;
    void *r = wasm_str_buf(width, &out);
    char *text = left ? out + pad : out;
    char *fill = left ? out : out + ss->length;
    memcpy(text, ss->data, (size_t)ss->length);
    for (int64_t i = 0; i < pad; i++) fill[i] = fc;
    return r;
}

void *march_string_pad_left(void *s, int64_t w, void *f) { return wasm_pad(s, w, f, 1); }
void *march_string_pad_right(void *s, int64_t w, void *f) { return wasm_pad(s, w, f, 0); }

/* Code points: every byte that is not a UTF-8 continuation byte. */
int64_t march_string_grapheme_count(void *s) {
    march_string *ss = (march_string *)s;
    int64_t count = 0;
    for (int64_t i = 0; i < ss->length; i++)
        if ((ss->data[i] & 0xC0) != 0x80) count++;
    return count;
}

/* Returns Option(Int): the byte offset of the first [sub]; an empty [sub] is
 * found at 0. */
void *march_string_index_of(void *s, void *sub) {
    march_string *ss = (march_string *)s;
    march_string *su = (march_string *)sub;
    if (su->length == 0) return wasm_some_int(0);
    int64_t at = wasm_find(ss->data, ss->length, su->data, su->length, 0);
    return at < 0 ? (void *)0 : wasm_some_int(at);
}

/* Returns Option(Int): the byte offset of the last [sub]; an empty [sub] is
 * found at the end. */
void *march_string_last_index_of(void *s, void *sub) {
    march_string *ss = (march_string *)s;
    march_string *su = (march_string *)sub;
    if (su->length == 0) return wasm_some_int(ss->length);
    for (int64_t i = ss->length - su->length; i >= 0; i--)
        if (wasm_bytes_eq(ss->data + i, su->data, su->length)) return wasm_some_int(i);
    return (void *)0;
}

/* ── Char builtins ──────────────────────────────────────────────────────
 *
 * A Char is a one-byte String.  As natively: only the first byte is looked at,
 * ASCII only, and an empty string answers 0 (or ""). */
static int wasm_char(void *c) {
    march_string *sc = (march_string *)c;
    return sc->length == 0 ? -1 : (unsigned char)sc->data[0];
}
static int wasm_is_digit(int ch) { return ch >= '0' && ch <= '9'; }
static int wasm_is_upper(int ch) { return ch >= 'A' && ch <= 'Z'; }
static int wasm_is_lower(int ch) { return ch >= 'a' && ch <= 'z'; }

void *march_char_from_int(int64_t n) {
    char c = (char)(n & 0xFF);
    return wasm_str_new(&c, 1);
}
int64_t march_char_to_int(void *c) { int ch = wasm_char(c); return ch < 0 ? 0 : ch; }
int64_t march_char_is_digit(void *c) { return wasm_is_digit(wasm_char(c)); }
int64_t march_char_is_uppercase(void *c) { return wasm_is_upper(wasm_char(c)); }
int64_t march_char_is_lowercase(void *c) { return wasm_is_lower(wasm_char(c)); }
int64_t march_char_is_alpha(void *c) {
    int ch = wasm_char(c);
    return wasm_is_upper(ch) || wasm_is_lower(ch);
}
int64_t march_char_is_alphanumeric(void *c) {
    int ch = wasm_char(c);
    return wasm_is_upper(ch) || wasm_is_lower(ch) || wasm_is_digit(ch);
}
int64_t march_char_is_whitespace(void *c) {
    int ch = wasm_char(c);
    return ch == ' ' || (ch >= '\t' && ch <= '\r');
}
void *march_char_to_uppercase(void *c) {
    int ch = wasm_char(c);
    return ch < 0 ? march_string_lit("", 0) : march_char_from_int(wasm_is_lower(ch) ? ch - 32 : ch);
}
void *march_char_to_lowercase(void *c) {
    int ch = wasm_char(c);
    return ch < 0 ? march_string_lit("", 0) : march_char_from_int(wasm_is_upper(ch) ? ch + 32 : ch);
}

/* One String per BYTE, as natively (a code point of several bytes is split). */
void *march_string_chars(void *s) {
    march_string *ss = (march_string *)s;
    wasm_list_builder b = { 0, 0 };
    for (int64_t i = 0; i < ss->length; i++)
        wasm_list_push(&b, wasm_str_new(ss->data + i, 1));
    return wasm_list_finish(&b);
}

void *march_string_from_chars(void *chars) {
    return march_string_join(chars, march_string_lit("", 0));
}

/* ── string_to_float ────────────────────────────────────────────────────────
 *
 * The native runtime checks the grammar (march_float_syntax_ok) and lets
 * strtod compute the value.  There is no strtod here, so the value is
 * computed below, correctly rounded (to nearest, ties to even, gradual
 * underflow) as strtod rounds it: the digits become one big integer, a
 * decimal exponent is applied exactly (a multiplication, or a floor division
 * that remembers whether anything was cut off), and the top 53 bits are
 * rounded once. */

static int wasm_ascii_ieq(const char *p, const char *word, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        unsigned char u = (unsigned char)p[i];
        if ((char)((unsigned char)(u - 'A') < 26u ? u + 32 : u) != word[i]) return 0;
    }
    return 1;
}

/* A copy of march_float_syntax_ok (march_runtime.c): the grammar of #1178. */
static int wasm_float_syntax_ok(const char *p, int64_t n) {
    const char *e = p + n;
    while (p < e && (*p == ' ' || (*p >= '\t' && *p <= '\r'))) p++;
    if (p < e && (*p == '+' || *p == '-')) p++;
    if (p == e) return 0;
    if (*p == 'i' || *p == 'I') {
        int64_t r = e - p;
        if (r == 3) return wasm_ascii_ieq(p, "inf", 3);
        if (r == 8) return wasm_ascii_ieq(p, "infinity", 8);
        return 0;
    }
    if (*p == 'n' || *p == 'N') {
        if (e - p < 3 || !wasm_ascii_ieq(p, "nan", 3)) return 0;
        p += 3;
        if (p == e) return 1;
        if (*p++ != '(') return 0;
        while (p < e && ((*p >= '0' && *p <= '9') || (*p >= 'a' && *p <= 'z')
                         || (*p >= 'A' && *p <= 'Z') || *p == '_')) p++;
        return p + 1 == e && *p == ')';
    }
    int hex = 0;
    if (e - p >= 2 && p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) { hex = 1; p += 2; }
#define WASM_FLT_DIGIT(c) (((c) >= '0' && (c) <= '9') || \
    (hex && (((c) >= 'a' && (c) <= 'f') || ((c) >= 'A' && (c) <= 'F'))))
    int digits = 0;
    while (p < e && WASM_FLT_DIGIT(*p)) { p++; digits++; }
    if (p < e && *p == '.') {
        p++;
        while (p < e && WASM_FLT_DIGIT(*p)) { p++; digits++; }
    }
#undef WASM_FLT_DIGIT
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

/* An unsigned integer of up to WASM_BIG_LIMBS 32-bit limbs, least significant
 * first.  800 digits times 10^400, or shifted left for a division by 5^1200,
 * stays under 5,600 bits. */
#define WASM_BIG_LIMBS 192
#define WASM_FLT_MAX_DIGITS 800
typedef struct { uint32_t limb[WASM_BIG_LIMBS]; int n; } wasm_big;

static void wasm_big_mul_add(wasm_big *b, uint32_t mul, uint32_t add) {
    uint64_t carry = add;
    for (int i = 0; i < b->n; i++) {
        uint64_t v = (uint64_t)b->limb[i] * mul + carry;
        b->limb[i] = (uint32_t)v;
        carry = v >> 32;
    }
    if (carry) {
        if (b->n == WASM_BIG_LIMBS) __builtin_trap();
        b->limb[b->n++] = (uint32_t)carry;
    }
}

/* b = floor(b / div); returns the remainder. */
static uint32_t wasm_big_div(wasm_big *b, uint32_t div) {
    uint64_t rem = 0;
    for (int i = b->n - 1; i >= 0; i--) {
        uint64_t v = (rem << 32) | b->limb[i];
        b->limb[i] = (uint32_t)(v / div);
        rem = v % div;
    }
    while (b->n > 0 && b->limb[b->n - 1] == 0) b->n--;
    return (uint32_t)rem;
}

static void wasm_big_shl_limbs(wasm_big *b, int limbs) {
    if (b->n == 0 || limbs == 0) return;
    if (b->n + limbs > WASM_BIG_LIMBS) __builtin_trap();
    for (int i = b->n - 1; i >= 0; i--) b->limb[i + limbs] = b->limb[i];
    for (int i = 0; i < limbs; i++) b->limb[i] = 0;
    b->n += limbs;
}

static int64_t wasm_big_bits(const wasm_big *b) {
    if (b->n == 0) return 0;
    return (int64_t)(b->n - 1) * 32 + (32 - __builtin_clz(b->limb[b->n - 1]));
}

static int wasm_big_bit(const wasm_big *b, int64_t i) {
    return i >= 0 && i < (int64_t)b->n * 32 ? (int)((b->limb[i >> 5] >> (i & 31)) & 1) : 0;
}

static double wasm_pow2(int64_t k) {          /* 2^k, k in [-1022, 1023] */
    uint64_t bits = (uint64_t)(k + 1023) << 52;
    double d;
    memcpy(&d, &bits, 8);
    return d;
}

/* (b + a fraction in [0,1) that is nonzero iff [sticky]) * 2^[exp2], rounded
 * to the nearest double, ties to even. */
static double wasm_big_to_double(const wasm_big *b, int64_t exp2, int sticky) {
    int64_t bl = wasm_big_bits(b);
    if (bl == 0) return 0.0;
    int64_t top = bl + exp2;                  /* the value lies in [2^(top-1), 2^top) */
    if (top > 1024) return __builtin_inf();
    int64_t keep = top + 1074 < 53 ? top + 1074 : 53;   /* fewer bits once subnormal */
    if (keep < 0) return 0.0;
    int64_t shift = bl - keep;
    uint64_t q = 0;
    if (shift <= 0) {
        for (int64_t i = bl - 1; i >= 0; i--) q = (q << 1) | (uint64_t)wasm_big_bit(b, i);
        shift = 0;
    } else {
        for (int64_t i = bl - 1; i >= shift; i--) q = (q << 1) | (uint64_t)wasm_big_bit(b, i);
        int below = sticky;
        for (int64_t i = shift - 2; i >= 0 && !below; i--) below = wasm_big_bit(b, i);
        if (wasm_big_bit(b, shift - 1) && (below || (q & 1))) q++;
    }
    /* q has at most 54 bits, so the conversion is exact; the product is a
     * representable double (or overflows to infinity, as it should), and
     * scaling in two halves keeps each power of two a normal double. */
    int64_t k = exp2 + shift;
    int64_t k1 = k / 2;
    return (double)q * wasm_pow2(k1) * wasm_pow2(k - k1);
}

/* The value of a string wasm_float_syntax_ok accepted. */
static double wasm_float_value(const char *p, const char *e) {
    while (*p == ' ' || (*p >= '\t' && *p <= '\r')) p++;
    int neg = 0;
    if (*p == '+' || *p == '-') { neg = *p == '-'; p++; }
    double v;
    if (*p == 'i' || *p == 'I') {
        v = __builtin_inf();
    } else if (*p == 'n' || *p == 'N') {
        v = __builtin_nan("");
    } else {
        int hex = e - p >= 2 && p[0] == '0' && (p[1] == 'x' || p[1] == 'X');
        if (hex) p += 2;
        uint32_t base = hex ? 16 : 10;
        static wasm_big big;                  /* single-threaded; too large for the stack */
        big.n = 0;
        int kept = 0, sticky = 0, seen_point = 0;
        int64_t scale = 0;                    /* power of the base to apply to the kept digits */
        for (; p < e; p++) {
            char c = *p;
            int d;
            if (c == '.') { seen_point = 1; continue; }
            if (c >= '0' && c <= '9') d = c - '0';
            else if (hex && c >= 'a' && c <= 'f') d = c - 'a' + 10;
            else if (hex && c >= 'A' && c <= 'F') d = c - 'A' + 10;
            else break;
            if (kept == 0 && d == 0) { if (seen_point) scale--; continue; }
            if (kept < WASM_FLT_MAX_DIGITS) {
                wasm_big_mul_add(&big, base, (uint32_t)d);
                kept++;
                if (seen_point) scale--;
            } else {
                if (d) sticky = 1;            /* a digit past the limit only breaks a tie */
                if (!seen_point) scale++;
            }
        }
        int64_t ex = 0;
        if (p < e) {                          /* e / E / p / P, then a signed decimal number */
            p++;
            int eneg = 0;
            if (*p == '+' || *p == '-') { eneg = *p == '-'; p++; }
            for (; p < e; p++) if (ex < 100000) ex = ex * 10 + (*p - '0');
            if (eneg) ex = -ex;
        }
        if (big.n == 0) {
            v = 0.0;
        } else if (hex) {
            v = wasm_big_to_double(&big, scale * 4 + ex, sticky);
        } else {
            int64_t e10 = scale + ex;
            if (kept + e10 > 310) {
                v = __builtin_inf();
            } else if (kept + e10 < -330) {
                v = 0.0;
            } else if (e10 >= 0) {
                for (; e10 >= 9; e10 -= 9) wasm_big_mul_add(&big, 1000000000u, 0);
                for (; e10 > 0; e10--) wasm_big_mul_add(&big, 10, 0);
                v = wasm_big_to_double(&big, 0, sticky);
            } else {
                /* digits / 10^k = floor((digits << s) / 5^k) * 2^(-s-k), with s
                 * large enough to leave 70 bits or more.  Floor divisions nest
                 * exactly; a nonzero remainder anywhere is the sticky bit. */
                int64_t k = -e10;
                int64_t want = (k * 2330) / 1000 + 72 - wasm_big_bits(&big);
                int limbs = want > 0 ? (int)((want + 31) / 32) : 0;
                wasm_big_shl_limbs(&big, limbs);
                int64_t left = k;
                for (; left >= 13; left -= 13) if (wasm_big_div(&big, 1220703125u)) sticky = 1;
                for (; left > 0; left--) if (wasm_big_div(&big, 5)) sticky = 1;
                v = wasm_big_to_double(&big, -(int64_t)limbs * 32 - k, sticky);
            }
        }
    }
    return neg ? -v : v;
}

/* The text of "%.12g" for [f], with a '.' added to a bare integer: what
 * march_format_float_ocaml (march_runtime.c) writes, and OCaml's
 * string_of_float.  The digits are exact: |f| = m * 2^e is held as one big
 * integer N and a power of ten (for e < 0, m * 5^-e / 10^-e), N is written out
 * in full, and the 12 digits kept are rounded once, to nearest, ties to even,
 * as printf rounds them. */
#define WASM_FLT_SIG 12
void *march_float_to_string(double f) {
    char buf[32];
    int len = 0;
    uint64_t bits;
    memcpy(&bits, &f, 8);
    uint64_t m = bits & ((UINT64_C(1) << 52) - 1);
    int e = (int)((bits >> 52) & 0x7FF);
    if (e == 0x7FF && m) return march_string_lit("nan", 3);
    if (bits >> 63) buf[len++] = '-';
    if (e == 0x7FF) { memcpy(buf + len, "inf", 3); return wasm_str_new(buf, len + 3); }
    if (e == 0 && m == 0) { buf[len++] = '0'; buf[len++] = '.'; return wasm_str_new(buf, len); }
    if (e) m |= UINT64_C(1) << 52; else e = 1;
    e -= 1075;                                  /* |f| = m * 2^e, m an integer */

    wasm_big big;
    big.limb[0] = (uint32_t)m;
    big.limb[1] = (uint32_t)(m >> 32);
    big.n = big.limb[1] ? 2 : 1;
    int exp10 = e < 0 ? e : 0;                  /* |f| = N * 10^exp10 */
    for (; e >= 31; e -= 31) wasm_big_mul_add(&big, UINT32_C(1) << 31, 0);
    for (; e > 0; e--) wasm_big_mul_add(&big, 2, 0);
    for (; e <= -13; e += 13) wasm_big_mul_add(&big, 1220703125u, 0);
    for (; e < 0; e++) wasm_big_mul_add(&big, 5, 0);

    /* N has at most 767 digits; least significant first. */
    char dig[800];
    int n = 0;
    while (big.n > 0) {
        uint32_t r = wasm_big_div(&big, 1000000000u);
        for (int i = 0; i < 9; i++) { dig[n++] = (char)(r % 10); r /= 10; }
    }
    while (dig[n - 1] == 0) n--;

    /* sig[0..WASM_FLT_SIG): the leading digits; |f| = sig[0].sig[1..] * 10^x. */
    int sig[WASM_FLT_SIG];
    int x = n - 1 + exp10;
    for (int i = 0; i < WASM_FLT_SIG; i++) sig[i] = i < n ? dig[n - 1 - i] : 0;
    int cut = n - 1 - WASM_FLT_SIG;             /* the first digit dropped */
    if (cut >= 0) {
        int up = dig[cut] > 5;
        if (dig[cut] == 5) {
            int below = 0;
            for (int i = cut - 1; i >= 0 && !below; i--) below = dig[i] != 0;
            up = below || (sig[WASM_FLT_SIG - 1] & 1);
        }
        for (int i = WASM_FLT_SIG - 1; up && i >= 0; i--) {
            if (++sig[i] < 10) up = 0; else sig[i] = 0;
        }
        if (up) { sig[0] = 1; x++; }            /* 99..9 became 100..0 */
    }
    int last = WASM_FLT_SIG - 1;                /* %g drops trailing zeros */
    while (last > 0 && sig[last] == 0) last--;

    if (x < -4 || x >= WASM_FLT_SIG) {          /* d.ddde+XX */
        buf[len++] = (char)('0' + sig[0]);
        if (last > 0) buf[len++] = '.';
        for (int i = 1; i <= last; i++) buf[len++] = (char)('0' + sig[i]);
        buf[len++] = 'e';
        buf[len++] = x < 0 ? '-' : '+';
        int ax = x < 0 ? -x : x;
        if (ax >= 100) buf[len++] = (char)('0' + ax / 100);
        buf[len++] = (char)('0' + ax / 10 % 10);
        buf[len++] = (char)('0' + ax % 10);
    } else if (x < 0) {                         /* 0.000ddd */
        buf[len++] = '0';
        buf[len++] = '.';
        for (int i = -1; i > x; i--) buf[len++] = '0';
        for (int i = 0; i <= last; i++) buf[len++] = (char)('0' + sig[i]);
    } else {                                    /* ddd.ddd, or ddd. */
        for (int i = 0; i <= x; i++) buf[len++] = (char)('0' + sig[i]);
        buf[len++] = '.';
        for (int i = x + 1; i <= last; i++) buf[len++] = (char)('0' + sig[i]);
    }
    return wasm_str_new(buf, len);
}

/* Returns Option(Float), which stays a cell: tag 0 is None, tag 1 is Some
 * with a boxed Float in its field (see march_string_to_float in
 * march_runtime.c for why the field is a box, not the raw double). */
void *march_string_to_float(void *s) {
    march_string *str = (march_string *)s;
    char *cell = march_alloc(24);                       /* None: tag stays 0 */
    if (!wasm_float_syntax_ok(str->data, str->length)) return cell;
    *(int32_t *)(cell + 8) = 1;
    *(void **)(cell + 16) = march_alloc_float(wasm_float_value(str->data, str->data + str->length));
    return cell;
}

/* string_length — emitted by the compiler as a builtin (without march_ prefix). */
int64_t string_length(void *str) {
    return str ? ((march_string *)str)->length : 0;
}

/* String accessor helpers — used by island JS bridge to read HTML back. */
int32_t march_string_length_i32(void *str) {
    return str ? (int32_t)((march_string *)str)->length : 0;
}

const char *march_string_data_ptr(void *str) {
    return str ? ((march_string *)str)->data : 0;
}

/* ── Comparison / hash builtins ─────────────────────────────────────── */

int64_t march_compare_int(int64_t x, int64_t y) {
    return x < y ? -1 : x > y ? 1 : 0;
}
/* NaN-total, like the native runtime's march_compare_float and the
 * interpreter (OCaml Float.compare): NaN == NaN, NaN < every other value. */
int64_t march_compare_float(double x, double y) {
    int xn = x != x, yn = y != y;
    if (xn || yn) return yn - xn;
    return x < y ? -1 : x > y ? 1 : 0;
}
int64_t march_compare_string(void *a, void *b) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    int64_t min = sa->length < sb->length ? sa->length : sb->length;
    for (int64_t i = 0; i < min; i++) {
        if (sa->data[i] < sb->data[i]) return -1;
        if (sa->data[i] > sb->data[i]) return 1;
    }
    return march_compare_int(sa->length, sb->length);
}

/* `hash` gives the native runtime's values (march_runtime.c): a 62-bit
 * result, the splitmix64 finalizer for an Int or a Float's bits, FNV-1a for
 * bytes. */
#define MARCH_HASH_MASK UINT64_C(0x3FFFFFFFFFFFFFFF)

int64_t march_hash_int(int64_t x) {
    uint64_t v = (uint64_t)x;
    v ^= v >> 30; v *= UINT64_C(0xbf58476d1ce4e5b9);
    v ^= v >> 27; v *= UINT64_C(0x94d049bb133111eb);
    v ^= v >> 31;
    return (int64_t)(v & MARCH_HASH_MASK);
}
int64_t march_hash_float(double x) {
    /* -0.0 == 0.0, so it must hash as 0.0 (equal keys hash equal). */
    union { double d; int64_t i; } u; u.d = (x == 0.0) ? 0.0 : x; return march_hash_int(u.i);
}
static uint64_t wasm_fnv1a(const char *p, int64_t n) {
    uint64_t h = UINT64_C(14695981039346656037);
    for (int64_t i = 0; i < n; i++) {
        h ^= (uint64_t)(unsigned char)p[i];
        h *= UINT64_C(1099511628211);
    }
    return h;
}
int64_t march_hash_string(void *s) {
    march_string *str = (march_string *)s;
    return (int64_t)(wasm_fnv1a(str->data, str->length) & MARCH_HASH_MASK);
}
int64_t march_hash_bool(int64_t b) { return b ? 1 : 0; }

/* ── Checked arithmetic ─────────────────────────────────────────────── */

/* Arithmetic errors trap, like march_int_overflow. Guard the signed C
 * division edge as well as zero. March Int values occupy 63 of the 64 bits. */
int64_t march_checked_div_op(int64_t a, int64_t b) {
    if (b == 0 || (a == INT64_MIN && b == -1)) __builtin_trap();
    return a / b;
}

int64_t march_checked_mod_op(int64_t a, int64_t b) {
    if (b == 0) __builtin_trap();
    return b == -1 ? 0 : a % b;
}

int64_t march_checked_idiv(int64_t a, int64_t b) { return march_checked_div_op(a, b); }
int64_t march_checked_imod(int64_t a, int64_t b) { return march_checked_mod_op(a, b); }

int64_t march_checked_ediv(int64_t a, int64_t b) {
    int64_t q = march_checked_div_op(a, b);
    return a % b < 0 ? q + (b < 0 ? 1 : -1) : q;
}

int64_t march_checked_emod(int64_t a, int64_t b) {
    int64_t r = march_checked_mod_op(a, b);
    if (r >= 0) return r;
    return b > 0 ? r + b : r - b;
}

int64_t march_checked_ifloordiv(int64_t a, int64_t b) {
    int64_t q = march_checked_div_op(a, b);
    int64_t r = a % b;
    return r != 0 && ((r < 0) != (b < 0)) ? q - 1 : q;
}

int64_t march_checked_ifloormod(int64_t a, int64_t b) {
    int64_t r = march_checked_mod_op(a, b);
    return r != 0 && ((r < 0) != (b < 0)) ? r + b : r;
}

double march_checked_fdiv(double a, double b) {
    if (b == 0.0) __builtin_trap();
    return a / b;
}

int64_t march_checked_shl(int64_t a, int64_t n) {
    if (n < 0 || n >= 63) __builtin_trap();
    return (int64_t)((uint64_t)a << n);
}

int64_t march_checked_shr(int64_t a, int64_t n) {
    if (n < 0 || n >= 63) __builtin_trap();
    return a >> n;
}

/* ── Float builtins ─────────────────────────────────────────────────── */

/* WASM has native f64 instructions for most of these */
/* IEEE abs, as fabs on native: `f < 0 ? -f : f` returned -0.0 for -0.0 (and
   kept a NaN's sign), so `1.0 /. abs(-0.0)` was -inf here and +inf everywhere
   else, and the refinement checker models float_abs as fp.abs. */
double march_float_abs(double f) { return __builtin_fabs(f); }
/* Float -> Int: NaN, or a rounded value outside March's 63-bit Int range,
 * panics as in march_runtime.c's march_float_int_checked (a bare cast is
 * undefined there).  A panic traps the instance on wasm (march_panic below),
 * so this traps directly, like march_int_overflow. */
static int64_t march_float_int_checked(double r) {
    if (r >= -0x1p62 && r < 0x1p62) return (int64_t)r;
    __builtin_trap();
}
int64_t march_float_ceil(double f) { return march_float_int_checked(__builtin_ceil(f)); }
int64_t march_float_floor(double f) { return march_float_int_checked(__builtin_floor(f)); }
int64_t march_float_round(double f) { return march_float_int_checked(__builtin_round(f)); }
int64_t march_float_truncate(double f) { return march_float_int_checked(__builtin_trunc(f)); }
int64_t march_float_to_int(double f) { return march_float_int_checked(__builtin_trunc(f)); }
double march_int_to_float(int64_t n) { return (double)n; }

/* ── Float boxes ────────────────────────────────────────────────────── */

/* An object whose payload holds no pointers (a Float box, a native array): on
 * the tracing heap it is allocated atomic, so a collection neither scans it
 * nor mistakes a number in it for a reference that keeps garbage alive. One
 * reference, as march_alloc gives. */
static void *wasm_scalar_alloc(int64_t size) {
#if defined(MARCH_WASM_TRACING_HEAP)
    char *p = march_wasm_heap_alloc_atomic(size);
    *(int64_t *)p = 1;
    return p;
#else
    return march_alloc(size);
#endif
}

/* A Float in a type-erased slot (a List element, a closure argument) is a
 * 24-byte box: header, then the double at byte 16. Same layout and tag
 * (MARCH_FLOAT_TAG, -3) as march_runtime.c. */
void *march_alloc_float(double v) {
    char *b = wasm_scalar_alloc(24);
    *(int64_t *)b = 1;
    *(int32_t *)(b + 8) = -3;
    memcpy(b + 16, &v, 8);
    return b;
}

double march_unbox_float(void *p) {
    double v;
    memcpy(&v, (char *)p + 16, 8);
    return v;
}

/* An Int in a uniform pointer slot (a type-variable field such as a List
 * head, an Option(Int) Some, an erased fn's argument or result).  The slot
 * is a pointer, 32 bits here, so the tagged word (n << 1) | 1 holds 31 bits:
 * an Int outside [-2^30, 2^30) is a 24-byte box instead, tag
 * MARCH_INT_BOX_TAG, the Int at byte 16.  Compiled code tags and untags
 * through march_wasm_tag_int / march_wasm_untag_int (Llvm_builtins), which
 * call the two functions below off their fast path.  A box is never written
 * after it is built and is not released on a count (nothing here frees on
 * one; the tracing heap reclaims it when unreachable). */
#define MARCH_INT_BOX_TAG ((int32_t)-14)

void *march_box_int(int64_t n) {
    char *b = wasm_scalar_alloc(24);
    *(int64_t *)b = 1;
    *(int32_t *)(b + 8) = MARCH_INT_BOX_TAG;
    memcpy(b + 16, &n, 8);
    return b;
}

/* True when [p], an even slot word, is an Int box. */
static int wasm_is_int_box(const void *p) {
    uintptr_t addr = (uintptr_t)p;
    if (addr == 0 || (addr & 7) != 0) return 0;
    uint64_t memory_bytes = (uint64_t)__builtin_wasm_memory_size(0) << 16;
    if (memory_bytes < 24 || (uint64_t)addr > memory_bytes - 24) return 0;
    return *(const int32_t *)((const char *)p + 8) == MARCH_INT_BOX_TAG;
}

/* The Int an EVEN slot word stands for: a box's value, or (a heap pointer
 * read through a scalar view) the word itself, unchanged. */
int64_t march_unbox_int_slot(void *p) {
    if (wasm_is_int_box(p)) {
        int64_t n;
        memcpy(&n, (char *)p + 16, 8);
        return n;
    }
    return (int64_t)(uintptr_t)p;
}

/* The slot word for Int [n], for runtime code building a value compiled code
 * reads (a List(Int) element, an Option(Int) Some). */
static void *wasm_int_slot(int64_t n) {
#if UINTPTR_MAX == UINT32_MAX
    if (n < -(INT64_C(1) << 30) || n >= (INT64_C(1) << 30)) return march_box_int(n);
#endif
    return (void *)(uintptr_t)(((uint64_t)n << 1) | 1);
}

/* The Int in slot word [p] (the inverse of wasm_int_slot). */
static int64_t wasm_slot_int(void *p) {
    uintptr_t w = (uintptr_t)p;
    if (w & 1) return (int64_t)((intptr_t)w >> 1);
#if UINTPTR_MAX == UINT32_MAX
    return march_unbox_int_slot(p);
#else
    return (int64_t)w;
#endif
}

/* ── Atoms and constructor descriptors ──────────────────────────────────
 *
 * An Atom is a pointer-sized word (march_runtime.h, MARCH_ATOM_TAG): odd, a
 * nullary atom, its name's 64-bit hash cut to the width of a pointer; or
 * even, a payload atom's cell.  march_ctor_desc.h, shared with the native
 * runtime, renders, hashes and compares them; this is what it needs here.
 *
 * Compiled code registers descriptors only for payload atoms on this target
 * (Llvm_emit_alloc.atom_cell_desc), so nothing else is rendered by name. */
#include <stdatomic.h>

#define MARCH_FLOAT_TAG  ((int32_t)-3)
#define MARCH_ATOM_TAG   ((int32_t)-11)
#define MARCH_ATOM_FIELD_ANY  0
#define MARCH_ATOM_FIELD_INT  1
#define MARCH_ATOM_FIELD_BOOL 2
#define MARCH_ATOM_FIELD_ATOM 3
#define MARCH_ATOM_FIELD_DESC 4
#define MARCH_ATOM_FIELD_UNIT 5
#define MARCH_ATOM_FIELD_STR  6

typedef struct { int64_t rc; int32_t tag; int32_t pad; } march_hdr;
#define IS_HEAP_PTR(p) (((uintptr_t)(p) & 1u) == 0 && (uintptr_t)(p) >= 16u)

static int32_t march_hdr_type_id(const void *p) {
    int32_t pad = ((const march_hdr *)p)->pad;
    return pad < 0 ? pad : 0;
}
static int64_t march_str_len(const void *s) { return ((const march_string *)s)->length; }
static const char *march_str_data(const void *s, char *scratch) {
    (void)scratch;
    return ((const march_string *)s)->data;
}

/* ":name" for an atom's word or a payload atom's name hash, or NULL.  The
 * compiled program defines it over this default when it shows or hashes an
 * atom (Llvm_toplevel.atom_table_ir). */
__attribute__((weak)) void *march_wasm_atom_name(int64_t h) { (void)h; return 0; }

/* The full hash of a nullary atom is not in its word on wasm32, so recompute
 * it from the name as Llvm_ctx.atom_hash does: bit 0 forced on, bit 63 := bit
 * 62. */
static int64_t wasm_nullary_atom_hash(int64_t w) {
    march_string *nm = (march_string *)march_wasm_atom_name(w);
    if (!nm) return w;
    uint64_t h = wasm_fnv1a(nm->data + 1, nm->length - 1);
    return (int64_t)((h & ~(UINT64_C(1) << 63)) | (((h >> 62) & 1) << 63) | 1);
}

static int march_atom_is_cell(int64_t a) { return (a & 1) == 0 && a != 0; }
static int64_t *march_atom_cell_slots(int64_t a) {
    return (int64_t *)((char *)(uintptr_t)a + 16);
}
static int march_atom_field_kind(int64_t meta, int64_t i) {
    return i < 14 ? (int)((meta >> (8 + 4 * i)) & 0xF) : MARCH_ATOM_FIELD_ANY;
}

/* Storage for the descriptor table, which lives as long as the program: blocks
 * that nothing frees, and that the tracing heap is told to keep, since only
 * static data points at them.  An embedder's own allocator must keep them as
 * it keeps cached string literals. */
static void *cd_perm_alloc(size_t n) {
    static char *next = 0;
    static size_t left = 0;
    n = (n + 7) & ~(size_t)7;
    if (n > left) {
        left = n > 4096 ? n : 4096;
        next = (char *)march_alloc((int64_t)left);
        memset(next, 0, left);
#ifdef MARCH_WASM_TRACING_HEAP
        march_wasm_heap_pin_literal(next);
#endif
    }
    void *p = next;
    next += n;
    left -= n;
    return p;
}

static void *wasm_buf_grow(void *old, size_t used, size_t n) {
    void *p = march_alloc((int64_t)n);
    if (used > 0) memcpy(p, old, used);
    return p;
}

/* A value no descriptor names. */
static void *wasm_generic_to_string(void *v, int repr);
/* Such a value is equal only to itself. */
static int64_t wasm_generic_eq(void *a, void *b) { return a == b; }

#define CD_LOCAL             static
#define CD_LOCK()            ((void)0)
#define CD_UNLOCK()          ((void)0)
#define CD_REALLOC(p, old, n) wasm_buf_grow((p), (old), (n))
#define CD_FREE(p)           ((void)(p))
#define CD_SLOT_INT(raw)     wasm_slot_int((void *)(uintptr_t)(raw))
#define CD_IS_STRING(v) \
    (IS_HEAP_PTR(v) && ((const march_hdr *)(v))->tag == MARCH_STRING_TAG)
#define CD_GENERIC_TO_STRING wasm_generic_to_string
#define CD_GENERIC_EQ        wasm_generic_eq
#define CD_ATOM_NAME         march_wasm_atom_name
#define CD_INSTALL_RENDER_HOOK(f) ((void)(f))
#define CD_NULLARY_ATOM_HASH(w) wasm_nullary_atom_hash(w)
#include "march_ctor_desc.h"

static void *wasm_generic_to_string(void *v, int repr) {
    if (!v) return march_string_lit("nil", 3);
    if (((uintptr_t)v & 1) || wasm_is_int_box(v)) return march_int_to_string(wasm_slot_int(v));
    int32_t tag = ((const march_hdr *)v)->tag;
    if (tag == MARCH_STRING_TAG) { march_incrc(v); return v; }
    if (tag == MARCH_FLOAT_TAG) return march_float_to_string(march_unbox_float(v));
    if (tag == MARCH_ATOM_TAG) return march_atom_value_to_string(v);
    void *named = ctor_render_dyn(v, repr);
    if (named) return named;
    ctor_buf b = { NULL, 0, 0 };
    cb_putz(&b, "#<tag:");
    cb_put_i64(&b, tag);
    cb_putc(&b, '>');
    return march_string_lit(b.p, (int64_t)b.len);
}

/* `show` of a container element (march_extras.c): a String element is quoted
 * and escaped, any other keeps its own [shown]. */
void *march_show_elem(void *x, void *shown) {
    if (!CD_IS_STRING(x)) { march_incrc(shown); return shown; }
    ctor_buf b = { NULL, 0, 0 };
    cb_put_escaped(&b, march_str_data(shown, NULL), march_str_len(shown));
    return march_string_lit(b.p, (int64_t)b.len);
}

/* `to_string` on a value the compiler could not name: show form and repr form
 * (march_runtime.h, march_value_to_string_mode). */
void *march_value_to_string(void *v) { return wasm_generic_to_string(v, 0); }
void *march_value_to_string_repr(void *v) { return wasm_generic_to_string(v, 1); }

/* ── `~H` holes ─────────────────────────────────────────────────────────
 *
 * The escapers and the code that decides what a hole's value is are the native
 * runtime's own source.  They are a security boundary: do not write a second
 * version here. */
#define MARCH_CTX_ESCAPE_FREESTANDING
#include "march_ctx_escape.c"

/* What march_html_hole.h needs.  Strings here are never stored inline in the
 * word, so there is no scratch buffer to fill. */
#define MARCH_SSO_MAX 7
#define march_str_is_inline(p) ((void)(p), 0)
static march_string *march_string_alloc(int64_t len) {
    char *out;
    return (march_string *)wasm_str_buf(len, &out);
}
static int32_t march_type_id_memo(int32_t *slot, const char *name) {
    if (*slot == 0) *slot = march_type_id_of_name(name);
    return *slot;
}
#define HH_DIE(...)    __builtin_trap()
#define HH_SLOT_INT(v) wasm_slot_int(v)
#include "march_html_hole.h"

/* Flatten an IOList tree to a March String (for march_island_render_html). */
void *march_iolist_flatten(void *iolist) {
    int64_t total = mh_iolist_size(iolist);
    march_string *r = march_string_alloc(total);
    mh_iolist_copy(iolist, r->data, 0);
    return r;
}

/* ── JSON ───────────────────────────────────────────────────────────── */

/* Json.parse's native fast path.  [] says "not accepted here", and then
 * stdlib/json.march parses the text itself; the interpreter and the JS runtime
 * answer the same way. */
void *march_json_parse_fast(void *s, int64_t max_depth) {
    (void)s; (void)max_depth;
    return wasm_nil();
}

/* ── Math builtins ──────────────────────────────────────────────────── */

#ifdef MARCH_WASM_HOST_MATH
/* Freestanding browser hosts supply the scalar operations that have no Wasm
 * instruction, as imports from module "math" named like JavaScript's Math
 * (exp2 is 2 ** x). Only a reachable wrapper requires its import. */
#define MARCH_HOST_MATH1(name) \
    __attribute__((import_module("math"), import_name(#name))) \
    extern double march_host_##name(double); \
    double march_math_##name(double f) { return march_host_##name(f); }
#define MARCH_HOST_MATH2(name) \
    __attribute__((import_module("math"), import_name(#name))) \
    extern double march_host_##name(double, double); \
    double march_math_##name(double a, double b) { return march_host_##name(a, b); }
MARCH_HOST_MATH1(sin)
MARCH_HOST_MATH1(cos)
MARCH_HOST_MATH1(tan)
MARCH_HOST_MATH1(asin)
MARCH_HOST_MATH1(acos)
MARCH_HOST_MATH1(atan)
MARCH_HOST_MATH2(atan2)
MARCH_HOST_MATH1(sinh)
MARCH_HOST_MATH1(cosh)
MARCH_HOST_MATH1(tanh)
MARCH_HOST_MATH1(cbrt)
MARCH_HOST_MATH1(exp)
MARCH_HOST_MATH1(exp2)
MARCH_HOST_MATH1(log)
MARCH_HOST_MATH1(log2)
MARCH_HOST_MATH1(log10)
MARCH_HOST_MATH2(pow)
#else
/* Without host math these lower to libm calls, which the embedder links. */
double march_math_sin(double f)  { return __builtin_sin(f); }
double march_math_cos(double f)  { return __builtin_cos(f); }
double march_math_tan(double f)  { return __builtin_tan(f); }
double march_math_asin(double f) { return __builtin_asin(f); }
double march_math_acos(double f) { return __builtin_acos(f); }
double march_math_atan(double f) { return __builtin_atan(f); }
double march_math_atan2(double y, double x) { return __builtin_atan2(y, x); }
double march_math_sinh(double f) { return __builtin_sinh(f); }
double march_math_cosh(double f) { return __builtin_cosh(f); }
double march_math_tanh(double f) { return __builtin_tanh(f); }
double march_math_cbrt(double f) { return __builtin_cbrt(f); }
double march_math_exp(double f)  { return __builtin_exp(f); }
double march_math_exp2(double f) { return __builtin_exp2(f); }
double march_math_log(double f)  { return __builtin_log(f); }
double march_math_log2(double f) { return __builtin_log2(f); }
double march_math_log10(double f){ return __builtin_log10(f); }
double march_math_pow(double b, double e) { return __builtin_pow(b, e); }
#endif
/* sqrt is a Wasm instruction. */
double march_math_sqrt(double f) { return __builtin_sqrt(f); }

/* ── Native arrays ──────────────────────────────────────────────────── */

/* NativeIntArr / NativeFloatArr, laid out as in march_runtime.h: header
 * (refcount, tag MARCH_NATIVE_ARR_TAG = -6), length at byte 16, element kind
 * at byte 24 (0 = i64, 1 = f64), elements from byte 32.
 *
 * A setter consumes its array: a sole owner (count 1) is updated in place and a
 * shared array is copied, as natively, since every object is counted (see
 * march_incrc above). Out-of-range indexes trap. */

#define WASM_NATIVE_ARR_HDR 32

static void *wasm_native_arr_alloc(int64_t len, int64_t kind) {
    if (len < 0 || len > (INT64_C(1) << 28)) __builtin_trap();
    char *arr = wasm_scalar_alloc(WASM_NATIVE_ARR_HDR + len * 8);
    *(int64_t *)arr = 1;
    *(int32_t *)(arr + 8) = -6;
    *(int64_t *)(arr + 16) = len;
    *(int64_t *)(arr + 24) = kind;
    return arr;
}

static int64_t wasm_native_arr_length(void *arr) { return *(int64_t *)((char *)arr + 16); }

static char *wasm_native_slot(void *arr, int64_t i) {
    if (i < 0 || i >= wasm_native_arr_length(arr)) __builtin_trap();
    return (char *)arr + WASM_NATIVE_ARR_HDR + i * 8;
}

/* The array a setter may write: `arr` itself for a sole owner, else a copy. */
static void *wasm_native_writable(void *arr, int64_t kind) {
    if (*(int64_t *)arr == 1) return arr;
    int64_t len = wasm_native_arr_length(arr);
    void *copy = wasm_native_arr_alloc(len, kind);
    memcpy((char *)copy + WASM_NATIVE_ARR_HDR, (char *)arr + WASM_NATIVE_ARR_HDR, (size_t)(len * 8));
    march_decrc(arr);
    return copy;
}

static void *wasm_nil(void) {
    char *c = march_alloc(24);
    *(int32_t *)(c + 8) = 0;
    return c;
}

static void *wasm_cons(void *head, void *tail) {
    char *c = march_alloc(32);
    *(int32_t *)(c + 8) = 1;
    *(void **)(c + 16) = head;
    *(void **)(c + 24) = tail;
    return c;
}

static int64_t wasm_list_length(void *lst) {
    int64_t n = 0;
    while (*(int32_t *)((char *)lst + 8) == 1) { n++; lst = *(void **)((char *)lst + 24); }
    return n;
}

void *native_float_arr_make(int64_t len, double v) {
    void *arr = wasm_native_arr_alloc(len, 1);
    for (int64_t i = 0; i < len; i++) memcpy(wasm_native_slot(arr, i), &v, 8);
    return arr;
}
int64_t native_float_arr_length(void *arr) { return wasm_native_arr_length(arr); }
double native_float_arr_get(void *arr, int64_t i) {
    double v;
    memcpy(&v, wasm_native_slot(arr, i), 8);
    return v;
}
void *native_float_arr_set(void *arr, int64_t i, double v) {
    (void)wasm_native_slot(arr, i);
    void *out = wasm_native_writable(arr, 1);
    memcpy(wasm_native_slot(out, i), &v, 8);
    return out;
}
/* List(Float) elements are Float boxes. */
void *native_float_arr_from_list(void *lst) {
    void *arr = wasm_native_arr_alloc(wasm_list_length(lst), 1);
    for (int64_t i = 0; *(int32_t *)((char *)lst + 8) == 1; i++) {
        double v = march_unbox_float(*(void **)((char *)lst + 16));
        memcpy(wasm_native_slot(arr, i), &v, 8);
        lst = *(void **)((char *)lst + 24);
    }
    return arr;
}
void *native_float_arr_to_list(void *arr) {
    void *lst = wasm_nil();
    for (int64_t i = wasm_native_arr_length(arr) - 1; i >= 0; i--)
        lst = wasm_cons(march_alloc_float(native_float_arr_get(arr, i)), lst);
    return lst;
}

void *native_int_arr_make(int64_t len, int64_t v) {
    void *arr = wasm_native_arr_alloc(len, 0);
    for (int64_t i = 0; i < len; i++) *(int64_t *)wasm_native_slot(arr, i) = v;
    return arr;
}
int64_t native_int_arr_length(void *arr) { return wasm_native_arr_length(arr); }
int64_t native_int_arr_get(void *arr, int64_t i) { return *(int64_t *)wasm_native_slot(arr, i); }
void *native_int_arr_set(void *arr, int64_t i, int64_t v) {
    (void)wasm_native_slot(arr, i);
    void *out = wasm_native_writable(arr, 0);
    *(int64_t *)wasm_native_slot(out, i) = v;
    return out;
}
/* List(Int) elements are slot words (wasm_int_slot): tagged immediates,
 * (n << 1) | 1, pointer-width, or boxes for Ints that do not fit one. */
void *native_int_arr_from_list(void *lst) {
    void *arr = wasm_native_arr_alloc(wasm_list_length(lst), 0);
    for (int64_t i = 0; *(int32_t *)((char *)lst + 8) == 1; i++) {
        *(int64_t *)wasm_native_slot(arr, i) = wasm_slot_int(*(void **)((char *)lst + 16));
        lst = *(void **)((char *)lst + 24);
    }
    return arr;
}
void *native_int_arr_to_list(void *arr) {
    void *lst = wasm_nil();
    for (int64_t i = wasm_native_arr_length(arr) - 1; i >= 0; i--)
        lst = wasm_cons(wasm_int_slot(native_int_arr_get(arr, i)), lst);
    return lst;
}

/* ── List builtins ──────────────────────────────────────────────────── */

void *march_list_append(void *a, void *b) {
    /* Walk list a, rebuild with b as tail */
    int32_t tag = *(int32_t *)((char *)a + 8);
    if (tag == 0) return b;  /* Nil */
    void *head = *(void **)((char *)a + 16);
    void *tail = *(void **)((char *)a + 24);
    void *new_tail = march_list_append(tail, b);
    void *cell = march_alloc(32);  /* header(16) + 2 fields(8+8) */
    *(int32_t *)((char *)cell + 8) = 1;  /* tag = Cons */
    *(void **)((char *)cell + 16) = head;
    *(void **)((char *)cell + 24) = new_tail;
    return cell;
}

void *march_list_concat(void *lists) {
    int32_t tag = *(int32_t *)((char *)lists + 8);
    if (tag == 0) return march_alloc(24);  /* Nil */
    void *head = *(void **)((char *)lists + 16);
    void *tail = *(void **)((char *)lists + 24);
    return march_list_append(head, march_list_concat(tail));
}

/* ── Print / Panic ──────────────────────────────────────────────────── */

/* Printing is a no-op in the browser.  Weak: a host bridge linked with
 * --ffi-c may define its own (scripts/test-wasm-islands.sh does). */
__attribute__((weak)) void march_print(void *s) { (void)s; }
__attribute__((weak)) void march_println(void *s) { (void)s; }

void march_panic(void *s) {
    (void)s;
    __builtin_trap();
}

/* The range-checking wrapper for an extern returning Int (see
 * march_runtime.c): traps like march_panic. */
void march_ffi_int_range_panic(const char *sym, int64_t v) {
    (void)sym; (void)v;
    __builtin_trap();
}

/* `panic(msg)` in user code: traps like march_panic. */
void march_panic_user(void *s) {
    (void)s;
    __builtin_trap();
}

/* Int `+ - *` overflow (march_runtime.c's march_int_overflow): a panic,
 * which on wasm traps the instance. */
void march_int_overflow(int64_t op, const char *file, int64_t line) {
    (void)op; (void)file; (void)line;
    __builtin_trap();
}

/* Diagnostics' panic-site record (march_runtime.c): the wasm runtime has no
 * crash observers, so the site lowering emits before a panic is dropped. */
void *march_panic_site(void *file, int64_t line, int64_t col, int64_t end_col) {
    (void)file; (void)line; (void)col; (void)end_col;
    return NULL;
}

/* Structured cleanup — see march_try_finally in march_runtime.c for the
 * full contract.  WASM has no longjmp-based panic channel (march_panic
 * traps the instance above), so there is nothing to catch: on the panic
 * path the whole instance is already gone before cleanup could run.  This
 * covers the non-panicking path so programs using File/Logger-style
 * wrappers still compile and run. Closure apply fn lives at offset 16
 * (same layout as native; see __try_call's header comment there). */
void *march_try_finally(void *action, void *cleanup) {
    typedef int64_t (*apply_fn_t)(void *, int64_t);
    apply_fn_t apply_action  = *(apply_fn_t *)((char *)action + 16);
    apply_fn_t apply_cleanup = *(apply_fn_t *)((char *)cleanup + 16);
    int64_t result = apply_action(action, 1);   /* 1 = dummy Bool argument */
    (void)apply_cleanup(cleanup, 1);
    return (void *)result;
}

/* ── Scheduler stubs ────────────────────────────────────────────────── */

int64_t march_tls_reductions = 0;
/* Always 0 in WASM: there is no preemption daemon and no signals, so compiled
 * code's entry check never branches to the yield stub.  (Under the previous
 * decrement-and-test scheme this global went negative on the first call and
 * every subsequent entry took the yield branch into the no-op below.) */
volatile int64_t march_preempt_request = 0;
void march_yield_from_compiled(void) {}
void march_run_scheduler(void) {}

/* ── Vault stubs (native-only — panic in WASM) ───────────────────────── */

/* Vault uses OS mutexes and threads — not available in WASM.
   These stubs satisfy the linker; calling them at runtime traps. */
void *march_vault_new(void *name) { (void)name; __builtin_trap(); }
void *march_vault_whereis(void *name) { (void)name; __builtin_trap(); }
void *march_vault_acquire_typed(void *name, void *type, int64_t create) {
    (void)name; (void)type; (void)create; __builtin_trap();
}
void *march_vault_set(void *t, void *k, void *v) { (void)t; (void)k; (void)v; __builtin_trap(); }
void *march_vault_set_ttl(void *t, void *k, void *v, int64_t ttl) { (void)t;(void)k;(void)v;(void)ttl; __builtin_trap(); }
void *march_vault_get(void *t, void *k) { (void)t; (void)k; __builtin_trap(); }
void *march_vault_get_found(void *t, void *k, int64_t *f) { (void)t; (void)k; (void)f; __builtin_trap(); }
void *march_vault_drop(void *t, void *k) { (void)t; (void)k; __builtin_trap(); }
void *march_vault_update(void *t, void *k, void *f) { (void)t;(void)k;(void)f; __builtin_trap(); }
int64_t march_vault_size(void *t) { (void)t; __builtin_trap(); }
void *march_vault_keys(void *t) { (void)t; __builtin_trap(); }
void *march_vault_reap(void *t, void *k) { (void)t; (void)k; __builtin_trap(); }
void *march_vault_close(void *t) { (void)t; __builtin_trap(); }
int64_t march_vault_live_tables(void) { __builtin_trap(); }

/* ── LLVM intrinsic ─────────────────────────────────────────────────── */

/* 128-bit multiply, which LLVM calls for an i128 product on wasm32 (checked
 * Int multiplication widens to i128). compiler-rt is not linked into the
 * freestanding module, so the runtime supplies it, from 64-bit pieces: the
 * __int128 values are only split and joined here, never multiplied. */
__int128 __multi3(__int128 a, __int128 b) {
    uint64_t al = (uint64_t)a, ah = (uint64_t)((unsigned __int128)a >> 64);
    uint64_t bl = (uint64_t)b, bh = (uint64_t)((unsigned __int128)b >> 64);
    uint64_t a0 = al & 0xffffffffu, a1 = al >> 32, b0 = bl & 0xffffffffu, b1 = bl >> 32;
    uint64_t p00 = a0 * b0, p01 = a0 * b1, p10 = a1 * b0, p11 = a1 * b1;
    uint64_t mid = (p00 >> 32) + (p01 & 0xffffffffu) + (p10 & 0xffffffffu);
    uint64_t lo = (mid << 32) | (p00 & 0xffffffffu);
    uint64_t hi = p11 + (p01 >> 32) + (p10 >> 32) + (mid >> 32) + al * bh + ah * bl;
    return (__int128)(((unsigned __int128)hi << 64) | lo);
}

/* llvm.ctpop.i64 is lowered by LLVM directly, but declare a fallback */

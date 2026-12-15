/**
 * march_runtime_wasm.c — Minimal March runtime for wasm32-unknown-unknown.
 *
 * This is a stripped-down runtime for browser WASM targets.  It provides:
 *   - Bump allocator by default, with an opt-in host-driven tracing heap
 *   - Opt-in reference counts for native-array copy-on-write
 *   - String operations (lit, concat, eq, conversion, etc.)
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
void    march_drop_nested(void *child, void (*drop)(void *)) { drop(child); }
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

void *march_string_lit(const char *s, int64_t len) {
    march_string *str = (march_string *)march_alloc(sizeof(march_string));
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
    march_string *result = (march_string *)march_alloc(sizeof(march_string));
    result->length = new_len;
    result->data = buf;
    return result;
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
    march_string *s = (march_string *)march_alloc(sizeof(march_string));
    s->length = len;
    s->data = data;
    return s;
}

void *march_float_to_string(double f) {
    /* Minimal float formatting — integer part + up to 6 decimal places */
    char buf[64];
    int pos = 0;
    if (f < 0) { buf[pos++] = '-'; f = -f; }
    int64_t ipart = (int64_t)f;
    double fpart = f - (double)ipart;
    pos += i64_to_buf(ipart, buf + pos);
    buf[pos++] = '.';
    for (int d = 0; d < 6; d++) {
        fpart *= 10.0;
        int digit = (int)fpart;
        buf[pos++] = '0' + digit;
        fpart -= digit;
    }
    /* Trim ALL trailing fractional zeros down to the bare '.', mirroring the
     * interpreter's OCaml string_of_float (1.0 -> "1.", not "1.0"/"1"): the
     * always-emitted '.' halts the trim, so the integer part is never touched.
     * (Freestanding wasm keeps its 6-decimal precision cap for fractional
     * values — full %.12g agreement there is a separate, deferred concern.) */
    while (pos > 1 && buf[pos-1] == '0') pos--;
    char *data = (char *)march_alloc(pos + 1);
    for (int i = 0; i < pos; i++) data[i] = buf[i];
    data[pos] = '\0';
    march_string *s = (march_string *)march_alloc(sizeof(march_string));
    s->length = pos;
    s->data = data;
    return s;
}

void *march_bool_to_string(int64_t b) {
    if (b) return march_string_lit("true", 4);
    return march_string_lit("false", 5);
}

/* ── String search/manipulation stubs ───────────────────────────────── */

void *march_string_to_int(void *s) {
    march_string *str = (march_string *)s;
    int64_t result = 0;
    int neg = 0;
    int64_t i = 0;
    if (str->length > 0 && str->data[0] == '-') { neg = 1; i = 1; }
    for (; i < str->length; i++) {
        char c = str->data[i];
        if (c < '0' || c > '9') break;
        result = result * 10 + (c - '0');
    }
    if (neg) result = -result;
    /* Return Some(result) — allocate a variant with tag 1 (Some) */
    void *box = march_alloc(24);  /* header(16) + 1 field(8) */
    *(int32_t *)((char *)box + 8) = 1;  /* tag = Some */
    *(int64_t *)((char *)box + 16) = result;
    return box;
}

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
    march_string *result = (march_string *)march_alloc(sizeof(march_string));
    result->length = len;
    result->data = data;
    return result;
}

void *march_string_split(void *s, void *sep) { (void)s; (void)sep; return march_alloc(24); /* Nil */ }
void *march_string_split_first(void *s, void *sep) { (void)sep; return s; }
void *march_string_replace(void *s, void *old, void *new_) { (void)old; (void)new_; return s; }
void *march_string_replace_all(void *s, void *old, void *new_) { (void)old; (void)new_; return s; }
void *march_string_to_lowercase(void *s) { return s; }
void *march_string_to_uppercase(void *s) { return s; }
void *march_string_trim(void *s) { return s; }
void *march_string_trim_start(void *s) { return s; }
void *march_string_trim_end(void *s) { return s; }
void *march_string_repeat(void *s, int64_t n) { (void)n; return s; }
void *march_string_reverse(void *s) { return s; }
void *march_string_pad_left(void *s, int64_t w, void *f) { (void)w; (void)f; return s; }
void *march_string_pad_right(void *s, int64_t w, void *f) { (void)w; (void)f; return s; }
int64_t march_string_grapheme_count(void *s) { return ((march_string *)s)->length; }
void *march_string_index_of(void *s, void *sub) {
    march_string *str = (march_string *)s;
    march_string *sub_s = (march_string *)sub;
    if (!str || !sub_s || sub_s->length == 0) return march_alloc(24); /* None */
    for (int64_t i = 0; i <= str->length - sub_s->length; i++) {
        int match = 1;
        for (int64_t j = 0; j < sub_s->length; j++) {
            if (str->data[i + j] != sub_s->data[j]) { match = 0; break; }
        }
        if (match) {
            void *box = march_alloc(24);
            *(int32_t *)((char *)box + 8) = 1;  /* tag = Some */
            *(int64_t *)((char *)box + 16) = i;
            return box;
        }
    }
    return march_alloc(24); /* None */
}
void *march_string_last_index_of(void *s, void *sub) { (void)s; (void)sub; return march_alloc(24); /* None */ }
void *march_string_to_float(void *s) { (void)s; return march_alloc(24); /* None */ }

/* ── IOList flattening for island WASM boundary ─────────────────────── */

/* March IOList variant tags:
     0 = Empty        (no fields)
     1 = Str(String)  (field[0] = String ptr at offset 16)
     2 = Segments(List(IOList))  (field[0] = List ptr at offset 16)
   March List(IOList) variant tags:
     0 = Nil
     1 = Cons(head: IOList, tail: List(IOList))  fields at 16, 24 */

static int64_t march_iolist_size(void *iolist) {
    if (!iolist) return 0;
    int32_t tag = *(int32_t *)((char *)iolist + 8);
    switch (tag) {
    case 0: return 0;  /* Empty */
    case 1: {  /* Str(String) */
        void *str = *(void **)((char *)iolist + 16);
        if (!str) return 0;
        return ((march_string *)str)->length;
    }
    case 2: {  /* Segments(List(IOList)) */
        void *list = *(void **)((char *)iolist + 16);
        int64_t total = 0;
        while (list) {
            int32_t ltag = *(int32_t *)((char *)list + 8);
            if (ltag == 0) break;  /* Nil */
            void *head = *(void **)((char *)list + 16);
            list = *(void **)((char *)list + 24);
            total += march_iolist_size(head);
        }
        return total;
    }
    default: return 0;
    }
}

static int64_t march_iolist_copy(void *iolist, char *buf, int64_t offset) {
    if (!iolist) return offset;
    int32_t tag = *(int32_t *)((char *)iolist + 8);
    switch (tag) {
    case 0: return offset;  /* Empty */
    case 1: {  /* Str(String) */
        march_string *str = (march_string *)*(void **)((char *)iolist + 16);
        if (!str) return offset;
        for (int64_t i = 0; i < str->length; i++)
            buf[offset++] = str->data[i];
        return offset;
    }
    case 2: {  /* Segments(List(IOList)) */
        void *list = *(void **)((char *)iolist + 16);
        while (list) {
            int32_t ltag = *(int32_t *)((char *)list + 8);
            if (ltag == 0) break;  /* Nil */
            void *head = *(void **)((char *)list + 16);
            list = *(void **)((char *)list + 24);
            offset = march_iolist_copy(head, buf, offset);
        }
        return offset;
    }
    default: return offset;
    }
}

/* Flatten an IOList tree to a March String (for march_island_render_html). */
void *march_iolist_flatten(void *iolist) {
    if (!iolist) return march_string_lit("", 0);
    int64_t total = march_iolist_size(iolist);
    char *buf = (char *)march_alloc(total + 1);
    int64_t written = march_iolist_copy(iolist, buf, 0);
    buf[written] = '\0';
    march_string *result = (march_string *)march_alloc(sizeof(march_string));
    result->rc  = 1;
    result->tag = 0;
    result->pad = 0;
    result->length = written;
    result->data   = buf;
    return result;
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

int64_t march_hash_int(int64_t x) {
    uint64_t v = (uint64_t)x;
    v ^= v >> 33; v *= 0xff51afd7ed558ccdULL;
    v ^= v >> 33; v *= 0xc4ceb9fe1a85ec53ULL;
    v ^= v >> 33;
    return (int64_t)v;
}
int64_t march_hash_float(double x) { union { double d; int64_t i; } u; u.d = x; return march_hash_int(u.i); }
int64_t march_hash_string(void *s) {
    march_string *str = (march_string *)s;
    uint64_t h = 14695981039346656037ULL;
    for (int64_t i = 0; i < str->length; i++) {
        h ^= (uint64_t)(unsigned char)str->data[i];
        h *= 1099511628211ULL;
    }
    return (int64_t)h;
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
/* List(Int) elements are tagged immediates, (n << 1) | 1, pointer-width. */
void *native_int_arr_from_list(void *lst) {
    void *arr = wasm_native_arr_alloc(wasm_list_length(lst), 0);
    for (int64_t i = 0; *(int32_t *)((char *)lst + 8) == 1; i++) {
        intptr_t raw = *(intptr_t *)((char *)lst + 16);
        *(int64_t *)wasm_native_slot(arr, i) = (raw & 1) ? (int64_t)(raw >> 1) : (int64_t)raw;
        lst = *(void **)((char *)lst + 24);
    }
    return arr;
}
void *native_int_arr_to_list(void *arr) {
    void *lst = wasm_nil();
    for (int64_t i = wasm_native_arr_length(arr) - 1; i >= 0; i--) {
        intptr_t tagged = (intptr_t)((native_int_arr_get(arr, i) << 1) | 1);
        lst = wasm_cons((void *)tagged, lst);
    }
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

/* In WASM browser target, print is a no-op (or could call imported console.log) */
void march_print(void *s) { (void)s; }
void march_println(void *s) { (void)s; }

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

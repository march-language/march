/* Comparison and hashing of values whose type was erased, boxed 128-bit vectors,
 * the IOList hash, and int_pow.
 *
 * Included once by each runtime: march_runtime.c or march_extras.c (native) and
 * march_runtime_wasm.c.  Not a header to include anywhere else.  What differs
 * between the two (the width of a slot, scratch memory) goes through the MR_
 * macros of march_portable.h; the C library calls used here are the ones
 * march_runtime_wasm.c supplies itself, since a browser module links none. */

void march_panic_owned(void *s);

/* ── Ord: compare — returns -1 / 0 / 1 ─────────────────────────────────── */

int64_t march_compare_int(int64_t x, int64_t y) {
    return (x > y) - (x < y);
}

/* `compare` on Float (and the `compare_float` builtin): a total preorder that
 * matches the interpreter (OCaml's Float.compare). NaN equals NaN and is LESS
 * than every non-NaN value; otherwise the IEEE order, so -0.0 and +0.0 compare
 * equal. A plain `(x > y) - (x < y)` returned 0 for any NaN operand, making NaN
 * "equal" to everything and breaking sorts / Map keys built on compare.
 * `==` / `<` stay IEEE (they are lowered inline with fcmp, not through here). */
int64_t march_compare_float(double x, double y) {
    int xn = x != x, yn = y != y;
    if (xn || yn) return yn - xn;
    return (x > y) - (x < y);
}

/* IEEE three-way compare (0 when either operand is NaN): the ordering the
 * erased relational operators (`<`/`<=`/`>`/`>=` via [march_poly_compare])
 * and SIMD lane ordering have always used. Kept separate from
 * [march_compare_float] so the NaN-total `compare` fix does not turn an
 * erased `nan < 1.0` true. */
static int64_t march_ieee_compare_double(double x, double y) {
    return (x > y) - (x < y);
}

/* ── IOList hash ─────────────────────────────────────────────────────── */

/* IOList variant tags (must match iolist.march stdlib):
     0 = Empty
     1 = Str(String)          field[0] at offset 16
     2 = Segments(List(IOList)) field[0] at offset 16
   List variant tags:
     0 = Nil
     1 = Cons(head, tail)     head at offset 16, tail at offset 24 */
static uint64_t piolist_hash_walk(void *iol, uint64_t h) {
    static const uint64_t FNV_PRIME  = UINT64_C(1099511628211);
    static const uint64_t FNV_OFFSET = UINT64_C(14695981039346656037);
    if (!h) h = FNV_OFFSET; /* unused — caller passes offset */
    if (!iol) return h;
    int32_t tag = *(int32_t *)((char *)iol + 8);
    if (tag == 1) { /* Str(String) */
        march_string *s = *(march_string **)((char *)iol + 16);
        if (s) {
            for (int64_t i = 0; i < s->len; i++) {
                h ^= (uint64_t)(unsigned char)s->data[i];
                h *= FNV_PRIME;
            }
        }
    } else if (tag == 2) { /* Segments(List(IOList)) */
        void *list = *(void **)((char *)iol + 16);
        while (list) {
            int32_t ltag = *(int32_t *)((char *)list + 8);
            if (ltag != 1) break; /* Nil */
            void *head = *(void **)((char *)list + 16);
            list       = *(void **)((char *)list + 24);
            h = piolist_hash_walk(head, h);
        }
    }
    /* tag == 0 (Empty) — nothing to hash */
    return h;
}

void *march_iolist_hash_fnv1a(void *iol) {
    static const uint64_t FNV_OFFSET = UINT64_C(14695981039346656037);
    uint64_t h = piolist_hash_walk(iol, FNV_OFFSET);
    char buf[17];
    snprintf(buf, sizeof(buf), "%016" PRIx64, h);
    return march_string_lit(buf, 16);
}

/* ── Boxed SIMD vector (128-bit) ─────────────────────────────────────── */

/* Heap-box a 128-bit SIMD vector for storage in a type-erased (ptr) slot: a
 * 32-byte leaf cell tagged MARCH_SIMD_TAG with the vector kind in the hdr pad
 * slot and the 16-byte payload at offset 16 (16-aligned). No interior
 * pointers, so the ordinary rc==0 free path (march_decrc / march_free) frees
 * it with no special-case walk — see those functions' tag switches, which
 * handle MARCH_STRING_TAG/MARCH_RESOURCE_TAG specially but need no case for
 * MARCH_SIMD_TAG. */
void *march_simd_alloc(int64_t kind) {
    void *p = march_alloc(32);
    march_hdr *h = (march_hdr *)p;
    h->tag = MARCH_SIMD_TAG;
    h->pad = (int32_t)kind;
    return p;
}

void march_simd_bounds_panic(int64_t i, int64_t lanes, int64_t len) {
    fprintf(stderr,
        "march: runtime error: simd load/store out of bounds (index %lld, lanes %lld, length %lld)\n",
        (long long)i, (long long)lanes, (long long)len);
    exit(1);
}

/* Lane-index panic for extract/replace with a DYNAMIC index the refinement
 * checker could not prove in range (an unprovable obligation is silently
 * Skipped, so it is not a backstop). Separate from
 * march_simd_bounds_panic because the load/store message's (index, lanes,
 * length) triple would describe the wrong rule here: the lane rule is
 * simply 0 <= i < lanes. The interpreter raises its own error for the
 * same case (eval.ml's simd_*_extract/replace arms). */
void march_simd_lane_panic(int64_t i, int64_t lanes) {
    fprintf(stderr,
        "march: runtime error: simd lane index out of bounds (index %lld, lanes %lld)\n",
        (long long)i, (long long)lanes);
    exit(1);
}

/* SIMD vector kind byte (see MARCH_SIMD_TAG's doc comment): 0=f32x4 1=f64x2
 * 2=i32x4 3=i64x2 4=u8x16, stored in the hdr pad slot. Shared by
 * [march_poly_eq]/[march_poly_compare] (generic erased-slot compare) below
 * and any other tag-dispatched consumer that needs to interpret a SIMD
 * box's 16-byte payload (offset 16) by lane. */

/* Lane-wise equality by kind. Floats use the native `==` operator so a NaN
 * lane compares unequal (matches the interpreter's OCaml `<>` on VF32x4/
 * VF64x2 arrays) and +0.0/-0.0 compare equal (IEEE `==`, not bit-identity —
 * matches [impl Eq(F32x4)]'s per-lane `simd_f32x4_extract(...) ==
 * simd_f32x4_extract(...)` chain, itself ordinary Float `==`). Integer
 * kinds compare exactly (a plain memcmp would also work for them, but the
 * explicit per-lane loop keeps every kind's comparator shaped the same). */
static int64_t march_simd_eq(void *a, void *b) {
    int32_t ka = ((march_hdr *)a)->pad, kb = ((march_hdr *)b)->pad;
    if (ka != kb) return 0;
    const char *pa = (const char *)a + 16, *pb = (const char *)b + 16;
    switch (ka) {
        case 0: { /* f32x4 */
            float fa[4], fb[4];
            memcpy(fa, pa, sizeof(fa)); memcpy(fb, pb, sizeof(fb));
            for (int i = 0; i < 4; i++) if (fa[i] != fb[i]) return 0;
            return 1;
        }
        case 1: { /* f64x2 */
            double da[2], db[2];
            memcpy(da, pa, sizeof(da)); memcpy(db, pb, sizeof(db));
            for (int i = 0; i < 2; i++) if (da[i] != db[i]) return 0;
            return 1;
        }
        case 2: /* i32x4 */
        case 3: /* i64x2 */
        case 4: /* u8x16 */
            return memcmp(pa, pb, 16) == 0 ? 1 : 0;
        default: return 0;
    }
}

/* Ordered lane-wise compare by kind, for [march_poly_compare]'s total-order
 * contract: different kinds order by kind index (arbitrary but total and
 * stable); same kind orders lexicographically lane 0..N-1, each lane via
 * [march_compare_int]/[march_ieee_compare_double] ("0 for unordered/equal,
 * else sign of difference" — a NaN lane compares as 0/unordered against
 * everything, including itself, same as [march_poly_compare]'s boxed-float
 * arm; NOT the NaN-total [march_compare_float] that `compare` uses). */
static int64_t march_simd_compare(void *a, void *b) {
    int32_t ka = ((march_hdr *)a)->pad, kb = ((march_hdr *)b)->pad;
    if (ka != kb) return march_compare_int(ka, kb);
    const char *pa = (const char *)a + 16, *pb = (const char *)b + 16;
    switch (ka) {
        case 0: { /* f32x4 */
            float fa[4], fb[4];
            memcpy(fa, pa, sizeof(fa)); memcpy(fb, pb, sizeof(fb));
            for (int i = 0; i < 4; i++) {
                int64_t c = march_ieee_compare_double((double)fa[i], (double)fb[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        case 1: { /* f64x2 */
            double da[2], db[2];
            memcpy(da, pa, sizeof(da)); memcpy(db, pb, sizeof(db));
            for (int i = 0; i < 2; i++) {
                int64_t c = march_ieee_compare_double(da[i], db[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        case 2: { /* i32x4 */
            int32_t ia[4], ib[4];
            memcpy(ia, pa, sizeof(ia)); memcpy(ib, pb, sizeof(ib));
            for (int i = 0; i < 4; i++) {
                int64_t c = march_compare_int(ia[i], ib[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        case 3: { /* i64x2 */
            int64_t ia[2], ib[2];
            memcpy(ia, pa, sizeof(ia)); memcpy(ib, pb, sizeof(ib));
            for (int i = 0; i < 2; i++) {
                int64_t c = march_compare_int(ia[i], ib[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        case 4: { /* u8x16 */
            const uint8_t *ua = (const uint8_t *)pa, *ub = (const uint8_t *)pb;
            for (int i = 0; i < 16; i++) {
                int64_t c = march_compare_int((int64_t)ua[i], (int64_t)ub[i]);
                if (c != 0) return c;
            }
            return 0;
        }
        default: return 0;
    }
}

int64_t march_compare_string(void *a, void *b) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    size_t min_len = sa->len < sb->len ? (size_t)sa->len : (size_t)sb->len;
    int cmp = memcmp(sa->data, sb->data, min_len);
    if (cmp != 0) return cmp > 0 ? 1 : -1;
    if (sa->len < sb->len) return -1;
    if (sa->len > sb->len) return 1;
    return 0;
}

/* ── Hash ────────────────────────────────────────────────────────────────── */

/* All hashes are masked to 62 bits (non-negative, <= 2^62-1). The
 * tree-walking interpreter's Int is a 63-bit OCaml native int, so a full
 * uint64 hash cannot be represented there identically; masking to 62 bits
 * lands the value in a range BOTH backends represent exactly, giving
 * cross-backend hash() equality (the interpreter reimplements these same
 * algorithms + mask in lib/eval/eval.ml). Hash values are never persisted
 * or wire-serialized (in-memory hashtable use only) and stdlib masks
 * further to 30 bits, so narrowing the range is harmless. */
#define MARCH_HASH_MASK UINT64_C(0x3FFFFFFFFFFFFFFF)

int64_t march_hash_int(int64_t x) {
    /* Finalizer from splitmix64 */
    uint64_t v = (uint64_t)x;
    v ^= v >> 30; v *= UINT64_C(0xbf58476d1ce4e5b9);
    v ^= v >> 27; v *= UINT64_C(0x94d049bb133111eb);
    v ^= v >> 31;
    return (int64_t)(v & MARCH_HASH_MASK);
}

int64_t march_hash_float(double x) {
    uint64_t bits;
    /* -0.0 == 0.0, so it must hash as 0.0 (equal keys hash equal). */
    if (x == 0.0) x = 0.0;
    memcpy(&bits, &x, sizeof(bits));
    /* march_hash_int already masks. */
    return march_hash_int((int64_t)bits);
}

int64_t march_hash_string(void *s) {
    march_string *ms = (march_string *)s;
    /* FNV-1a 64-bit */
    uint64_t h = UINT64_C(14695981039346656037);
    for (int64_t i = 0; i < ms->len; i++) {
        h ^= (uint8_t)ms->data[i];
        h *= UINT64_C(1099511628211);
    }
    return (int64_t)(h & MARCH_HASH_MASK);
}

int64_t march_hash_bool(int64_t b) { return b; }

int64_t march_string_eq(void *a, void *b) {
    march_string *sa = (march_string *)a;
    march_string *sb = (march_string *)b;
    return sa->len == sb->len && memcmp(sa->data, sb->data, (size_t)sa->len) == 0 ? 1 : 0;
}

/* Equality for a value of statically-unknown (generic / TVar) type, as stored
 * in a polymorphic slot.  Used by structural-eq codegen for generic ADT fields,
 * where the static type gives no comparison strategy.  Dispatch on the runtime
 * shape:
 *   - identical bits (same pointer or same tagged immediate) -> equal;
 *   - any tagged immediate (low bit set) or non-heap value -> compare by value
 *     (handled by the identity check above; differing immediates are not equal);
 *   - two heap strings (MARCH_STRING_TAG) -> compare by content;
 *   - two records that carry a shape (march_records.h) -> field by field;
 *   - other heap values (nested ADTs reached through an erased slot) ->
 *     fall back to identity, since a full structural compare needs static type
 *     info unavailable here.  This is no worse than the previous pointer compare
 *     and fixes the common case of generic containers of strings. */
int64_t march_poly_eq(void *a, void *b) {
    if (a == b) return 1;
    if (MR_IS_INT_BOX(a) || MR_IS_INT_BOX(b))
        return MR_IS_INT(a) && MR_IS_INT(b) && MR_SLOT_INT(a) == MR_SLOT_INT(b);
    if (!IS_HEAP_PTR(a) || !IS_HEAP_PTR(b)) return 0;
    int32_t ta = ((march_hdr *)a)->tag, tb = ((march_hdr *)b)->tag;
    if (ta == MARCH_STRING_TAG && tb == MARCH_STRING_TAG)
        return march_string_eq(a, b);
    /* Boxed floats compare by VALUE, not box identity — two distinct boxes of
     * 3.5 are equal (float-boxing design). Also fixes the historical hazard
     * where two distinct raw-float-bit patterns got dereferenced here. */
    if (ta == MARCH_FLOAT_TAG && tb == MARCH_FLOAT_TAG)
        return march_unbox_float(a) == march_unbox_float(b) ? 1 : 0;
    /* Boxed SIMD vectors (MARCH_SIMD_TAG, march_simd_alloc): compare by lane
     * VALUE, not box identity — without this arm two distinct boxes holding
     * the same lanes fell through to the `return 0` default (silently
     * "not equal" for content that IS equal), and worse, a compiled generic
     * comparison of two DIFFERENT vectors could read as equal via whatever
     * the caller's fallback happened to be. See march_simd_eq's doc comment
     * for the exact lane-compare semantics (NaN != NaN, +0.0 == -0.0). */
    if (ta == MARCH_SIMD_TAG && tb == MARCH_SIMD_TAG)
        return march_simd_eq(a, b);
    /* Two payload atoms (`:ok(7)`) reached through an erased slot. */
    if (ta == MARCH_ATOM_TAG && tb == MARCH_ATOM_TAG)
        return march_atom_eq(a, b);
    /* Two records of unknown static type: by their shapes, field by field. */
    if (ta == 0 && tb == 0) return march_record_eq_erased(a, b);
    return 0;
}

/* Ordered generic compare for erased-slot operands (-1/0/1). See the header
 * doc. Nothing calls this yet — the fallback_cmp codegen wiring is stage 2. */
int64_t march_poly_compare(void *a, void *b) {
    if (a == b) return 0;
    /* Tagged immediates (odd low bit) → untag and integer-compare. A raw heap
     * ptr on one side and a tagged int on the other cannot be ordered
     * meaningfully; the tagged-vs-tagged case is the real one. */
    int a_imm = MR_IS_INT(a);
    int b_imm = MR_IS_INT(b);
    if (a_imm && b_imm) {
        int64_t ia = MR_SLOT_INT(a), ib = MR_SLOT_INT(b);
        return march_compare_int(ia, ib);
    }
    if (!IS_HEAP_PTR(a) || !IS_HEAP_PTR(b)) return 0;
    int32_t ta = ((march_hdr *)a)->tag, tb = ((march_hdr *)b)->tag;
    if (ta == MARCH_FLOAT_TAG && tb == MARCH_FLOAT_TAG)
        return march_ieee_compare_double(march_unbox_float(a), march_unbox_float(b));
    if (ta == MARCH_STRING_TAG && tb == MARCH_STRING_TAG)
        return march_compare_string(a, b);
    /* Boxed SIMD vectors: same rationale as march_poly_eq's arm above — a
     * lane-wise total order (kind, then lexicographic by lane) instead of
     * meaningless box-identity comparison. See march_simd_compare. */
    if (ta == MARCH_SIMD_TAG && tb == MARCH_SIMD_TAG)
        return march_simd_compare(a, b);
    return 0;  /* structural order needs static type info unavailable here */
}

/* Wraps modulo 2^64 (unsigned arithmetic: signed overflow is UB in C); the
 * compiled caller then reduces to March's 63-bit Int.  A negative exponent
 * panics with the interpreter's message. */
int64_t march_int_pow(int64_t base, int64_t exp) {
    if (exp < 0) {
        march_panic_owned(march_string_lit("int_pow: negative exponent", 26));
        return 0;
    }
    uint64_t result = 1, b = (uint64_t)base;
    while (exp > 0) {
        if (exp & 1) result *= b;
        b *= b;
        exp >>= 1;
    }
    return (int64_t)result;
}

/* Render a boxed SIMD vector's Show output for [march_value_to_string]'s
 * type-erased path — "F32x4[1., 2., 3., 4.]" etc, lane-for-lane identical
 * to stdlib/simd.march's `impl Show(<Type>)` (`"F32x4[" ++
 * to_string(extract(v,0)) ++ ", " ++ ... ++ "]"`), so a vector reaching
 * this generic path (e.g. `show`/`to_string` on an erased/polymorphic
 * slot) renders the same as a direct `show(v)` call instead of the
 * previous "#<tag:-4>" placeholder. Reuses [march_float_to_string]'s exact
 * %.12g-plus-trailing-dot algorithm for float lanes (byte-for-byte the
 * interpreter's `string_of_float`) and [march_int_to_string]'s %lld for
 * integer lanes (u8 lanes widen to Int first, matching
 * `simd_u8x16_extract`'s zero-extend contract). Builds via repeated
 * [march_string_concat] rather than one big buffer — Show is not a hot
 * path, and this way every piece (literal, float, int) goes through the
 * SAME formatting helper the rest of the runtime already uses, so a future
 * change to float/int formatting can't silently diverge here. */
static void *march_simd_to_string(void *v) {
    int32_t kind = ((march_hdr *)v)->pad;
    const char *pa = (const char *)v + 16;
    static const char *const names[5] = { "F32x4", "F64x2", "I32x4", "I64x2", "U8x16" };
    static const int lane_counts[5] = { 4, 2, 4, 2, 16 };
    if (kind < 0 || kind > 4) {
        char buf[64];
        int n = snprintf(buf, sizeof(buf), "#<tag:%d>", (int)MARCH_SIMD_TAG);
        return march_string_lit(buf, n);
    }
    void *acc = march_string_lit(names[kind], (int64_t)strlen(names[kind]));
    {
        void *bracket = march_string_lit("[", 1);
        void *next = march_string_concat(acc, bracket);
        march_decrc(acc); march_decrc(bracket);
        acc = next;
    }
    int n = lane_counts[kind];
    for (int i = 0; i < n; i++) {
        void *piece;
        switch (kind) {
            case 0: { float f;    memcpy(&f, pa + (size_t)i * 4, 4); piece = march_float_to_string((double)f); break; }
            case 1: { double d;   memcpy(&d, pa + (size_t)i * 8, 8); piece = march_float_to_string(d); break; }
            case 2: { int32_t x;  memcpy(&x, pa + (size_t)i * 4, 4); piece = march_int_to_string((int64_t)x); break; }
            case 3: { int64_t x;  memcpy(&x, pa + (size_t)i * 8, 8); piece = march_int_to_string(x); break; }
            default: { uint8_t x; memcpy(&x, pa + (size_t)i, 1);      piece = march_int_to_string((int64_t)x); break; }
        }
        void *next = march_string_concat(acc, piece);
        march_decrc(acc); march_decrc(piece);
        acc = next;
        if (i + 1 < n) {
            void *sep = march_string_lit(", ", 2);
            next = march_string_concat(acc, sep);
            march_decrc(acc); march_decrc(sep);
            acc = next;
        }
    }
    {
        void *close = march_string_lit("]", 1);
        void *next = march_string_concat(acc, close);
        march_decrc(acc); march_decrc(close);
        acc = next;
    }
    return acc;
}

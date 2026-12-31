/* Records at run time: the shape registry and the record_* builtins, shared by
 * the native and the browser runtime (march_portable.h).  The browser runtime
 * holds every field in the same 8-byte slot; its pointers are the low word. */
#ifndef MARCH_RECORDS_H
#define MARCH_RECORDS_H

/* Float is the one record kind that is NOT niche-safe: 0.0's bits are 0, which
 * collides with the None niche, and a nonzero float's bits are not a valid heap
 * pointer.  llvm_emit decodes a *concrete* Option(Float) as BOXED
 * (Repr.niche_payload_ok TFloat = false): None = tag-0 heap cell, Some(f) =
 * tag-1 cell with a `ptr` field at offset 16 holding a march_alloc_float box —
 * NOT the raw double.  The compiler's generic Boxed-ADT ctor convention treats
 * every ctor field slot as pointer-width and, for a Float field, loads it as
 * `ptr` then calls march_unbox_float(ptr) to recover the double (see
 * march_string_to_float's identical float-boxing convention, and the SIGSEGV
 * that motivated it: storing the raw double bits directly at offset 16 makes
 * march_unbox_float dereference the float's own bit pattern as a heap
 * pointer). So for an 'f' *call site* we must return that boxed-of-boxed
 * shape; the uniform niche return would read stored 0.0 back as None and
 * make the boxed decoder dereference raw float bits as a pointer → SIGSEGV.
 *
 * The OPTION ENCODING is keyed on the CALL-SITE expected_kind, never the stored
 * kind: an erased ('g') read still gets the niche encoding both sides expect, so
 * this does not reintroduce the boxed-cell-misread-by-niche-decoder regression
 * (the "74 depot failures" that motivated niche-for-erased).  The PAYLOAD, by
 * contrast, is keyed on the STORED kind — an erased read of a Float field gets
 * the march_alloc_float box (rec_box_erased_float), because raw bits are not a
 * representation any erased consumer can classify. */
static void *rec_box_none_float(void) {
    return march_alloc(16);                     /* tag=0 (None), no fields */
}
/* [field] is already in the UNIFORM representation — for a Float that means a
 * march_alloc_float box, never the raw IEEE-754 bits.  The paragraph above
 * states that contract, and the decode side proves it: llvm_case loads
 * Option.Some's field 0 with the type of the ctor's DECLARED field (`Some(a)` →
 * TVar → "ptr"), and the branch body then reaches the concrete `Float` binder
 * through Llvm_ctx.coerce ("ptr","double"), which IS
 * `call double @march_unbox_float(ptr %f)`.  Storing raw bits here made
 * march_unbox_float dereference 0x3FE0000000000000 (0.5) as a heap address —
 * the SIGSEGV in this file's companion todo and depot's "Float type default in
 * blank".
 *
 * Taking an already-uniform [field] rather than raw bits is what keeps the
 * mixed case right: a Float written through an ERASED record_put is stored
 * under kind 'g' as a box already, so re-boxing it would nest two cells.
 *
 * This is a RUNTIME-ONLY change and is NOT the boxing attempt PR #315 reverted:
 * that one also remapped concrete `TFloat` ctor field SLOTS to "ptr" in
 * llvm_eq/llvm_emit/llvm_case, which broke the inline-double ABI six native
 * goldens pin (float_generic_field_abi et al).  Those slot rules are untouched
 * here; only this cell's field is brought in line with how the compiler already
 * reads it. */
static void *rec_box_some_float(void *field) {
    void *r = march_alloc(16 + 8);
    *(int32_t *)((char *)r + 8) = 1;            /* tag = 1 = Some */
    *(void **)((char *)r + 16)  = field;
    return r;
}

/* A Float crossing into a type-ERASED (uniform ptr) slot is a march_alloc_float
 * box (MARCH_FLOAT_TAG), never raw bits — the same convention Llvm_ctx.coerce
 * ("double","ptr") emits on the compiled side, and the only form a downstream
 * erased consumer can classify (march_value_to_string, generic eq, RC's
 * IS_HEAP_PTR).  Raw bits both crash those consumers and alias the niche None
 * for 0.0. */
static void *rec_box_erased_float(int64_t bits) {
    union { double d; int64_t i; } u;
    u.i = bits;
    return march_alloc_float(u.d);
}

/* [stored_kind] is the field's real kind, [kind] the CALL SITE's expected one.
 * They differ whenever the static type is erased ('g') or lying, and a stored
 * Float is the one case where the two representations are incompatible rather
 * than merely differently-named — every other kind is already uniform in
 * [bits].  So the only thing keyed on [stored_kind] is whether the payload
 * still needs its box; the Option ENCODING stays keyed on [kind]. */
static void *rec_some_k(int64_t bits, char stored_kind, char kind) {
    void *uniform = (stored_kind == 'f')
        ? rec_box_erased_float(bits)
        : (void *)(uintptr_t)bits;
    return (kind == 'f') ? rec_box_some_float(uniform) : uniform;
}

static void *rec_none_k(char kind) {
    if (kind == 'f') return rec_box_none_float();
    return (void *)0;
}

/* ── Record shape registry + record introspection builtins ───────────────
 *
 * Native records are heap cells with tag 0 and fields stored SORTED BY NAME
 * at offsets 16 + i*8 — but the cell itself carries no field names.  To make
 * the record introspection builtins (record_keys/values/entries/get/put/
 * has_key/from_list) work natively, the compiler stores a SHAPE ID in the
 * otherwise-unused header pad word (march_hdr.pad, offset 12; march_alloc
 * zeroes it, so legacy/C-built cells read as shape 0 = "no metadata").
 *
 * A shape is interned from a canonical descriptor string:
 *
 *     "name:k;name:k;...;"      (names sorted ascending, k = field kind)
 *
 * Field kinds describe the natural in-slot representation:
 *     'i'  Int/Bool/Unit/Atom — raw int64_t
 *     'f'  Float              — raw double bits
 *     'p'  heap pointer       — String/ADT/tuple/record/closure
 *     'g'  generic/unknown    — bits as received from a type-erased context
 *
 * Value conventions at the builtin boundaries (must match llvm_emit.ml):
 *   - OUT into ANY ptr-sized generic slot (List payload, Option Some payload,
 *     record_entries pair snd, dynamic field reads): the UNIFORM convention —
 *     'i' fields are low-bit tagged ((n<<1)|1) because compiled code reads
 *     generic ctor AND tuple slots as ptr and untags scalar views
 *     conditionally (ashr iff odd); 'f' raw double bits; 'p'/'g' bits as-is.
 *     Compiled tuple slots are uniform too (ETuple stores scalars through
 *     coerce i64→ptr = tag), so pair snd MUST be tagged, not natural.
 *   - IN (record_put value): UNIFORM repr with an explicit kind argument
 *     supplied by the call site (the EApp special case tags scalar i64s;
 *     natural repr would make an even Int >= 4096 indistinguishable from a
 *     heap pointer).  An even plausible-heap value under a scalar kind means
 *     the static type lied (type-erased heterogeneous flow) and the field
 *     kind is downgraded to 'g' so the bits round-trip unmodified.
 *   - IN (record_from_list pair values): UNIFORM repr (the pairs come from
 *     compiled tuple slots / record_entries) — 'i' values are conditionally
 *     untagged to natural before storing.
 *
 * RC contract: arguments are BORROWED (see borrow.ml extern_borrow_table);
 * results are fresh +1.  Any heap value aliased into a result gets incrc'd.
 */

typedef struct march_record_shape {
    int32_t   nfields;
    char    **names;      /* sorted ascending, NUL-terminated */
    int64_t  *name_lens;
    char     *kinds;      /* one of 'i','f','p','g' per field */
    char     *desc;       /* owned canonical descriptor string */
    /* The compiler's deep drop for records of this shape, or NULL.  Set once
     * by march_record_register_drops for a descriptor that names one (its
     * "#__drop$R.." suffix, which also makes the shape id distinct per field
     * TYPES); read by march_decrc_erased. */
    _Atomic(void *) drop;
    /* This runtime built the record (record_from_list, record_put, a dynamic
     * update): the descriptor ends in a bare '#'.  No compiler drop fits it;
     * its heap fields are released by kind (rec_release_owned). */
    int runtime_built;
    /* The id of the runtime_built shape with the same fields, or 0. */
    _Atomic int32_t runtime_twin;
} march_record_shape;

/* Shape registry.  Writers ([march_record_shape_intern]) hold [rec_shape_mu];
 * readers ([rec_shape_of], reached from every dynamic field access on any
 * scheduler thread) take no lock.  So the table is never realloc'd in place:
 * growing publishes a fresh copy and RETIRES the old array without freeing it
 * (a reader may still be indexing it), and [rec_shape_count] is published
 * with release order after the entry it covers is written.  Total retired
 * memory is bounded by the final table size (doubling).  A realloc here was a
 * heap-use-after-free under ASAN (march_record_field_dyn in __drop$CnState
 * reading the array a concurrent intern had just freed). */
static march_record_shape **rec_shape_table = NULL;   /* index = id - 1 */
static int32_t rec_shape_count = 0;
static int32_t rec_shape_cap   = 0;
static pthread_mutex_t rec_shape_mu = PTHREAD_MUTEX_INITIALIZER;

static void rec_panic(const char *msg) {
    march_panic_owned(march_string_lit(msg, (int64_t)strlen(msg)));
}

/* Parse a canonical descriptor into a shape struct (assumes valid input). */
static march_record_shape *rec_shape_parse(const char *desc) {
    march_record_shape *s = calloc(1, sizeof(march_record_shape));
    size_t dlen = strlen(desc) + 1;
    s->desc = malloc(dlen);
    memcpy(s->desc, desc, dlen);
    s->runtime_built = dlen > 1 && desc[dlen - 2] == '#';
    int32_t n = 0;
    for (const char *p = desc; *p; p++) if (*p == ';') n++;
    s->nfields   = n;
    s->names     = calloc(n > 0 ? n : 1, sizeof(char *));
    s->name_lens = calloc(n > 0 ? n : 1, sizeof(int64_t));
    s->kinds     = calloc(n > 0 ? n : 1, 1);
    const char *p = desc;
    for (int32_t i = 0; i < n; i++) {
        const char *colon = p;
        while (*colon != ':') colon++;
        size_t len = (size_t)(colon - p);
        s->names[i] = malloc(len + 1);
        memcpy(s->names[i], p, len);
        s->names[i][len] = '\0';
        s->name_lens[i] = (int64_t)len;
        s->kinds[i] = colon[1];
        p = colon + 3;            /* skip "k;" */
    }
    return s;
}

/* Intern a descriptor string, returning its shape id (>= 1). */
int32_t march_record_shape_intern(const char *desc) {
    size_t dlen = strlen(desc);
    pthread_mutex_lock(&rec_shape_mu);
    MR_ROOT(rec_shape_table);
    for (int32_t i = 0; i < rec_shape_count; i++) {
        if (strlen(rec_shape_table[i]->desc) == dlen && memcmp(rec_shape_table[i]->desc, desc, dlen) == 0) {
            pthread_mutex_unlock(&rec_shape_mu);
            return i + 1;
        }
    }
    if (rec_shape_count == rec_shape_cap) {
        int32_t cap = rec_shape_cap ? rec_shape_cap * 2 : 32;
        march_record_shape **grown = calloc((size_t)cap, sizeof(*grown));
        if (rec_shape_count > 0)
            memcpy(grown, rec_shape_table, (size_t)rec_shape_count * sizeof(*grown));
        /* The old array is retired, not freed: see the registry comment. */
        __atomic_store_n(&rec_shape_table, grown, __ATOMIC_RELEASE);
        rec_shape_cap = cap;
    }
    rec_shape_table[rec_shape_count] = rec_shape_parse(desc);
    int32_t id = rec_shape_count + 1;
    __atomic_store_n(&rec_shape_count, id, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&rec_shape_mu);
    return id;
}

/* Called by compiled code after every record allocation.  [cache] is a
 * per-shape module global that memoizes the interned id (racy by design:
 * the intern is idempotent). */
void march_record_set_shape(void *rec, const char *desc, int32_t *cache) {
    /* Relaxed atomics: the same plain ldr/str, but the idempotent race is
     * not a C data race (and not a TSAN report). */
    int32_t id = __atomic_load_n(cache, __ATOMIC_RELAXED);
    if (id == 0) {
        id = march_record_shape_intern(desc);
        __atomic_store_n(cache, id, __ATOMIC_RELAXED);
    }
    ((march_hdr *)rec)->pad = id;
}

static march_record_shape *rec_shape_of(void *rec) {
    int32_t id = ((march_hdr *)rec)->pad;
    if (id <= 0 || id > __atomic_load_n(&rec_shape_count, __ATOMIC_ACQUIRE)) return NULL;
    return __atomic_load_n(&rec_shape_table, __ATOMIC_ACQUIRE)[id - 1];
}

/* ── Deep release of a record through an erased type ──────────────────────
 * A record released where its static type is a type variable (a lambda's
 * erased parameter, an element released by a generic container's drop) is a
 * bare release that names no layout, so it freed the cell and leaked every
 * heap field (a String name, a List).  The compiler tags the shape of each
 * record type that owns a heap field with that type's deep drop
 * (Llvm_data.shape_desc_with_drop) and registers the pair from main's
 * prologue; an erased release of a record cell with such a shape runs the
 * drop, which releases the cell and, when that freed it, its fields.
 * Anything else is released exactly as before.  Lookups take no lock: a
 * shape's drop is written once, before the scheduler starts, and a record
 * of that shape is built by code that runs after it.
 * specs/progress/2026-10-12-erased-record-shallow-release.md */
typedef void (*march_rec_drop_fn)(void *rec);

void march_record_register_drops(void **triples, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        const char *desc  = (const char *)triples[3 * i];
        int32_t    *cache = (int32_t *)triples[3 * i + 1];
        void       *drop  = triples[3 * i + 2];
        int32_t id = __atomic_load_n(cache, __ATOMIC_RELAXED);
        if (id == 0) {
            id = march_record_shape_intern(desc);
            __atomic_store_n(cache, id, __ATOMIC_RELAXED);
        }
        march_record_shape *s =
            __atomic_load_n(&rec_shape_table, __ATOMIC_ACQUIRE)[id - 1];
        atomic_store_explicit(&s->drop, drop, memory_order_release);
    }
}

void march_decrc_erased(void *p);
void march_decrc_erased_local(void *p);

/* Release a record this runtime built, and its fields if that freed it.  Such
 * a record took a reference to each of its heap fields when it was built.  The
 * field's own type is not known, so what a list or a variant in it holds is
 * not released (a leak, as for any erased value). */
static void rec_release_owned(march_record_shape *s, void *rec, int local) {
    int64_t few[16];
    int32_t n = s->nfields;
    int64_t *fields = n <= 16 ? few : malloc((size_t)n * sizeof *fields);
    memcpy(fields, (char *)rec + 16, (size_t)n * sizeof *fields);
    if (local ? march_decrc_local_freed(rec) : march_decrc_freed(rec)) {
        for (int32_t i = 0; i < n; i++) {
            if (s->kinds[i] != 'p' && s->kinds[i] != 'g') continue;
            void *child = (void *)(intptr_t)fields[i];
            if (local) march_decrc_erased_local(child); else march_decrc_erased(child);
        }
    }
    if (fields != few) free(fields);
}

/* Whether [p] is a record this runtime built; released here if so. */
static int rec_released_owned(void *p, int local) {
    march_hdr *h = (march_hdr *)p;
    if (h->tag != 0 || h->pad <= 0) return 0;
    march_record_shape *s = rec_shape_of(p);
    if (!s || !s->runtime_built) return 0;
    rec_release_owned(s, p, local);
    return 1;
}

static march_rec_drop_fn rec_erased_drop(void *p) {
    march_hdr *h = (march_hdr *)p;
    if (h->tag != 0 || h->pad <= 0) return NULL;
    int32_t id = h->pad;
    if (id > __atomic_load_n(&rec_shape_count, __ATOMIC_ACQUIRE)) return NULL;
    march_record_shape *s = __atomic_load_n(&rec_shape_table, __ATOMIC_ACQUIRE)[id - 1];
    return (march_rec_drop_fn)atomic_load_explicit(&s->drop, memory_order_acquire);
}

void march_decrc_erased(void *p) {
    if (!IS_HEAP_PTR(p)) return;
    march_rec_drop_fn drop = rec_erased_drop(p);
    if (drop) drop(p); else if (!rec_released_owned(p, 0)) march_decrc(p);
}

void march_decrc_erased_local(void *p) {
    if (!IS_HEAP_PTR(p)) return;
    march_rec_drop_fn drop = rec_erased_drop(p);
    if (drop) drop(p); else if (!rec_released_owned(p, 1)) march_decrc_local(p);
}

static int64_t rec_field_raw(void *rec, int32_t i) {
    return *(int64_t *)((char *)rec + 16 + (size_t)i * 8);
}

/* A record cell as march_ctor_desc.h reads one whose static type is unknown:
 * [rec_view_shape] is its shape, or NULL for a cell that is no record.  An
 * actor's struct carries a shape too (get_actor_field); its bookkeeping fields
 * start with '$', which no March name does, and it is never a record: two
 * actors with equal state are two actors. */
static const march_record_shape *rec_view_shape(const void *cell) {
    const march_hdr *h = (const march_hdr *)cell;
    if (h->tag != 0 || h->pad <= 0) return NULL;
    const march_record_shape *s = rec_shape_of((void *)(uintptr_t)cell);
    if (!s) return NULL;
    for (int32_t i = 0; i < s->nfields; i++)
        if (s->names[i][0] == '$') return NULL;
    return s;
}
static int32_t rec_view_nfields(const march_record_shape *s) { return s->nfields; }
static const char *rec_view_name(const march_record_shape *s, int32_t i) { return s->names[i]; }
static char rec_view_kind(const march_record_shape *s, int32_t i) { return s->kinds[i]; }

static void rec_field_set(void *rec, int32_t i, int64_t bits) {
    *(int64_t *)((char *)rec + 16 + (size_t)i * 8) = bits;
}

/* Plausible-heap-pointer test, mirroring IS_HEAP_PTR in march_runtime.c:
 * even, above the first page, positive.  Used to detect statically-typed
 * scalar slots that actually carry a heap pointer (type-erased heterogeneous
 * flows whose static types lie about the runtime value). */
#define REC_PLAUSIBLE_HEAP(bits) \
    ((((uint64_t)(bits)) & 1u) == 0 && (uint64_t)(bits) >= 4096u && (bits) > 0)

/* Field value for ANY generic ptr-sized slot (List payload / Some payload /
 * record_entries pair snd / dynamic field read): the UNIFORM convention —
 * tag ints, raw float bits, incrc heap values.
 *
 * A 'f' field comes back as RAW bits, so every caller that hands the result to
 * an ERASED consumer must route it through [rec_box_erased_float] instead (see
 * [rec_field_out_uniform] just below).  Kept raw here because
 * [march_record_get]'s concrete-Option(Float) path re-boxes it itself. */
static int64_t rec_field_out_adt(void *rec, int32_t i, char kind) {
    int64_t raw = rec_field_raw(rec, i);
    switch (kind) {
    case 'i': return (int64_t)(intptr_t)MR_INT_SLOT(raw);
    case 'f': return raw;
    default:  march_incrc((void *)(intptr_t)raw);   /* guarded for 'g' */
              return raw;
    }
}

/* [rec_field_out_adt] for a slot whose consumer is genuinely ERASED — a
 * record_values list element, a record_entries pair snd.  Those are typed
 * List('a) / List((String, 'a)) with nothing to pin 'a, so the value must be
 * in the honest uniform representation: a Float is a march_alloc_float box,
 * not raw IEEE-754 bits.  Raw bits there made `println(record_values(r))`
 * SIGSEGV on the first Float field (march_value_to_string dereferencing the
 * double's own bit pattern), and would equally break generic eq/hash/RC. */
static int64_t rec_field_out_uniform(void *rec, int32_t i, char kind) {
    if (kind == 'f')
        return (int64_t)(intptr_t)rec_box_erased_float(rec_field_raw(rec, i));
    return rec_field_out_adt(rec, i, kind);
}

/* Slot-to-slot copy within record cells (record_put rebuilding a cell):
 * bits verbatim, +1 reference on aliased heap values. */
static int64_t rec_field_copy(void *rec, int32_t i, char kind) {
    int64_t raw = rec_field_raw(rec, i);
    if (kind == 'p' || kind == 'g') march_incrc((void *)(intptr_t)raw);
    return raw;
}

/* Normalize an incoming (bits, kind) pair to the natural slot value and the
 * honest field kind, then take any needed +1 reference.
 *
 *   'i'/'g'  UNIFORM bits (record_put call sites tag scalars, generic paths
 *        and record_from_list pair snd are uniform already): odd = tagged int
 *        (untag to natural, kind 'i'); even = heap pointer or erased raw bits
 *        flowing through a lying static type (store verbatim, kind 'g',
 *        guarded incrc).  Natural repr would be ambiguous here: an even int
 *        >= 4096 is bit-identical to a heap pointer.
 *   'f'  raw double bits.   'p'  heap pointer (+1 ref).
 */
static int64_t rec_field_norm_uniform(int64_t bits, char *kind) {
    if (MR_IS_INT((void *)(intptr_t)bits)) {              /* tagged int */
        *kind = 'i';
        return MR_SLOT_INT((void *)(intptr_t)bits);
    }
    if (REC_PLAUSIBLE_HEAP(bits)) {
        if (*kind != 'p') *kind = 'g';
        march_incrc((void *)(intptr_t)bits);              /* guarded */
        return bits;
    }
    if (*kind != 'g') *kind = 'i';                        /* small even raw */
    return bits;
}

static int64_t rec_field_norm_in(int64_t bits, char *kind) {
    switch (*kind) {
    case 'i':
    case 'g':
        return rec_field_norm_uniform(bits, kind);
    case 'p':
        march_incrc((void *)(intptr_t)bits);
        return bits;
    default:   /* 'f' */
        return MR_ARG_FLOAT_BITS(bits);
    }
}

static int32_t rec_find_field(march_record_shape *s, const char *name, int64_t len) {
    for (int32_t i = 0; i < s->nfields; i++) {
        if (s->name_lens[i] == len && memcmp(s->names[i], name, (size_t)len) == 0)
            return i;
    }
    return -1;
}

/* List/Option/tuple cell constructors (same layout as compiled allocs). */
static void *rec_nil(void) { return march_alloc(16); }            /* tag 0 */

static void *rec_cons(int64_t head_bits, void *tail) {
    void *c = march_alloc(16 + 16);
    ((march_hdr *)c)->tag = 1;
    *(int64_t *)((char *)c + 16) = head_bits;
    *(void **)((char *)c + 24)   = tail;
    return c;
}

static void *rec_pair(void *fst, int64_t snd_bits) {
    void *t = march_alloc(16 + 16);                                /* tag 0 */
    *(void **)((char *)t + 16)   = fst;
    *(int64_t *)((char *)t + 24) = snd_bits;
    return t;
}

/* rec_none/rec_some removed — replaced by rec_none_k/rec_some_k above. */

static march_record_shape *rec_shape_or_panic(void *rec, const char *who) {
    march_record_shape *s = rec_shape_of(rec);
    if (!s) {
        char buf[192];
        /* Identify WHAT the shapeless value actually is, so a suite-wide
           failure report is self-diagnosing: null, a tagged immediate (low
           bit set), or a heap cell whose ctor tag reveals the type it was
           actually built as (-1 = string). */
        if (!rec)
            snprintf(buf, sizeof buf,
                     "%s: value carries no record shape metadata (value is null)",
                     who);
        else if (((uintptr_t)rec & 1u) != 0)
            snprintf(buf, sizeof buf,
                     "%s: value carries no record shape metadata "
                     "(value is a tagged immediate: %lld)",
                     who, (long long)((intptr_t)rec >> 1));
        else
            snprintf(buf, sizeof buf,
                     "%s: value carries no record shape metadata "
                     "(heap cell tag=%d rc=%lld)",
                     who, ((march_hdr *)rec)->tag,
                     (long long)((march_hdr *)rec)->rc);
        rec_panic(buf);
    }
    return s;
}

/* record_keys(rec) -> List(String), sorted by field name. */
void *march_record_keys(void *rec) {
    march_record_shape *s = rec_shape_or_panic(rec, "record_keys");
    void *list = rec_nil();
    for (int32_t i = s->nfields - 1; i >= 0; i--) {
        void *k = march_string_lit(s->names[i], s->name_lens[i]);
        list = rec_cons((int64_t)(intptr_t)k, list);
    }
    return list;
}

/* record_values(rec) -> List(value), sorted by field name. */
void *march_record_values(void *rec) {
    march_record_shape *s = rec_shape_or_panic(rec, "record_values");
    void *list = rec_nil();
    for (int32_t i = s->nfields - 1; i >= 0; i--)
        list = rec_cons(rec_field_out_uniform(rec, i, s->kinds[i]), list);
    return list;
}

/* record_entries(rec) -> List((String, value)), sorted by field name.
 * Pair snd uses the UNIFORM convention (tagged ints) — compiled tuple slots
 * are uniform: ETuple stores scalars through coerce i64→ptr (tag) and all
 * destructure paths untag scalar views conditionally. */
void *march_record_entries(void *rec) {
    march_record_shape *s = rec_shape_or_panic(rec, "record_entries");
    void *list = rec_nil();
    for (int32_t i = s->nfields - 1; i >= 0; i--) {
        void *k = march_string_lit(s->names[i], s->name_lens[i]);
        void *pair = rec_pair(k, rec_field_out_uniform(rec, i, s->kinds[i]));
        list = rec_cons((int64_t)(intptr_t)pair, list);
    }
    return list;
}

/* record_get(rec, key, expected_kind) -> Option(value).
 * expected_kind is the shape_kind_char of the payload type at the call site
 * (passed from llvm_emit.ml).  Used for the None case (field absent) so the
 * compiler-side dispatch (niche or boxed) matches the returned value. */
void *march_record_get(void *rec, void *key, int64_t expected_kind) {
    march_record_shape *s = rec_shape_or_panic(rec, "record_get");
    march_string *ks = (march_string *)key;
    int32_t i = rec_find_field(s, ks->data, ks->len);
    if (i < 0) return rec_none_k((char)expected_kind);
    /* Representation must match the call-site decoder (expected_kind), which for
     * a concrete Option(Float) is BOXED — not the stored kind.  The stored kind
     * still matters: an ERASED ('g') call site reading a Float field needs the
     * uniform march_alloc_float box, which only [s->kinds[i]] can reveal. */
    return rec_some_k(rec_field_out_adt(rec, i, s->kinds[i]),
                      s->kinds[i], (char)expected_kind);
}

/* record_has_key(rec, key) -> Bool (i64 0/1). */
int64_t march_record_has_key(void *rec, void *key) {
    march_record_shape *s = rec_shape_or_panic(rec, "record_has_key");
    march_string *ks = (march_string *)key;
    return rec_find_field(s, ks->data, ks->len) >= 0 ? 1 : 0;
}

/* Build a descriptor with field (name, kind) inserted in sorted order. */
static char *rec_desc_insert(march_record_shape *s, const char *name,
                             int64_t len, char kind, int32_t *out_pos) {
    size_t cap = strlen(s->desc) + (size_t)len + 8;
    char *desc = malloc(cap);
    size_t w = 0;
    int32_t pos = s->nfields;
    int inserted = 0;
    for (int32_t i = 0; i < s->nfields; i++) {
        size_t minlen = (size_t)(len < s->name_lens[i] ? len : s->name_lens[i]);
        int cmp = inserted ? 1 : memcmp(name, s->names[i], minlen);
        if (cmp == 0 && !inserted)
            cmp = (len < s->name_lens[i]) ? -1 : (len > s->name_lens[i] ? 1 : 0);
        if (!inserted && cmp < 0) {
            w += (size_t)snprintf(desc + w, cap - w, "%.*s:%c;", (int)len, name, kind);
            pos = i;
            inserted = 1;
        }
        w += (size_t)snprintf(desc + w, cap - w, "%s:%c;", s->names[i], s->kinds[i]);
    }
    if (!inserted)
        w += (size_t)snprintf(desc + w, cap - w, "%.*s:%c;", (int)len, name, kind);
    *out_pos = pos;
    return desc;
}

/* Build a descriptor identical to s but with field fi's kind replaced. */
static char *rec_desc_with_kind(march_record_shape *s, int32_t fi, char kind) {
    size_t cap = strlen(s->desc) + 1;
    char *desc = malloc(cap);
    size_t w = 0;
    for (int32_t i = 0; i < s->nfields; i++) {
        char k = (i == fi) ? kind : s->kinds[i];
        w += (size_t)snprintf(desc + w, cap - w, "%s:%c;", s->names[i], k);
    }
    return desc;
}

/* Give [desc] (freed here) the runtime_built mark and intern it. */
static int32_t rec_intern_runtime(char *desc) {
    size_t n = strlen(desc);
    char *marked = malloc(n + 2);
    memcpy(marked, desc, n);
    memcpy(marked + n, "#", 2);
    free(desc);
    int32_t id = march_record_shape_intern(marked);
    free(marked);
    return id;
}

/* The shape id for a copy of [rec] (shape [s]) whose field kinds are the same
 * and, when [heap_changed], one of whose heap fields was replaced.  The new
 * value may have another type than the old one, so the compiler's drop for
 * [s] no longer fits. */
static int32_t rec_copy_shape(void *rec, march_record_shape *s, int heap_changed) {
    if (s->runtime_built || !heap_changed) return ((march_hdr *)rec)->pad;
    int32_t id = atomic_load_explicit(&s->runtime_twin, memory_order_acquire);
    if (id == 0) {
        id = rec_intern_runtime(rec_desc_with_kind(s, -1, 0));
        atomic_store_explicit(&s->runtime_twin, id, memory_order_release);
    }
    return id;
}

static int rec_kind_is_heap(char k) { return k == 'p' || k == 'g'; }

/* record_put(rec, key, value, kind) -> new record with the field set (or
 * added, interning an extended shape at runtime).  [value] arrives in UNIFORM
 * representation (scalars low-bit tagged); [kind] is the call site's static
 * kind char. */
void *march_record_put(void *rec, void *key, void *value, int64_t kind) {
    march_record_shape *s = rec_shape_or_panic(rec, "record_put");
    march_string *ks = (march_string *)key;
    char k = (char)kind;
    int64_t vbits = rec_field_norm_in((int64_t)(intptr_t)value, &k);
    int32_t fi = rec_find_field(s, ks->data, ks->len);
    if (fi >= 0) {
        /* Existing field: copy cell, overwrite one slot. */
        char fk = k;
        void *out = march_alloc(16 + (size_t)s->nfields * 8);
        for (int32_t i = 0; i < s->nfields; i++) {
            if (i == fi) rec_field_set(out, i, vbits);
            else         rec_field_set(out, i, rec_field_copy(rec, i, s->kinds[i]));
        }
        if (fk == s->kinds[fi]) {
            ((march_hdr *)out)->pad = rec_copy_shape(rec, s, rec_kind_is_heap(fk));
        } else {
            ((march_hdr *)out)->pad = rec_intern_runtime(rec_desc_with_kind(s, fi, fk));
        }
        return out;
    }
    /* New field: intern the extended shape. */
    int32_t pos;
    int32_t id = rec_intern_runtime(rec_desc_insert(s, ks->data, ks->len, k, &pos));
    void *out = march_alloc(16 + ((size_t)s->nfields + 1) * 8);
    for (int32_t i = 0; i < pos; i++)
        rec_field_set(out, i, rec_field_copy(rec, i, s->kinds[i]));
    rec_field_set(out, pos, vbits);
    for (int32_t i = pos; i < s->nfields; i++)
        rec_field_set(out, i + 1, rec_field_copy(rec, i, s->kinds[i]));
    ((march_hdr *)out)->pad = id;
    return out;
}

/* 3-arg variant for first-class / generic call paths (kind unknown). */
void *march_record_put3(void *rec, void *key, void *value) {
    return march_record_put(rec, key, value, (int64_t)'g');
}

/* record_from_list(list, kind) -> record.  [list] is List((String, value))
 * with pair snd in natural repr of [kind] ('g' when unknown).  First
 * occurrence of a duplicate key wins (matches interpreter assoc lookup). */
void *march_record_from_list_k(void *list, int64_t kind) {
    char k = (char)kind;
    /* Collect pairs. */
    int32_t n = 0;
    for (void *p = list; p && ((march_hdr *)p)->tag == 1;
         p = *(void **)((char *)p + 24)) n++;
    void   **keys = calloc(n > 0 ? n : 1, sizeof(void *));
    int64_t *vals = calloc(n > 0 ? n : 1, sizeof(int64_t));
    int32_t cnt = 0;
    for (void *p = list; p && ((march_hdr *)p)->tag == 1;
         p = *(void **)((char *)p + 24)) {
        void *pair = *(void **)((char *)p + 16);
        keys[cnt] = *(void **)((char *)pair + 16);
        vals[cnt] = *(int64_t *)((char *)pair + 24);
        cnt++;
    }
    /* Drop duplicate keys (keep first occurrence). */
    int32_t m = 0;
    for (int32_t i = 0; i < cnt; i++) {
        march_string *ki = (march_string *)keys[i];
        int dup = 0;
        for (int32_t j = 0; j < m; j++) {
            march_string *kj = (march_string *)keys[j];
            if (ki->len == kj->len &&
                memcmp(ki->data, kj->data, (size_t)ki->len) == 0) { dup = 1; break; }
        }
        if (!dup) { keys[m] = keys[i]; vals[m] = vals[i]; m++; }
    }
    /* Sort by key name (insertion sort — n is small). */
    for (int32_t i = 1; i < m; i++) {
        void *kp = keys[i]; int64_t vp = vals[i];
        march_string *ki = (march_string *)kp;
        int32_t j = i - 1;
        while (j >= 0) {
            march_string *kj = (march_string *)keys[j];
            size_t minlen = (size_t)(ki->len < kj->len ? ki->len : kj->len);
            int cmp = memcmp(ki->data, kj->data, minlen);
            if (cmp == 0) cmp = (ki->len < kj->len) ? -1 : (ki->len > kj->len ? 1 : 0);
            if (cmp >= 0) break;
            keys[j + 1] = keys[j]; vals[j + 1] = vals[j]; j--;
        }
        keys[j + 1] = kp; vals[j + 1] = vp;
    }
    /* Normalize values: pair snd arrives in UNIFORM repr (compiled tuple
     * slots tag scalars), so per-field kinds may differ from the static
     * hint — e.g. a tagged int untags to a natural 'i' slot, while a heap
     * pointer under an 'i' hint (lying static type) downgrades to 'g'. */
    char *fkinds = malloc((size_t)(m > 0 ? m : 1));
    for (int32_t i = 0; i < m; i++) {
        char fk = k;
        if (fk == 'f')      { /* a Float in a tuple slot is a box */
            void *box = (void *)(intptr_t)vals[i];
            memcpy(&vals[i], (char *)box + 16, sizeof vals[i]);
        }
        else if (fk == 'p') { march_incrc((void *)(intptr_t)vals[i]); }
        else                { vals[i] = rec_field_norm_uniform(vals[i], &fk); }
        fkinds[i] = fk;
    }
    /* Build descriptor + record. */
    size_t cap = 16;
    for (int32_t i = 0; i < m; i++) cap += (size_t)((march_string *)keys[i])->len + 4;
    char *desc = malloc(cap);
    size_t w = 0;
    for (int32_t i = 0; i < m; i++) {
        march_string *ks = (march_string *)keys[i];
        w += (size_t)snprintf(desc + w, cap - w, "%.*s:%c;", (int)ks->len, ks->data, fkinds[i]);
    }
    desc[w] = '\0';
    int32_t id = rec_intern_runtime(desc);
    void *out = march_alloc(16 + (size_t)m * 8);
    for (int32_t i = 0; i < m; i++)
        rec_field_set(out, i, vals[i]);
    ((march_hdr *)out)->pad = id;
    free(keys); free(vals); free(fkinds);
    return out;
}

void *march_record_from_list(void *list) {
    return march_record_from_list_k(list, (int64_t)'g');
}

/* The index of a field that must exist, for the dynamic reads below. */
static int32_t rec_field_or_panic(march_record_shape *s, const char *name, int64_t len) {
    int32_t i = rec_find_field(s, name, len);
    if (i < 0) {
        char buf[160];
        snprintf(buf, sizeof buf, "record field access: no field \"%.*s\" in record",
                 (int)(len < 100 ? len : 100), name);
        rec_panic(buf);
    }
    return i;
}

/* Dynamic field read for statically-unknown record types.  Returns the value
 * in UNIFORM representation ('i' fields low-bit tagged, an 'f' field a Float
 * box, heap pointers verbatim): consumers view the ptr result through their
 * static type, untagging scalar views conditionally (ashr iff odd).  No incrc
 * here — Perceus inserts any needed IncRC on the projection result itself,
 * exactly like a static EField load.  The box of an 'f' field is therefore
 * never released; a read the compiler knows to be a Float goes through
 * march_record_field_dyn_float, which makes none.  Shape 0 falls back to the
 * legacy behavior (raw slot-0 read) so non-record cells reaching this path
 * behave as before. */
void *march_record_field_dyn(void *rec, const char *name, int64_t len) {
    march_record_shape *s = rec_shape_of(rec);
    if (!s) return *(void **)((char *)rec + 16);
    int32_t i = rec_field_or_panic(s, name, len);
    int64_t raw = rec_field_raw(rec, i);
    if (s->kinds[i] == 'i') return MR_INT_SLOT(raw);
    if (s->kinds[i] == 'f') return rec_box_erased_float(raw);
    return (void *)(intptr_t)raw;
}

/* The same read where the result is a Float. */
double march_record_field_dyn_float(void *rec, const char *name, int64_t len) {
    march_record_shape *s = rec_shape_of(rec);
    if (!s) return march_unbox_float(*(void **)((char *)rec + 16));
    int32_t i = rec_field_or_panic(s, name, len);
    int64_t raw = rec_field_raw(rec, i);
    if (s->kinds[i] != 'f') return march_unbox_float((void *)(intptr_t)raw);
    double d;
    memcpy(&d, &raw, sizeof d);
    return d;
}

/* Record update (`{ r with f: v, ... }`) for statically-unknown record types
 * (the EUpdate counterpart of march_record_field_dyn above): one allocation,
 * the base cell's fields copied, the named fields overwritten.  Varargs are
 * [n] quadruples of (const char *name, int64_t name_len, void *value, int64_t
 * kind); values arrive in UNIFORM representation (scalars low-bit tagged)
 * with the call site's static kind char, exactly like march_record_put,
 * except that they are consumed (record_put borrows its value).
 * PANICS if any update name is
 * missing from the base shape (mirroring march_record_field_dyn): unlike a
 * statically-known update, the typechecker cannot validate names against a
 * type-erased base, and silently extending the record (march_record_put's
 * new-key behavior) would fabricate fields the program never declared.
 * Update semantics on duplicate names: the LAST occurrence wins (matches the
 * interpreter's assoc-override order). */
void *march_record_update_dyn(void *rec, int64_t n, ...) {
    march_record_shape *s = rec_shape_or_panic(rec, "record update");
    const char **names = calloc(n > 0 ? (size_t)n : 1, sizeof(char *));
    int64_t *lens  = calloc(n > 0 ? (size_t)n : 1, sizeof(int64_t));
    void   **vals  = calloc(n > 0 ? (size_t)n : 1, sizeof(void *));
    char    *kins  = calloc(n > 0 ? (size_t)n : 1, 1);
    int32_t *idx   = calloc(n > 0 ? (size_t)n : 1, sizeof(int32_t));
    va_list ap;
    va_start(ap, n);
    for (int64_t j = 0; j < n; j++) {
        names[j] = va_arg(ap, const char *);
        lens[j]  = va_arg(ap, int64_t);
        vals[j]  = va_arg(ap, void *);
        kins[j]  = (char)va_arg(ap, int64_t);
    }
    va_end(ap);
    /* Resolve every name FIRST — fail loudly before touching refcounts. */
    for (int64_t j = 0; j < n; j++) {
        idx[j] = rec_find_field(s, names[j], lens[j]);
        if (idx[j] < 0) {
            char buf[160];
            snprintf(buf, sizeof buf, "record update: no field \"%.*s\" in record",
                     (int)(lens[j] < 100 ? lens[j] : 100), names[j]);
            rec_panic(buf);
        }
    }
    /* Normalize the winning update per field (walk in reverse so the LAST
     * duplicate wins and only the winner takes its +1 reference). */
    char    *is_upd    = calloc((size_t)s->nfields > 0 ? (size_t)s->nfields : 1, 1);
    int64_t *upd_bits  = calloc((size_t)s->nfields > 0 ? (size_t)s->nfields : 1,
                                sizeof(int64_t));
    char    *new_kinds = malloc((size_t)s->nfields > 0 ? (size_t)s->nfields : 1);
    memcpy(new_kinds, s->kinds, (size_t)s->nfields);
    for (int64_t j = n - 1; j >= 0; j--) {
        int32_t fi = idx[j];
        if (is_upd[fi]) continue;
        char k = kins[j];
        upd_bits[fi]  = rec_field_norm_in((int64_t)(intptr_t)vals[j], &k);
        new_kinds[fi] = k;
        is_upd[fi]    = 1;
    }
    /* Single allocation: copy untouched fields (+1 ref on heap children,
     * matching march_record_put), write the updated ones. */
    void *out = march_alloc(16 + (size_t)s->nfields * 8);
    for (int32_t i = 0; i < s->nfields; i++) {
        if (is_upd[i]) rec_field_set(out, i, upd_bits[i]);
        else           rec_field_set(out, i, rec_field_copy(rec, i, s->kinds[i]));
    }
    /* Shape: unchanged kinds reuse the base's id; otherwise intern the
     * kind-adjusted descriptor (same policy as march_record_put). */
    if (memcmp(new_kinds, s->kinds, (size_t)s->nfields) == 0) {
        int heap_changed = 0;
        for (int32_t i = 0; i < s->nfields; i++)
            heap_changed |= is_upd[i] && rec_kind_is_heap(new_kinds[i]);
        ((march_hdr *)out)->pad = rec_copy_shape(rec, s, heap_changed);
    } else {
        size_t cap = strlen(s->desc) + 1;
        char *desc = malloc(cap);
        size_t w = 0;
        for (int32_t i = 0; i < s->nfields; i++)
            w += (size_t)snprintf(desc + w, cap - w, "%s:%c;", s->names[i], new_kinds[i]);
        ((march_hdr *)out)->pad = rec_intern_runtime(desc);
    }
    /* The caller hands its reference to each heap value over (Perceus: an
     * update stores its values, like a construction), and rec_field_norm_in
     * took one more for the field, so release the caller's. */
    for (int64_t j = 0; j < n; j++)
        if (rec_kind_is_heap(kins[j])) march_decrc_erased(vals[j]);
    free(names); free(lens); free(vals); free(kins); free(idx);
    free(is_upd); free(upd_bits); free(new_kinds);
    return out;
}

#endif

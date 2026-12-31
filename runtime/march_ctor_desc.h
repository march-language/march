/* Constructor descriptors: rendering a user ADT, record, tuple or payload atom
 * by name, hashing and comparing payload atoms.
 *
 * Included once by each runtime, march_extras.c (native) and
 * march_runtime_wasm.c, after it defines the CD_* macros and cd_perm_alloc
 * (zeroed storage that lives as long as the process) used below.  Not a
 * header to include anywhere else.  Everything here must work without a C
 * library: the WASM runtime has none. */

static size_t cd_strlen(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static const char *cd_strchr(const char *s, char c) {
    for (; *s; s++) if (*s == c) return s;
    return NULL;
}
static int cd_streq(const char *a, const char *b) {
    while (*a && *a == *b) { a++; b++; }
    return *a == *b;
}
static int cd_bytes_eq(const char *a, const char *b, int64_t n) {
    for (int64_t i = 0; i < n; i++) if (a[i] != b[i]) return 0;
    return 1;
}
static int32_t cd_atoi(const char *s) {
    int neg = *s == '-';
    int32_t n = 0;
    for (s += neg; *s >= '0' && *s <= '9'; s++) n = n * 10 + (*s - '0');
    return neg ? -n : n;
}

/* ── Constructor-name metadata (compiled `to_string` on a user ADT) ─────
 *
 * A boxed ADT cell carries a constructor TAG but no name, arity or field
 * types, so the type-erased [march_value_to_string] could only print
 * "#<tag:N>" for anything the runtime does not structurally recognise (see
 * specs/progress/2026-09-08-compiled-to-string-adt-ctor-names.md).  The
 * compiler now emits, per compilation unit, a descriptor string naming every
 * variant/record type it lowered, and calls [march_value_to_string_typed]
 * wherever the STATIC TIR type of a `to_string` argument names one of them.
 *
 * Descriptor grammar (tab-separated, newline-terminated lines):
 *
 *   T \t <local id> \t <V|R|N|X>[*] \t <TypeName>   start a type
 *   C \t <tag> \t <CtorName> \t <f1,f2,...>      a variant constructor
 *   F \t <FieldName> \t <f>                      a record field, slot order
 *
 * V and R are heap cells read by their tag.  N (newtype) and X (non-generic
 * niche) have NO cell: an N value IS its one constructor's payload, and an X
 * value is raw 0 for its nullary constructor and the payload for the other.
 * Their rows' field tokens describe the payload WORD, which the allocator
 * tags for a scalar payload (lib/tir/llvm_emit_alloc.ml), hence I and B.
 *
 * U is a tuple cell: one C row (empty name) whose fields are the elements,
 * read whatever the cell's tag, rendered "(a, b)".  Only ever an instance.
 *
 * A kind followed by '*' is an INSTANCE of a generic type (`Box(Meters)`):
 * its rows are the declaration's with the type arguments substituted, so a
 * type-variable slot carries the argument's token instead of 'p'.  An
 * instance is reached only through its local id, never through a header id.
 *
 * A field token is one character, optionally followed by a decimal id:
 *   i  raw i64 Int          b  raw i64 Bool        u  Unit
 *   I  tagged Int (v<<1|1)  B  tagged Bool
 *   f  raw double bits      s  march_string ptr    p  generic ptr slot
 *   A<id>  value of the type with that LOCAL id (a cell for V/R; the
 *          wrapper's own word for N/X)
 *
 * These MUST agree with [Llvm_ctx.llvm_field_ty] — the slot representation a
 * boxed constructor actually stores — and with lib/tir/llvm_ctor_desc.ml,
 * which writes the string.  A mismatch there is a misread field, not a
 * missing name, so the two are deliberately documented together.
 *
 * Ids are LOCAL to one descriptor.  Several descriptors can be registered in
 * one process (the REPL/JIT registers one per fragment), so
 * [march_ctor_table_ensure] appends a table's types to one global array and
 * returns the BASE index it was placed at; parsing rebases every nested `A`
 * reference by the same amount, and the call site adds the base to its own
 * local id.  That is why the base is cached per descriptor global rather than
 * a bare "already registered" flag.
 *
 * Rendering deliberately mirrors [March_eval.Eval_runtime.value_to_string] —
 * the interpreter's Show-less fallback — not `derive Show`'s output: nested
 * strings are QUOTED, `List` renders in bracket form, records render as
 * `{ k: v, ... }`.  Anything else would swap one parity gap for another. */

typedef struct { char kind; int32_t type_id; } march_ctor_field;
typedef struct {
    int32_t tag;
    char *name;
    int32_t nfields;
    march_ctor_field *fields;
} march_ctor_row;
typedef struct {
    char kind;                /* 'V' variant, 'R' record, 'N' newtype, 'X' niche,
                                 'U' tuple */
    char inst;                /* 1: an instance row (kind written "V*" etc.) */
    char *name;
    int32_t nrows;
    march_ctor_row *rows;
} march_ctor_type;

static march_ctor_type *ctor_types = NULL;
static int32_t ctor_type_count = 0;
static int32_t ctor_type_cap   = 0;

/* ── Header type ids ─────────────────────────────────────────────────────
 *
 * The compiler stamps -(1 + (fnv1a32(type_name) & 0x3FFFFFFF)) into the pad
 * word of every boxed constructor cell (see the march_hdr comment in
 * march_runtime.h).  This is the C half of that contract: the SAME function
 * (Llvm_ctx.type_id_of_name is the OCaml half; test_codegen pins one vector
 * of each and the erased_type_id native golden proves they agree end to
 * end), plus a map from id to the row-table index the descriptor gave that
 * type, filled as descriptors register.
 *
 * A collision -- two DIFFERENT names hashing to one id in the same process
 * -- marks the id AMBIGUOUS (index -1), and every reader then treats it as
 * unknown.  A wrong constructor name is the one outcome this mechanism must
 * never produce; falling back to "#<tag:N>" for one unlucky type is the
 * price.  Two IDENTICAL names (the same descriptor registered twice, which
 * the REPL does per fragment) keep the first index: the tables are
 * equivalent.
 *
 * The map is copy-on-grow behind one atomic pointer so the render path reads
 * it without the table mutex; writers hold ctor_tbl_mu.  Old copies are
 * leaked on purpose (a handful of growths per process, and a reader may
 * still be walking one). */

int32_t march_type_id_of_name(const char *name) {
    uint32_t h = 2166136261u;
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
        h ^= *p;
        h *= 16777619u;
    }
    return -(int32_t)(1u + (h & 0x3FFFFFFFu));
}

typedef struct { int32_t id; int32_t index; } ctor_id_slot;   /* id 0 = empty */
typedef struct { uint32_t cap; uint32_t count; ctor_id_slot slots[]; } ctor_id_map;
static _Atomic(ctor_id_map *) ctor_ids = NULL;

static ctor_id_slot *ctor_id_find(ctor_id_map *m, int32_t id) {
    if (!m) return NULL;
    uint32_t h = (uint32_t)id * 2654435761u;
    for (uint32_t i = 0; i < m->cap; i++) {
        ctor_id_slot *s = &m->slots[(h + i) & (m->cap - 1)];
        if (s->id == 0 || s->id == id) return s;
    }
    return NULL;
}

/* Writer side; caller holds ctor_tbl_mu. */
static void ctor_id_put(int32_t id, int32_t index, const char *name) {
    ctor_id_map *m = atomic_load_explicit(&ctor_ids, memory_order_acquire);
    if (!m || (m->count + 1) * 2 > m->cap) {
        uint32_t cap = m ? m->cap * 2 : 64;
        ctor_id_map *nm = cd_perm_alloc(sizeof(ctor_id_map) + (size_t)cap * sizeof(ctor_id_slot));
        nm->cap = cap;
        if (m) for (uint32_t i = 0; i < m->cap; i++)
            if (m->slots[i].id) { *ctor_id_find(nm, m->slots[i].id) = m->slots[i]; nm->count++; }
        atomic_store_explicit(&ctor_ids, nm, memory_order_release);
        m = nm;
    }
    ctor_id_slot *s = ctor_id_find(m, id);
    if (s->id == 0) { s->id = id; s->index = index; m->count++; return; }
    if (s->index == -1) return;                                   /* already ambiguous */
    if (s->index == index) return;
    if (cd_streq(ctor_types[s->index - 1].name, name)) return; /* same name, equivalent table */
    s->index = -1;                                                 /* genuine collision */
}

/* The 1-based row-table index for a heap cell's header id, or 0 when the
 * cell is unstamped, the id is unregistered, or it is ambiguous. */
static int32_t ctor_type_index_for_hdr(void *v) {
    if (!v || !IS_HEAP_PTR(v)) return 0;
    int32_t id = march_hdr_type_id(v);
    if (id == 0) return 0;
    ctor_id_slot *s = ctor_id_find(atomic_load_explicit(&ctor_ids, memory_order_acquire), id);
    return (s && s->id == id && s->index > 0) ? s->index : 0;
}

/* Set while ctor_render falls back to the generic renderer for a cell whose
 * header id resolved but whose tag/kind did not match its rows: without it
 * the generic renderer's hook would hand the same cell straight back. */
CD_LOCAL int ctor_dyn_suppress = 0;
static void *ctor_render_dyn(void *v, int repr);

/* Copy [n] bytes of [p] into a fresh NUL-terminated buffer. */
static char *ctor_strndup(const char *p, size_t n) {
    char *s = cd_perm_alloc(n + 1);
    memcpy(s, p, n);
    s[n] = '\0';
    return s;
}

/* Parse a comma-separated field-token list into [row]. */
static void ctor_parse_fields(march_ctor_row *row, const char *p, const char *end,
                              int32_t base) {
    int32_t n = 0;
    if (end > p) { n = 1; for (const char *q = p; q < end; q++) if (*q == ',') n++; }
    row->nfields = n;
    row->fields = n > 0 ? cd_perm_alloc((size_t)n * sizeof(march_ctor_field)) : NULL;
    for (int32_t i = 0; i < n; i++) {
        const char *comma = p;
        while (comma < end && *comma != ',') comma++;
        row->fields[i].kind = *p;
        row->fields[i].type_id = 0;
        if (*p == 'A') {
            int32_t local = cd_atoi(p + 1);
            row->fields[i].type_id = local > 0 ? base + local : 0;
        }
        p = comma + 1;
    }
}

/* Register one descriptor.  Returns the base index its first type landed at;
 * [cache] memoizes base+1 so a hot call site pays one load and one branch.
 * Idempotent per cache cell, not per descriptor CONTENT: two identical
 * descriptors from two compilation units get two (equivalent) tables, which
 * costs a little memory and no correctness. */
int32_t march_ctor_table_ensure(const char *desc, int32_t *cache) {
    int32_t cached = *cache;
    if (cached != 0) return cached - 1;
    CD_LOCK();
    if (*cache != 0) { CD_UNLOCK(); return *cache - 1; }
    int32_t base = ctor_type_count;
    /* Pass 1: count types so the array can be grown once. */
    int32_t ntypes = 0;
    for (const char *p = desc; *p; p++)
        if (*p == 'T' && (p == desc || p[-1] == '\n')) ntypes++;
    if (ctor_type_count + ntypes > ctor_type_cap) {
        int32_t want = ctor_type_cap ? ctor_type_cap : 32;
        while (want < ctor_type_count + ntypes) want *= 2;
        /* The old array is leaked, not freed: renders and march_atom_eq read
         * it without the mutex, possibly on another scheduler thread. */
        march_ctor_type *grown = cd_perm_alloc((size_t)want * sizeof(*ctor_types));
        if (base > 0) memcpy(grown, ctor_types, (size_t)base * sizeof(*ctor_types));
        ctor_types = grown;
        ctor_type_cap = want;
    }
    memset(ctor_types + base, 0, (size_t)ntypes * sizeof(*ctor_types));
    ctor_type_count += ntypes;
    /* Pass 2: fill.  Rows are counted per type by a lookahead over its own
     * C/F lines, so one allocation per type rather than a realloc per row. */
    march_ctor_type *cur = NULL;
    int32_t row_i = 0;
    const char *p = desc;
    while (*p) {
        const char *eol = cd_strchr(p, '\n');
        if (!eol) break;
        if (*p == 'T') {
            const char *f1 = cd_strchr(p, '\t') + 1;         /* local id */
            int32_t local = cd_atoi(f1);
            const char *f2 = cd_strchr(f1, '\t') + 1;        /* kind */
            const char *f3 = cd_strchr(f2, '\t') + 1;        /* name */
            /* The producer numbers types 1..ntypes and the ntypes above is
             * counted from this same string, so this can only fail if the
             * emitter and this parser disagree — a compiler bug.  Bound it
             * anyway: it is the one place a bad number would index the array,
             * and a skipped line degrades to "#<tag:N>" while a wild write
             * corrupts the heap. */
            if (local < 1 || local > ntypes) { cur = NULL; p = eol + 1; continue; }
            cur = &ctor_types[base + local - 1];
            cur->kind = *f2;
            cur->inst = f2[1] == '*';
            cur->name = ctor_strndup(f3, (size_t)(eol - f3));
            /* Only a cell can carry a header id; registering a cell-less
             * N/X type would let a stamped cell of a same-named type from
             * another unit resolve to rows that do not read cells.  An
             * instance row is never registered: the header id names the
             * declaration, and an instance's substituted tokens would misread
             * a cell of any other instance. */
            if ((cur->kind == 'V' || cur->kind == 'R') && !cur->inst)
                ctor_id_put(march_type_id_of_name(cur->name), base + local, cur->name);
            int32_t nrows = 0;
            for (const char *q = eol + 1; *q && *q != 'T'; ) {
                const char *e2 = cd_strchr(q, '\n');
                if (!e2) break;
                nrows++;
                q = e2 + 1;
            }
            cur->nrows = nrows;
            cur->rows = nrows > 0 ? cd_perm_alloc((size_t)nrows * sizeof(march_ctor_row)) : NULL;
            row_i = 0;
        } else if (cur && row_i < cur->nrows && (*p == 'C' || *p == 'F')) {
            march_ctor_row *row = &cur->rows[row_i++];
            const char *f1 = cd_strchr(p, '\t') + 1;
            if (*p == 'C') {
                row->tag = cd_atoi(f1);
                const char *f2 = cd_strchr(f1, '\t') + 1;     /* ctor name */
                const char *f3 = cd_strchr(f2, '\t');         /* field list */
                row->name = ctor_strndup(f2, (size_t)(f3 - f2));
                ctor_parse_fields(row, f3 + 1, eol, base);
            } else {
                row->tag = row_i - 1;
                const char *f2 = cd_strchr(f1, '\t');         /* field kind */
                row->name = ctor_strndup(f1, (size_t)(f2 - f1));
                ctor_parse_fields(row, f2 + 1, eol, base);
            }
        }
        p = eol + 1;
    }
    *cache = base + 1;
    /* From here on the generic renderer can resolve header ids. */
    CD_INSTALL_RENDER_HOOK(ctor_render_dyn);
    CD_UNLOCK();
    return base;
}

/* ── Rendering ──────────────────────────────────────────────────────── */

/* The bits of one 8-byte slot, read by its token: a raw Int, Bool or double
 * fills the slot; anything else is a pointer-sized word, which on wasm32 is
 * the slot's low half (the other half is not written). */
static int64_t cd_load_slot(const void *slot, char kind) {
    if (kind == 'i' || kind == 'b' || kind == 'f') return *(const int64_t *)slot;
    return (int64_t)(uintptr_t)*(void *const *)slot;
}
static int64_t ctor_slot(const void *v, int32_t i, char kind) {
    return cd_load_slot((const char *)v + 16 + (size_t)i * 8, kind);
}

/* A plain growable byte buffer.  Rendering builds ONE march_string at the
 * end instead of folding march_string_concat over every piece: the concat
 * route allocates and refcounts a cell per separator (march_simd_to_string
 * does that, but it renders at most 16 lanes and never recurses), and a
 * deeply nested ADT would pay it quadratically. */
typedef struct { char *p; size_t len, cap; } ctor_buf;

static void cb_need(ctor_buf *b, size_t extra) {
    if (b->len + extra + 1 <= b->cap) return;
    size_t want = b->cap ? b->cap : 64;
    while (want < b->len + extra + 1) want *= 2;
    b->p = CD_REALLOC(b->p, b->len, want);
    b->cap = want;
}
static void cb_puts(ctor_buf *b, const char *s, size_t n) {
    cb_need(b, n); memcpy(b->p + b->len, s, n); b->len += n; b->p[b->len] = '\0';
}
static void cb_putz(ctor_buf *b, const char *s) { cb_puts(b, s, cd_strlen(s)); }
static void cb_putc(ctor_buf *b, char c) { cb_puts(b, &c, 1); }
static void cb_put_i64(ctor_buf *b, int64_t n) {
    char tmp[20];
    int k = 0;
    uint64_t v = n < 0 ? 0 - (uint64_t)n : (uint64_t)n;
    do { tmp[k++] = (char)('0' + v % 10); v /= 10; } while (v);
    if (n < 0) cb_putc(b, '-');
    while (k > 0) cb_putc(b, tmp[--k]);
}

/* Append a March string VALUE (heap cell or inline SSO) to [b], then release
 * it if [owned].  Used for every piece produced by an existing runtime
 * formatter (march_int_to_string, march_float_to_string,
 * march_value_to_string), which all return +1. */
static void cb_put_march_string(ctor_buf *b, void *s, int owned) {
    if (!s) return;
    char scratch[24];
    const char *d = march_str_data(s, scratch);
    int64_t n = march_str_len(s);
    if (d && n > 0) cb_puts(b, d, (size_t)n);
    if (owned) march_decrc(s);
}

/* A nested String in repr form, quoted and escaped exactly as the
 * interpreter's value_to_string does it (March_errors.Test_report.quote,
 * which tr_quote in march_runtime.c and march_show_str in march_runtime.mjs
 * also match): \", \\, \n, \t, \r, and \xNN (two lowercase hex digits)
 * for any other byte below 0x20 and for 0x7f.  Bytes >= 0x80 are copied.
 * Used only when the render is in repr convention (see [ctor_render]'s
 * [repr] argument). */
static void cb_put_escaped(ctor_buf *b, const char *d, int64_t n) {
    cb_putc(b, '"');
    for (int64_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)d[i];
        switch (c) {
            case '"':  cb_putz(b, "\\\""); break;
            case '\\': cb_putz(b, "\\\\"); break;
            case '\n': cb_putz(b, "\\n");  break;
            case '\t': cb_putz(b, "\\t");  break;
            case '\r': cb_putz(b, "\\r");  break;
            default:
                if (c < 32 || c == 127) {
                    static const char hex[] = "0123456789abcdef";
                    cb_putz(b, "\\x");
                    cb_putc(b, hex[c >> 4]);
                    cb_putc(b, hex[c & 15]);
                } else cb_putc(b, (char)c);
        }
    }
    cb_putc(b, '"');
}

/* Depth cap: the table cannot describe a cyclic type, but a corrupted or
 * mis-typed slot could still walk one, and printing is never worth a stack
 * overflow. */
#define CTOR_MAX_DEPTH 24

/* A record whose static type is unknown (record_from_list, record_put) is
 * described by the shape in its header (march_records.h, which defines these;
 * the browser runtime includes it after this file). */
typedef struct march_record_shape march_record_shape;
static const march_record_shape *rec_view_shape(const void *cell);
static int32_t rec_view_nfields(const march_record_shape *s);
static const char *rec_view_name(const march_record_shape *s, int32_t i);
static char rec_view_kind(const march_record_shape *s, int32_t i);

static void ctor_render(ctor_buf *b, void *v, int32_t type_id, int depth, int repr);
static void atom_render(ctor_buf *b, int64_t a, int depth);

/* A nested String under the current convention: QUOTED and escaped in repr
 * form (the interpreter's value_to_string), verbatim in show form (the
 * element's own `show`, which for a String is the identity). */
static void cb_put_nested_str(ctor_buf *b, const char *d, int64_t n, int repr) {
    if (repr) cb_put_escaped(b, d, n);
    else if (n > 0) cb_puts(b, d, (size_t)n);
}

/* Render one field slot.  [raw] is the 8 bytes at the slot; which of its
 * interpretations is correct is decided ENTIRELY by [f.kind], because that is
 * the only thing that knows what the compiler stored there.  [repr] is the
 * nested-string convention in force for this slot (see [ctor_render]). */
static void ctor_render_field(ctor_buf *b, int64_t raw, march_ctor_field f, int depth,
                              int repr) {
    switch (f.kind) {
        case 'i': cb_put_i64(b, raw); break;
        case 'b': cb_putz(b, raw ? "true" : "false"); break;
        case 'I': cb_put_i64(b, CD_SLOT_INT(raw)); break;
        case 'B': cb_putz(b, CD_SLOT_INT(raw) ? "true" : "false"); break;
        case 'u': cb_putz(b, "()"); break;
        case 'f': {
            double d;
            memcpy(&d, &raw, 8);
            cb_put_march_string(b, march_float_to_string(d), 1);
            break;
        }
        case 's': {
            void *s = (void *)(uintptr_t)raw;
            char scratch[24];
            const char *d = s ? march_str_data(s, scratch) : NULL;
            if (!d) { if (repr) cb_putz(b, "\"\""); break; }
            cb_put_nested_str(b, d, march_str_len(s), repr);
            break;
        }
        case 'A': ctor_render(b, (void *)(uintptr_t)raw, f.type_id, depth + 1, repr); break;
        /* An Atom field: a nullary atom's odd hash or a payload-atom cell,
         * named through the registered atom tables. */
        case 'a': atom_render(b, raw, depth + 1); break;
        default: {
            /* Generic slot: the field's declared type was a type VARIABLE
             * (`Ok(a)`, `Cons(a, List(a))`), so the descriptor cannot say what
             * is in it and the value must classify itself.  A String is
             * classified HERE, under [repr]: march_value_to_string returns a
             * top-level string verbatim in both conventions, so delegating
             * blindly would print `Ok(<script>)` where the interpreter's repr
             * form (a `~H` hole) prints `Ok("<script>")`. */
            void *fv = (void *)(uintptr_t)raw;
            /* A boxed ADT in a generic slot names itself through its header
               id (a `List(Shape)` element, an `Ok(a)` payload): render it by
               name rather than as "#<tag:N>". */
            int32_t dyn = ctor_type_index_for_hdr(fv);
            if (dyn > 0) { ctor_render(b, fv, dyn, depth + 1, repr); break; }
            int is_str = fv && CD_IS_STRING(fv);
            if (is_str) {
                char scratch[24];
                const char *d = march_str_data(fv, scratch);
                if (d) { cb_put_nested_str(b, d, march_str_len(fv), repr); break; }
            }
            /* Carry the convention across the generic renderer: its hook
             * renders a stamped cell back through ctor_render. */
            cb_put_march_string(b, CD_GENERIC_TO_STRING(fv, repr), 1);
            break;
        }
    }
}

/* The descriptor row of a payload-atom cell whose slots are [f], or NULL when
 * no field is MARCH_ATOM_FIELD_DESC.  Its table index is the slot after the
 * payload (march_runtime.h, MARCH_ATOM_TAG). */
static const march_ctor_row *atom_cell_desc_row(const int64_t *f) {
    int64_t n = f[1] & 0xFF;
    for (int64_t i = 0; i < n && i < 14; i++) {
        if (march_atom_field_kind(f[1], i) != MARCH_ATOM_FIELD_DESC) continue;
        int64_t idx = f[2 + n];
        if (idx > 0 && idx <= ctor_type_count && ctor_types[idx - 1].nrows == 1
            && ctor_types[idx - 1].rows[0].nfields == n)
            return &ctor_types[idx - 1].rows[0];
        break;
    }
    return NULL;
}

/* The field token payload field [i] is read by; kind 0 is the generic slot. */
static march_ctor_field atom_cell_field(const int64_t *f, int64_t i,
                                        const march_ctor_row *desc) {
    march_ctor_field fld = { 0, 0 };
    switch (march_atom_field_kind(f[1], i)) {
        case MARCH_ATOM_FIELD_INT:  fld.kind = 'I'; break;
        case MARCH_ATOM_FIELD_BOOL: fld.kind = 'B'; break;
        case MARCH_ATOM_FIELD_ATOM: fld.kind = 'a'; break;   /* stored raw */
        case MARCH_ATOM_FIELD_UNIT: fld.kind = 'u'; break;
        case MARCH_ATOM_FIELD_STR:  fld.kind = 's'; break;
        case MARCH_ATOM_FIELD_DESC: if (desc) fld = desc->fields[i]; break;
        default: break;
    }
    return fld;
}

/* Render an Atom value the way the interpreter prints it: ":name" for a
 * nullary atom, "name(p1, p2)" (no colon, payload in repr form) for a payload
 * atom.  Names come from the registered per-module tables
 * (march_atom_name_registered); a payload field's kind is the one the compiler
 * recorded in the cell's metadata slot (march_runtime.h, MARCH_ATOM_TAG). */
static void atom_render(ctor_buf *b, int64_t a, int depth) {
    if (depth >= CTOR_MAX_DEPTH) { cb_putz(b, "..."); return; }
    if (!march_atom_is_cell(a)) {
        void *nm = CD_ATOM_NAME(a);
        if (nm) cb_put_march_string(b, nm, 1);
        else cb_putz(b, ":<atom>");
        return;
    }
    int64_t *f = march_atom_cell_slots(a);
    void *nm = CD_ATOM_NAME(f[0]);
    if (nm) {
        char scratch[24];
        const char *d = march_str_data(nm, scratch);
        int64_t n = march_str_len(nm);
        if (d && n > 1 && d[0] == ':') cb_puts(b, d + 1, (size_t)(n - 1));
        else if (d && n > 0) cb_puts(b, d, (size_t)n);
        march_decrc(nm);
    } else {
        cb_putz(b, "<atom>");
    }
    cb_putc(b, '(');
    int64_t n = f[1] & 0xFF;
    const march_ctor_row *desc = atom_cell_desc_row(f);
    for (int64_t i = 0; i < n; i++) {
        if (i > 0) cb_putz(b, ", ");
        march_ctor_field fld = atom_cell_field(f, i, desc);
        int64_t raw = cd_load_slot(&f[2 + i], fld.kind);
        if (fld.kind == 'a') atom_render(b, raw, depth + 1);
        else ctor_render_field(b, raw, fld, depth + 1, 1);
    }
    cb_putc(b, ')');
}

/* `hash` of an Atom (Hash$Atom.hash, lib/tir/lower.ml), with no allocation
 * the caller can see.  A nullary atom is its interned value, the FNV-1a 64 of
 * its bare name with bit 0 forced on and bit 63 := bit 62
 * (Llvm_ctx.atom_hash), run through march_hash_int; the interpreter
 * (hash_value, lib/eval/eval_builtins.ml) and march_runtime.mjs compute the
 * same from the name.  A payload atom (an even cell) hashes its rendering
 * with the string hash, the rendering freed here.  The hash skips the '-' of
 * a float zero ("-0." with no digit after it): 0.0 == -0.0, so `:x(0.0)` and
 * `:x(-0.0)` are equal atoms whose renderings differ. */
int64_t march_hash_atom(void *a) {
    int64_t v = (int64_t)(uintptr_t)a;
    if (!march_atom_is_cell(v)) return march_hash_int(CD_NULLARY_ATOM_HASH(v));
    ctor_buf b = { NULL, 0, 0 };
    atom_render(&b, v, 0);
    uint64_t h = UINT64_C(14695981039346656037);
    for (size_t i = 0; i < b.len; i++) {
        if (b.p[i] == '-' && i + 2 < b.len && b.p[i + 1] == '0' && b.p[i + 2] == '.'
            && !(i + 3 < b.len && b.p[i + 3] >= '0' && b.p[i + 3] <= '9'))
            continue;
        h ^= (uint8_t)b.p[i];
        h *= UINT64_C(1099511628211);
    }
    CD_FREE(b.p);
    return (int64_t)(h & UINT64_C(0x3FFFFFFFFFFFFFFF));
}

void *march_atom_value_to_string(void *a) {
    ctor_buf b = { NULL, 0, 0 };
    atom_render(&b, (int64_t)(uintptr_t)a, 0);
    void *s = march_string_lit(b.p ? b.p : "", (int64_t)b.len);
    CD_FREE(b.p);
    return s;
}

/* march_atom_value_to_string for the REPL JIT's value printer (pp_atom,
 * lib/jit/repl_jit.ml), which dlsym's it: a C string, so the caller never
 * decodes a March String.  Writes at most [cap] - 1 bytes and a NUL into
 * [buf] and returns the full length, so a short buffer is retried. */
int64_t march_atom_value_cstr(void *a, char *buf, int64_t cap) {
    ctor_buf b = { NULL, 0, 0 };
    atom_render(&b, (int64_t)(uintptr_t)a, 0);
    if (buf && cap > 0) {
        size_t n = b.len < (size_t)cap ? b.len : (size_t)cap - 1;
        if (n > 0) memcpy(buf, b.p, n);
        buf[n] = '\0';
    }
    CD_FREE(b.p);
    return (int64_t)b.len;
}


static march_ctor_row *ctor_row_for_tag(march_ctor_type *t, int32_t tag) {
    for (int32_t i = 0; i < t->nrows; i++)
        if (t->rows[i].tag == tag) return &t->rows[i];
    return NULL;
}

/* `List` renders in bracket form ("[1, 2, 3]"), like the interpreter's
 * is_list_value branch, rather than as the Cons spine it actually is.  Keyed
 * on the DECLARED type name plus Nil/Cons ctor names, so a user type that
 * merely happens to have a two-field constructor is unaffected. */
static int ctor_type_is_list(march_ctor_type *t) {
    return t->kind == 'V' && cd_streq(t->name, "List");
}

/* Generic-renderer fallback for a cell the table could not walk.  [nohook]
 * is set when the cell's own header id resolved to [type_id] and still did
 * not match: the generic renderer would consult the hook, which would hand
 * the same cell back here.  [repr] is passed through so the generic
 * renderer's hook keeps this render's convention. */
static void ctor_put_generic(ctor_buf *b, void *v, int nohook, int repr) {
    if (nohook) ctor_dyn_suppress++;
    cb_put_march_string(b, CD_GENERIC_TO_STRING(v, repr), 1);
    if (nohook) ctor_dyn_suppress--;
}

/* [repr] is the nested-string convention (march_runtime.h,
 * march_value_to_string_mode).  Both conventions quote every nested string:
 * [ctor_render] switches to 1 beneath any container, so 0 only survives for
 * the top-level value. */
/* An N (newtype) or X (niche) value: no cell, so the constructor is decided
 * by the type (N) or by whether the word is raw 0 (X), never by a header.
 * Always repr form: neither has an element-showing Show impl, so the
 * interpreter renders it with value_to_string, which quotes nested strings. */
static void ctor_render_wrapper(ctor_buf *b, void *v, march_ctor_type *t, int depth) {
    int64_t raw = (int64_t)(uintptr_t)v;
    march_ctor_row *row = NULL;
    for (int32_t i = 0; i < t->nrows && !row; i++) {
        march_ctor_row *r = &t->rows[i];
        if (t->kind == 'N' ? r->nfields == 1 : (r->nfields == 0) == (raw == 0))
            row = r;
    }
    if (!row && t->kind == 'X') {
        /* The type's argument is unknown, so its rows name only the null
         * constructor (Llvm_ctor_desc.nullary_niche_id): any other word is a
         * generic slot. */
        ctor_render_field(b, raw, (march_ctor_field){ 'p', 0 }, depth, 1);
        return;
    }
    if (!row) { ctor_put_generic(b, v, 1, 1); return; }
    cb_putz(b, row->name);
    if (row->nfields == 0) return;
    cb_putc(b, '(');
    ctor_render_field(b, raw, row->fields[0], depth + 1, 1);
    cb_putc(b, ')');
}

static int ctor_type_is_wrapper(int32_t type_id) {
    if (type_id <= 0 || type_id > ctor_type_count) return 0;
    char k = ctor_types[type_id - 1].kind;
    return k == 'N' || k == 'X';
}

static void ctor_render(ctor_buf *b, void *v, int32_t type_id, int depth, int repr) {
    if (depth >= CTOR_MAX_DEPTH) { cb_putz(b, "..."); return; }
    /* Before any header read: a wrapper's word is a payload (or 0). */
    if (ctor_type_is_wrapper(type_id)) {
        ctor_render_wrapper(b, v, &ctor_types[type_id - 1], depth);
        return;
    }
    if (type_id <= 0 || type_id > ctor_type_count || !IS_HEAP_PTR(v)) {
        ctor_put_generic(b, v, 0, repr);
        return;
    }
    /* The header id is ground truth for what was ALLOCATED; the static id is
     * what the emitter believed.  Where both exist and disagree (an erased
     * flow the static type did not see) trust the cell. */
    {
        int32_t hdr = ctor_type_index_for_hdr(v);
        /* ...except that an INSTANCE row of the cell's own type is the more
         * precise answer: the header names only the declaration. */
        if (hdr > 0 && hdr != type_id
            && !(ctor_types[type_id - 1].inst && ctor_types[type_id - 1].name
                 && cd_streq(ctor_types[type_id - 1].name, ctor_types[hdr - 1].name)))
            type_id = hdr;
    }
    march_ctor_type *t = &ctor_types[type_id - 1];
    if (!t->name) { ctor_put_generic(b, v, 1, repr); return; }
    int32_t tag = ((march_hdr *)v)->tag;
    /* A reserved sentinel tag means the slot does not actually hold a value of
     * the static type (an erased flow, a string in a TVar slot).  The generic
     * renderer classifies those correctly; the table would misread them. */
    if (tag < 0) { ctor_put_generic(b, v, 0, repr); return; }
    /* Everything beneath a container is in repr form: a String is quoted
       inside a List / Option / Result as it is inside a record or a user
       constructor.  Only a top-level String (never reaching here) is bare. */
    repr = 1;
    if (t->kind == 'R') {
        cb_putz(b, "{ ");
        for (int32_t i = 0; i < t->nrows; i++) {
            if (i) cb_putz(b, ", ");
            cb_putz(b, t->rows[i].name);
            cb_putz(b, ": ");
            march_ctor_field fld = t->rows[i].nfields > 0 ? t->rows[i].fields[0]
                                                          : (march_ctor_field){ 'p', 0 };
            ctor_render_field(b, ctor_slot(v, i, fld.kind), fld, depth, repr);
        }
        cb_putz(b, " }");
        return;
    }
    if (t->kind == 'U') {
        if (t->nrows < 1) { ctor_put_generic(b, v, 1, repr); return; }
        march_ctor_row *r = &t->rows[0];
        cb_putc(b, '(');
        for (int32_t i = 0; i < r->nfields; i++) {
            if (i) cb_putz(b, ", ");
            ctor_render_field(b, ctor_slot(v, i, r->fields[i].kind), r->fields[i], depth + 1, repr);
        }
        cb_putc(b, ')');
        return;
    }
    march_ctor_row *row = ctor_row_for_tag(t, tag);
    if (!row) { ctor_put_generic(b, v, 1, repr); return; }
    if (ctor_type_is_list(t)) {
        if (cd_streq(row->name, "Nil")) { cb_putz(b, "[]"); return; }
        if (cd_streq(row->name, "Cons") && row->nfields == 2) {
            cb_putc(b, '[');
            void *cur = v;
            march_ctor_row *r = row;
            int first = 1, guard = 0;
            while (r && cd_streq(r->name, "Cons") && r->nfields == 2
                   && guard++ < 1000000) {
                if (!first) cb_putz(b, ", ");
                first = 0;
                ctor_render_field(b, ctor_slot(cur, 0, r->fields[0].kind), r->fields[0], depth + 1, repr);
                void *next = (void *)(uintptr_t)ctor_slot(cur, 1, 'p');
                if (!IS_HEAP_PTR(next)) { cur = NULL; break; }
                cur = next;
                r = ctor_row_for_tag(t, ((march_hdr *)cur)->tag);
            }
            cb_putc(b, ']');
            return;
        }
    }
    cb_putz(b, row->name);
    if (row->nfields == 0) return;
    cb_putc(b, '(');
    for (int32_t i = 0; i < row->nfields; i++) {
        if (i) cb_putz(b, ", ");
        ctor_render_field(b, ctor_slot(v, i, row->fields[i].kind), row->fields[i], depth + 1, repr);
    }
    cb_putc(b, ')');
}

/* ── Payload-atom equality ──────────────────────────────────────────────
 *
 * `==` on two payload atoms.  Both are typed only as Atom, so the compiler
 * cannot pick a comparison: each payload field is read through its own cell's
 * descriptor, exactly as atom_render reads it, and the two readings are
 * compared by structure.  The two cells may describe a field differently
 * (`:n(None)` built where the element type was unknown, or a field of another
 * type altogether), so a field is first turned into an [eq_view], what the
 * slot holds rather than how it is stored.
 *
 * Agrees with march_hash_atom: two values this calls equal render the same,
 * but for the sign of a float zero, which that hash skips. */
typedef enum {
    EV_INT, EV_BOOL, EV_UNIT, EV_FLOAT, EV_STR, EV_ATOM,
    EV_IMM,       /* a tagged immediate in an erased slot: Int, Bool or Atom */
    EV_NODE,      /* a constructor, record or tuple the table describes */
    EV_OPAQUE     /* anything else: null, a closure, a SIMD box, ... */
} eq_view_class;

typedef struct {
    eq_view_class cls;
    int64_t raw;                 /* the slot's 8 bytes */
    int64_t n;                   /* EV_INT / EV_BOOL */
    double d;                    /* EV_FLOAT */
    char kind;                   /* EV_NODE: the type's descriptor kind */
    const march_ctor_row *rows;  /* EV_NODE: the constructor's row; for a
                                    record, its first field's row */
    const march_record_shape *shape; /* EV_NODE of kind 'S': a record known
                                    only by its shape; [rows] is NULL */
    int32_t nfields;             /* EV_NODE */
} eq_view;

static eq_view eq_view_typed(int64_t raw, int32_t type_id);
int64_t march_atom_eq(void *ap, void *bp);

/* A slot whose static type is unknown: classify by the word and its header,
 * as ctor_render_field's default arm does. */
static eq_view eq_view_erased(int64_t raw) {
    eq_view r = { EV_OPAQUE, raw, 0, 0.0, 0, NULL, NULL, 0 };
    void *v = (void *)(uintptr_t)raw;
    if (raw & 1) { r.cls = EV_IMM; return r; }
    if (v && CD_IS_STRING(v)) { r.cls = EV_STR; return r; }
    if (!IS_HEAP_PTR(v)) return r;
    int32_t tag = ((march_hdr *)v)->tag;
    if (tag == MARCH_ATOM_TAG) r.cls = EV_ATOM;
#ifdef MARCH_INT_BOX_TAG
    else if (tag == MARCH_INT_BOX_TAG) { r.cls = EV_INT; r.n = CD_SLOT_INT(raw); }
#endif
    else if (tag == MARCH_FLOAT_TAG) { r.cls = EV_FLOAT; r.d = march_unbox_float(v); }
    else if (tag >= 0) {
        int32_t dyn = ctor_type_index_for_hdr(v);
        if (dyn > 0) return eq_view_typed(raw, dyn);
        const march_record_shape *shape = rec_view_shape(v);
        if (shape) {
            r.cls = EV_NODE; r.kind = 'S'; r.shape = shape;
            r.nfields = rec_view_nfields(shape);
        }
    }
    return r;
}

/* A slot the descriptor says holds a value of type [type_id]: the same
 * decisions, in the same order, as ctor_render. */
static eq_view eq_view_typed(int64_t raw, int32_t type_id) {
    eq_view r = { EV_OPAQUE, raw, 0, 0.0, 0, NULL, NULL, 0 };
    void *v = (void *)(uintptr_t)raw;
    if (type_id <= 0 || type_id > ctor_type_count) return eq_view_erased(raw);
    const march_ctor_type *t = &ctor_types[type_id - 1];
    if (t->kind == 'N' || t->kind == 'X') {
        for (int32_t i = 0; i < t->nrows; i++) {
            const march_ctor_row *row = &t->rows[i];
            if (t->kind == 'N' ? row->nfields == 1 : (row->nfields == 0) == (raw == 0)) {
                r.cls = EV_NODE; r.kind = t->kind; r.rows = row; r.nfields = row->nfields;
                return r;
            }
        }
        /* An 'X' with only its null constructor's row: a generic slot. */
        return eq_view_erased(raw);
    }
    if (!IS_HEAP_PTR(v)) return eq_view_erased(raw);
    int32_t tag = ((march_hdr *)v)->tag;
    if (tag < 0) return eq_view_erased(raw);
    /* The cell's own header wins over the static type, except over an
     * instance row of that same type (see ctor_render). */
    int32_t hdr = ctor_type_index_for_hdr(v);
    if (hdr > 0 && hdr != type_id
        && !(t->inst && t->name && cd_streq(t->name, ctor_types[hdr - 1].name)))
        t = &ctor_types[hdr - 1];
    if (t->kind == 'R') {
        r.cls = EV_NODE; r.kind = 'R'; r.rows = t->rows; r.nfields = t->nrows;
    } else if (t->kind == 'U') {
        if (t->nrows < 1) return r;
        r.cls = EV_NODE; r.kind = 'U'; r.rows = &t->rows[0]; r.nfields = t->rows[0].nfields;
    } else {
        for (int32_t i = 0; i < t->nrows; i++)
            if (t->rows[i].tag == tag) {
                r.cls = EV_NODE; r.kind = 'V';
                r.rows = &t->rows[i]; r.nfields = t->rows[i].nfields;
                break;
            }
    }
    return r;
}

/* A slot read by its field token (the alphabet of ctor_render_field). */
static eq_view eq_view_field(int64_t raw, march_ctor_field f) {
    eq_view r = { EV_OPAQUE, raw, 0, 0.0, 0, NULL, NULL, 0 };
    switch (f.kind) {
        case 'i': r.cls = EV_INT;  r.n = raw; return r;
        case 'I': r.cls = EV_INT;  r.n = CD_SLOT_INT(raw); return r;
        case 'b': r.cls = EV_BOOL; r.n = raw != 0; return r;
        case 'B': r.cls = EV_BOOL; r.n = CD_SLOT_INT(raw) != 0; return r;
        case 'u': r.cls = EV_UNIT; return r;
        case 'f': r.cls = EV_FLOAT; memcpy(&r.d, &raw, 8); return r;
        case 's': r.cls = EV_STR;  return r;
        case 'a': r.cls = EV_ATOM; return r;
        case 'A': return eq_view_typed(raw, f.type_id);
        default:  return eq_view_erased(raw);
    }
}

/* Field [i] of a node.  A newtype or niche has no cell: its one field is the
 * word itself. */
static eq_view eq_view_child(const eq_view *v, int32_t i) {
    if (v->kind == 'N' || v->kind == 'X') return eq_view_field(v->raw, v->rows->fields[0]);
    const void *cell = (const void *)(uintptr_t)v->raw;
    march_ctor_field f = { 'p', 0 };
    if (v->kind == 'S') {
        char k = rec_view_kind(v->shape, i);
        if (k == 'i') {
            /* An Int, Bool, Unit or Atom, the shape does not say which: an
             * immediate that takes the other side's reading. */
            eq_view r = { EV_IMM, ctor_slot(cell, i, 'i') * 2 + 1, 0, 0.0, 0, NULL, NULL, 0 };
            return r;
        }
        if (k == 'f') f.kind = 'f';
        return eq_view_field(ctor_slot(cell, i, f.kind), f);
    }
    if (v->kind != 'R') f = v->rows->fields[i];
    else if (v->rows[i].nfields > 0) f = v->rows[i].fields[0];
    return eq_view_field(ctor_slot(cell, i, f.kind), f);
}

static const char *eq_view_field_name(const eq_view *v, int32_t i) {
    return v->kind == 'S' ? rec_view_name(v->shape, i) : v->rows[i].name;
}

/* Do two nodes have the same constructor (or both be tuples, or records with
 * the same field names), with the same number of fields? */
static int eq_same_node(const eq_view *a, const eq_view *b) {
    if (a->nfields != b->nfields) return 0;
    int a_rec = a->kind == 'R' || a->kind == 'S', b_rec = b->kind == 'R' || b->kind == 'S';
    int a_ctor = !a_rec && a->kind != 'U';
    int b_ctor = !b_rec && b->kind != 'U';
    if (a_ctor != b_ctor || a_rec != b_rec) return 0;
    if ((a->rows == b->rows && a->shape == b->shape) || a->kind == 'U') return 1;
    if (a_ctor) return cd_streq(a->rows->name, b->rows->name);
    for (int32_t i = 0; i < a->nfields; i++)
        if (!cd_streq(eq_view_field_name(a, i), eq_view_field_name(b, i))) return 0;
    return 1;
}

static int eq_str(int64_t a, int64_t b) {
    if (a == b) return 1;
    void *sa = (void *)(uintptr_t)a, *sb = (void *)(uintptr_t)b;
    int64_t n = sa ? march_str_len(sa) : 0;
    if (n != (sb ? march_str_len(sb) : 0)) return 0;
    if (n == 0) return 1;
    char ba[24], bb[24];
    return cd_bytes_eq(march_str_data(sa, ba), march_str_data(sb, bb), n);
}

/* Recursive in every field but the last, which is a loop, so a long list's
 * spine does not grow the stack. */
static int eq_views(eq_view a, eq_view b) {
    for (;;) {
        /* An erased immediate takes the other side's reading. */
        if (a.cls == EV_IMM && b.cls != EV_IMM) { eq_view t = a; a = b; b = t; }
        if (b.cls == EV_IMM) {
            switch (a.cls) {
                case EV_INT: case EV_BOOL: return a.n == CD_SLOT_INT(b.raw);
                case EV_UNIT:              return CD_SLOT_INT(b.raw) == 0;
                default:                   return a.raw == b.raw;
            }
        }
        if (a.cls != b.cls) {
            /* A null in an erased slot is a niche type's nullary constructor
             * (`:n(None)` where the element type was never fixed). */
            if (a.cls == EV_OPAQUE) { eq_view t = a; a = b; b = t; }
            return a.cls == EV_NODE && a.nfields == 0 && b.cls == EV_OPAQUE && b.raw == 0;
        }
        switch (a.cls) {
            case EV_INT: case EV_BOOL: return a.n == b.n;
            case EV_UNIT:   return 1;
            case EV_FLOAT:  return a.d == b.d;
            case EV_STR:    return eq_str(a.raw, b.raw);
            case EV_ATOM:   return march_atom_eq((void *)(intptr_t)a.raw,
                                                 (void *)(intptr_t)b.raw) != 0;
            case EV_OPAQUE: return CD_GENERIC_EQ((void *)(intptr_t)a.raw,
                                                 (void *)(intptr_t)b.raw) != 0;
            default: break;
        }
        int cells = a.kind != 'N' && a.kind != 'X' && b.kind != 'N' && b.kind != 'X';
        if (cells && a.raw == b.raw) return 1;   /* one shared cell */
        if (!eq_same_node(&a, &b)) return 0;
        if (a.nfields == 0) return 1;
        for (int32_t i = 0; i + 1 < a.nfields; i++)
            if (!eq_views(eq_view_child(&a, i), eq_view_child(&b, i))) return 0;
        eq_view la = eq_view_child(&a, a.nfields - 1);
        b = eq_view_child(&b, b.nfields - 1);
        a = la;
    }
}

/* Payload field [i] of an atom cell whose slots are [f]. */
static eq_view eq_view_atom_field(const int64_t *f, int64_t i, const march_ctor_row *desc) {
    march_ctor_field fld = atom_cell_field(f, i, desc);
    return eq_view_field(cd_load_slot(&f[2 + i], fld.kind), fld);
}

/* Structural == on two Atom values (see march_runtime.h's payload-atom
 * block).  Two nullary atoms are equal iff their hashes are; a nullary atom
 * never equals a payload atom; two payload atoms are equal iff they have the
 * same name, the same payload count and pairwise-equal payloads. */
int64_t march_atom_eq(void *ap, void *bp) {
    int64_t a = (int64_t)(uintptr_t)ap, b = (int64_t)(uintptr_t)bp;
    if (a == b) return 1;
    if (!march_atom_is_cell(a) || !march_atom_is_cell(b)) return 0;
    int64_t *fa = march_atom_cell_slots(a), *fb = march_atom_cell_slots(b);
    if (fa[0] != fb[0]) return 0;
    int64_t n = fa[1] & 0xFF;
    if (n != (fb[1] & 0xFF)) return 0;
    const march_ctor_row *da = atom_cell_desc_row(fa), *db = atom_cell_desc_row(fb);
    for (int64_t i = 0; i < n; i++)
        if (!eq_views(eq_view_atom_field(fa, i, da), eq_view_atom_field(fb, i, db)))
            return 0;
    return 1;
}

/* `==` on two erased cells that are both records known by their shape
 * (march_poly_eq's last question); 0 for any others, which it cannot read. */
int64_t march_record_eq_erased(void *a, void *b) {
    if (!rec_view_shape(a) || !rec_view_shape(b)) return 0;
    return eq_views(eq_view_erased((int64_t)(uintptr_t)a), eq_view_erased((int64_t)(uintptr_t)b));
}

/* to_string of a record known only by its shape, as the interpreter prints a
 * record; NULL for any other cell.  A field the shape calls an immediate is
 * printed as an Int: nothing records that it was a Bool. */
void *march_record_to_string_erased(void *v) {
    const march_record_shape *s = rec_view_shape(v);
    if (!s) return NULL;
    ctor_buf b = { NULL, 0, 0 };
    cb_putz(&b, "{ ");
    int32_t n = rec_view_nfields(s);
    for (int32_t i = 0; i < n; i++) {
        if (i) cb_putz(&b, ", ");
        cb_putz(&b, rec_view_name(s, i));
        cb_putz(&b, ": ");
        char k = rec_view_kind(s, i);
        march_ctor_field f = { k == 'i' || k == 'f' ? k : 'p', 0 };
        ctor_render_field(&b, ctor_slot(v, i, f.kind), f, 1, 1);
    }
    cb_putz(&b, " }");
    void *r = march_string_lit(b.p, (int64_t)b.len);
    CD_FREE(b.p);
    return r;
}

/* to_string / a `~H` hole on a value whose STATIC type named a registered
 * variant/record.  Falls back to [march_value_to_string] for every shape the
 * table cannot describe, so this is never worse than the untyped path.
 *
 * Repr convention, because a `~H` hole needs it (test/native/
 * h_sigil_adt_interp pins `list=<p>[&quot;...&quot;]</p>`).  For the
 * to_string site it is also exactly Show's answer: the lowering routes a
 * static List/Option/Result through its prelude Show impl before this
 * builtin is reached, so the static type here is always one with NO Show
 * impl, and Show falls back to repr for it. */
void *march_value_to_string_typed(void *v, int32_t type_id) {
    if ((!v || !IS_HEAP_PTR(v)) && !ctor_type_is_wrapper(type_id))
        return CD_GENERIC_TO_STRING(v, 0);
    ctor_buf b = { NULL, 0, 0 };
    ctor_render(&b, v, type_id, 0, 1);
    void *s = march_string_lit(b.p ? b.p : "", (int64_t)b.len);
    CD_FREE(b.p);
    return s;
}

/* march_render_dyn_hook: to_string on a value with NO static type.  Renders
 * by the header id when it resolves, else NULL so the generic renderer
 * prints what it always did.  [repr] is the caller's convention: 0 from the
 * erased `to_string` (march_value_to_string), 1 from a `~H` hole
 * (march_value_to_string_repr) or a repr render's own generic fallback. */
static void *ctor_render_dyn(void *v, int repr) {
    if (ctor_dyn_suppress) return NULL;
    int32_t idx = ctor_type_index_for_hdr(v);
    if (idx <= 0) return NULL;
    ctor_buf b = { NULL, 0, 0 };
    ctor_render(&b, v, idx, 0, repr);
    void *s = march_string_lit(b.p ? b.p : "", (int64_t)b.len);
    CD_FREE(b.p);
    return s;
}

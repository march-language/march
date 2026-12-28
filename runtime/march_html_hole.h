/* `~H` holes: escape a value for its context, or recognise and flatten a nested
 * IOList.  The bytes are escaped by march_ctx_escape.c; this file decides what
 * a value is and returns march strings and IOList cells.
 *
 * Included once by each runtime, march_extras.c (native) and
 * march_runtime_wasm.c, after march_ctor_desc.h.  Not a header to include
 * anywhere else.  This is a security boundary, so there is one copy: do not
 * reimplement any of it in one of the runtimes.  Everything here must work
 * without a C library: the WASM runtime has none.
 *
 * The including runtime supplies the march_string and march_hdr types, the
 * march_str_* accessors, march_string_alloc, march_type_id_memo, and:
 *   HH_DIE(fmt, ...)   report a compiler/runtime mismatch and stop
 *   HH_SLOT_INT(v)     the Int in a tagged (odd) slot word */

/* ── ~H sigil: html_auto_escape ──────────────────────────────────────────────
 * The ~H template sigil lowers each ${expr} interpolation to html_auto_escape(v).
 * Auto-escaping rules (mirror the interpreter in lib/eval/eval.ml):
 *   - immediate int (low-bit tagged) → decimal text (no escaping)
 *   - String (tag == MARCH_STRING_TAG) → HTML-escape & < > " '
 *   - IOList constructor (tag >= 0)     → flatten verbatim (already HTML)
 * Field layout: tag is int32 at offset +8; constructor fields at +16, +24.
 * IOList variant tags: 0=Empty, 1=Str(String) @+16, 2=Segments(List) @+16.
 * List tags: 0=Nil, 1=Cons(head @+16, tail @+24). */

static int64_t mh_iolist_size(void *iolist) {
    if (!iolist) return 0;
    int32_t tag = *(int32_t *)((char *)iolist + 8);
    if (tag == 1) {
        void *str = *(void **)((char *)iolist + 16);
        return str ? march_str_len(str) : 0;
    } else if (tag == 2) {
        void *list = *(void **)((char *)iolist + 16);
        int64_t total = 0;
        while (list) {
            if (*(int32_t *)((char *)list + 8) == 0) break; /* Nil */
            void *head = *(void **)((char *)list + 16);
            list = *(void **)((char *)list + 24);
            total += mh_iolist_size(head);
        }
        return total;
    }
    return 0;
}

static int64_t mh_iolist_copy(void *iolist, char *buf, int64_t off) {
    if (!iolist) return off;
    int32_t tag = *(int32_t *)((char *)iolist + 8);
    if (tag == 1) {
        void *str = *(void **)((char *)iolist + 16);
        if (str) {
            char scratch[MARCH_SSO_MAX + 1];
            int64_t n = march_str_len(str);
            memcpy(buf + off, march_str_data(str, scratch), (size_t)n);
            off += n;
        }
        return off;
    } else if (tag == 2) {
        void *list = *(void **)((char *)iolist + 16);
        while (list) {
            if (*(int32_t *)((char *)list + 8) == 0) break; /* Nil */
            void *head = *(void **)((char *)list + 16);
            list = *(void **)((char *)list + 24);
            off = mh_iolist_copy(head, buf, off);
        }
        return off;
    }
    return off;
}

/* Decimal text of [n] into [buf] (at least 21 bytes); returns its length.
 * Replaces snprintf("%lld"), which takes the locale lock on every call. */
static int mh_i64_to_dec(int64_t n, char *buf) {
    char tmp[24];
    int k = 0;
    uint64_t u = n < 0 ? (uint64_t)0 - (uint64_t)n : (uint64_t)n;
    do { tmp[k++] = (char)('0' + (u % 10)); u /= 10; } while (u);
    int len = 0;
    if (n < 0) buf[len++] = '-';
    while (k) buf[len++] = tmp[--k];
    return len;
}

/* IOList's type_defs name is module-qualified ("IOList.IOList") in every
 * program that imports it, and bare ("IOList") only when stdlib/iolist.march
 * is itself the entry module; the emitter hashes whichever it has. */
static int32_t iolist_type_id(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "IOList.IOList");
}
static int32_t iolist_type_id_bare(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "IOList");
}
static int is_iolist_type_id(int32_t tid) {
    return tid == iolist_type_id() || tid == iolist_type_id_bare();
}

/* Escape the String [v] (borrowed) under [escaper_id]; returns an owned String.
 *
 * HTML and attribute values are measured first: when nothing needs escaping
 * -- the common case for template data -- the input itself is returned with a
 * new reference, no copy.  Otherwise the result is allocated once at its exact
 * size and written in place.  Until 2026-12 every hole measured, wrote into a
 * malloc'd scratch buffer, then copied that into a fresh String and freed it:
 * about 200 ns a hole whether or not anything was escaped. */
static void *mh_escape_string(int64_t escaper_id, void *v) {
    char sso[MARCH_SSO_MAX + 1];
    const char *d = march_str_data(v, sso);
    size_t n = (size_t)march_str_len(v);
    if (escaper_id == MARCH_ESC_HTML || escaper_id == MARCH_ESC_ATTR) {
        int attr = escaper_id == MARCH_ESC_ATTR;
        size_t extra = march_html_escape_extra(d, n, attr);
        if (extra == 0) { march_incrc(v); return v; }
        march_string *r = (march_string *)march_string_alloc((int64_t)(n + extra));
        march_html_escape_write_n(r->data, n + extra, d, n, attr);
        r->data[n + extra] = '\0';
        return r;
    }
    if (escaper_id == MARCH_ESC_NONE) { march_incrc(v); return v; }
    size_t need = march_ctx_escape((int)escaper_id, d, n, NULL);
    march_string *r = (march_string *)march_string_alloc((int64_t)need);
    march_ctx_escape((int)escaper_id, d, n, r->data);
    r->data[need] = '\0';
    return r;
}

/* Contextual escaper entry point for ~H (Task 4).
 *
 * Takes an escaper id chosen at COMPILE time from the parse context (see
 * lib/ctxesc/automaton.ml) and a value the EMITTER has already normalised to a
 * real march_string.
 *
 * It does not, and must not, inspect the value to decide what it is. That was
 * the defect fixed in specs/progress/2026-08-05-h-sigil-adt-misread.md:
 * constructor tags are numbered per type, so a heap-tag dispatch cannot tell
 * IOList.Str from any other tag-1 constructor. Anything that is not a string
 * here means llvm_emit and this function have diverged, so it aborts rather
 * than guessing. */
void *march_html_escape_ctx(int64_t escaper_id, void *v) {
    if (!v) return march_string_lit("", 0);
    if (march_str_is_inline(v)) return mh_escape_string(escaper_id, v);
    if (((uintptr_t)v & 1u) != 0 || ((march_hdr *)v)->tag != MARCH_STRING_TAG) {
        HH_DIE("march_html_escape_ctx: expected a String, got %s. The caller "
               "in lib/tir/llvm_emit.ml must normalise the value before "
               "calling; this function never dispatches on a heap tag.\n",
               (((uintptr_t)v & 1u) != 0) ? "an immediate" : "a constructor");
    }
    return mh_escape_string(escaper_id, v);
}

/* HTML-escape [n] bytes of [d] into a fresh March string. */
static void *html_escape_bytes(const char *d, int64_t n) {
    size_t extra = march_html_escape_extra(d, (size_t)n, 0);
    march_string *r = (march_string *)march_string_alloc(n + (int64_t)extra);
    march_html_escape_write(r->data, d, (size_t)n, 0);
    r->data[n + (int64_t)extra] = '\0';
    return r;
}

void *march_html_auto_escape(void *v) {
    /* Immediate (tagged int / nullary constructor): low bit set. */
    if (((uintptr_t)v & 1u) != 0 && !march_str_is_inline(v)) {
        char b[24];
        int len = mh_i64_to_dec(HH_SLOT_INT(v), b);
        return march_string_lit(b, (int64_t)len);
    }
    if (!v) return march_string_lit("", 0);
    if (march_str_is_inline(v)) return mh_escape_string(MARCH_ESC_HTML, v);
    int32_t tag = ((march_hdr *)v)->tag;
    if (tag == MARCH_STRING_TAG) return mh_escape_string(MARCH_ESC_HTML, v);
    /* Constructor with tag >= 0.  This USED to assume "it must be an IOList"
       and flatten it verbatim, which was a guess the runtime cannot make:
       constructor tags are numbered per type starting at 0, so every user ADT
       aliases IOList's Empty|Str|Segments.  tag-1 ADTs had field 0 emitted raw
       and unescaped (XSS); tag-2 ADTs had field 0 walked as a cons list
       (SIGSEGV); tag-0 ADTs rendered empty.

       llvm_emit now decides this from the argument's static TIR type and only
       routes genuine IOLists here, so reaching this arm with a non-IOList
       means a caller reintroduced the polymorphic path.  Fail loudly rather
       than silently emitting unescaped bytes — the emitter is the real fix,
       this is defense in depth.

       Note the limit of this guard: IOList has three constructors, so tags
       0..2 remain genuinely ambiguous here and cannot be rejected. Only a tag
       of 3 or more is PROVABLY not an IOList. That is exactly why the real
       fix has to live in the emitter, where the type is known. */
    if (((march_hdr *)v)->tag > 2) {
        HH_DIE("march_html_auto_escape: refusing to flatten constructor tag "
               "%d as an IOList (IOList has only tags 0..2). Pass a String, "
               "an immediate, or a real IOList; see the html_auto_escape "
               "dispatch in lib/tir/llvm_emit.ml.\n",
               ((march_hdr *)v)->tag);
    }
    /* Tags 0..2 are ambiguous by TAG alone -- which is the whole reason the
       guard above can only reject 3 and up -- but not by header type id.  A
       stamped cell naming some other type is the same misread, and here it is
       provable rather than merely suspected.
       Recover instead of aborting: render it by name and escape it.  That is
       the outcome the erased path (march_html_auto_escape_dyn) would have
       produced for the same cell, it emits no raw bytes, and unlike the
       abort above it cannot turn a mis-dispatch into a crash in a running
       program.  The abort above is left exactly as it was: widening a
       hard-failure is not this change's business.
       Id 0 -- a cell the C runtime built, or any pre-stamp cell -- keeps the
       partial tag guard above, unchanged.
       A reserved negative tag (a boxed Float; on wasm32 also a boxed Int) is
       never an IOList either. */
    {
        int32_t tid = march_hdr_type_id(v);
        if (tag < 0 || (tid != 0 && !is_iolist_type_id(tid))) {
            void *s = march_value_to_string_repr(v);
            char scratch[24];
            const char *d = march_str_data(s, scratch);
            void *r = html_escape_bytes(d ? d : "", d ? march_str_len(s) : 0);
            march_decrc(s);
            return r;
        }
    }
    /* Flatten straight into the result: one copy, no scratch buffer. */
    int64_t sz = mh_iolist_size(v);
    march_string *r = (march_string *)march_string_alloc(sz);
    mh_iolist_copy(v, r->data, 0);
    r->data[sz] = '\0';
    return r;
}

/* `~H"...${x}..."` where x's type erased to a TVar.  The static dispatch in
 * lib/tir/llvm_emit_html.ml cannot decide this one; the header id can: a
 * genuine IOList is flattened verbatim (it IS markup), anything else is
 * rendered by name and escaped.  An unstamped cell (id 0) is escaped too --
 * flattening on a tag guess is precisely the XSS this replaced. */
/* `~H` hole under a CONTEXT escaper (attribute, url, js, ...) whose value's
 * type erased to a TVar.  Mirrors the static dispatch in
 * Llvm_emit_html.emit_html_escape_ctx_static, decided by header id instead
 * of static type: a genuine IOList is flattened, and inserted verbatim only
 * in the HTML context (escaper 0), escaped for this context anywhere else;
 * every other value is rendered by name and escaped.  A Trusted or Safe
 * wrapper reaching an erased hole is NOT unwrapped here -- it renders as
 * `Safe("...")` and is escaped, the safe direction; the static path is where
 * trust is decided. */
void *march_html_escape_ctx_dyn(int64_t escaper_id, void *v) {
    if (v && ((uintptr_t)v & 1u) == 0 && IS_HEAP_PTR(v)) {
        int32_t tag = ((march_hdr *)v)->tag;
        if (tag >= 0 && is_iolist_type_id(march_hdr_type_id(v))) {
            void *flat = march_html_auto_escape(v);      /* flattens verbatim */
            if (escaper_id == 0) return flat;
            void *r = march_html_escape_ctx(escaper_id, flat);
            march_decrc(flat);
            return r;
        }
        if (tag == MARCH_STRING_TAG) return march_html_escape_ctx(escaper_id, v);
    }
    /* REPR, not the show form: a `~H` hole renders like the interpreter's
       value_to_string (nested strings quoted).  This is the route a TVar
       `~H"...${x}..."` hole actually takes -- html_escape_ctx with escaper 0,
       not html_auto_escape_dyn -- pinned by h_sigil_adt_interp's poly_* legs. */
    void *s = march_value_to_string_repr(v);
    if (march_str_is_inline(s)) {
        /* march_html_escape_ctx reads a heap march_string; materialise. */
        char scratch[24];
        const char *d = march_str_data(s, scratch);
        s = march_string_lit(d, march_str_len(s));
    }
    void *r = march_html_escape_ctx(escaper_id, s);
    march_decrc(s);
    return r;
}

void *march_html_auto_escape_dyn(void *v) {
    if (!v || ((uintptr_t)v & 1u) != 0) return march_html_auto_escape(v);
    if (IS_HEAP_PTR(v)) {
        int32_t tag = ((march_hdr *)v)->tag;
        if (tag == MARCH_STRING_TAG) return march_html_auto_escape(v);
        if (tag >= 0 && is_iolist_type_id(march_hdr_type_id(v)))
            return march_html_auto_escape(v);
    }
    /* REPR: a `~H` hole quotes nested strings (see march_html_escape_ctx_dyn). */
    void *s = march_value_to_string_repr(v);
    char scratch[24];
    const char *d = march_str_data(s, scratch);
    void *r = html_escape_bytes(d ? d : "", d ? march_str_len(s) : 0);
    march_decrc(s);
    return r;
}

/* IOList.Str(s): one leaf cell, stamped with IOList's type id so the _dyn
 * dispatchers above recognise it.  Takes ownership of [s]. */
void *march_iolist_leaf(void *s) {
    void *cell = march_alloc(16 + 8);
    ((march_hdr *)cell)->tag = 1;                     /* IOList.Str */
    ((march_hdr *)cell)->pad = iolist_type_id();
    *(void **)((char *)cell + 16) = s;
    return cell;
}

/* `~H` hole (html_hole) on an ERASED value, and the fallback for a runtime
 * escaper id.  A genuine IOList in HTML context (escaper 0) IS the hole's
 * output: hand it back with a reference of our own (the argument is
 * borrowed) instead of flattening it.  Everything else is escaped exactly as
 * march_html_escape_ctx_dyn escapes it and wrapped as one leaf.  The static
 * dispatch is Llvm_emit_html.emit_html_hole_static. */
void *march_html_hole_dyn(int64_t escaper_id, void *v) {
    if (escaper_id == 0 && v && ((uintptr_t)v & 1u) == 0 && IS_HEAP_PTR(v)
        && ((march_hdr *)v)->tag >= 0
        && is_iolist_type_id(march_hdr_type_id(v))) {
        march_incrc(v);
        return v;
    }
    return march_iolist_leaf(march_html_escape_ctx_dyn(escaper_id, v));
}


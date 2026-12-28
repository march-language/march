/* The Char, code point and String search builtins.
 *
 * Included once by each runtime: march_runtime.c or march_extras.c (native) and
 * march_runtime_wasm.c.  Not a header to include anywhere else.  What differs
 * between the two (the width of a slot, scratch memory) goes through the MR_
 * macros of march_portable.h; the C library calls used here are the ones
 * march_runtime_wasm.c supplies itself, since a browser module links none. */

/* Char builtins */
void *march_char_from_int(int64_t n) {
    char c = (char)(n & 0xFF);
    return march_string_lit(&c, 1);
}

int64_t march_char_to_int(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    return (int64_t)(unsigned char)sc->data[0];
}

int64_t march_char_is_digit(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return (ch >= '0' && ch <= '9') ? 1 : 0;
}

int64_t march_char_is_alphanumeric(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return ((ch >= '0' && ch <= '9') ||
            (ch >= 'a' && ch <= 'z') ||
            (ch >= 'A' && ch <= 'Z')) ? 1 : 0;
}

/* ASCII-only, first byte, like the siblings above.  The interpreter's
 * versions (eval_builtins.ml) test the same ASCII ranges and use
 * Char.uppercase_ascii / lowercase_ascii, so any other byte (a UTF-8 lead
 * byte included) answers false / is returned unchanged on both backends. */
int64_t march_char_is_alpha(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) ? 1 : 0;
}

int64_t march_char_is_uppercase(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return (ch >= 'A' && ch <= 'Z') ? 1 : 0;
}

int64_t march_char_is_lowercase(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return (ch >= 'a' && ch <= 'z') ? 1 : 0;
}

/* Return a FRESH one-byte string; the argument is only read (borrowed). */
void *march_char_to_uppercase(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return march_string_lit("", 0);
    char ch = sc->data[0];
    if (ch >= 'a' && ch <= 'z') ch = (char)(ch - 'a' + 'A');
    return march_string_lit(&ch, 1);
}

void *march_char_to_lowercase(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return march_string_lit("", 0);
    char ch = sc->data[0];
    if (ch >= 'A' && ch <= 'Z') ch = (char)(ch - 'A' + 'a');
    return march_string_lit(&ch, 1);
}

int64_t march_char_is_whitespace(void *c) {
    march_string *sc = (march_string *)c;
    if (sc->len == 0) return 0;
    unsigned char ch = (unsigned char)sc->data[0];
    return (ch == ' ' || ch == '\t' || ch == '\n' ||
            ch == '\r' || ch == '\f' || ch == '\v') ? 1 : 0;
}

/* Returns List(String). */
void *march_string_chars(void *s) {
    march_string *ss = (march_string *)s;
    void *list = make_nil();
    for (int64_t i = ss->len - 1; i >= 0; i--) {
        void *ch = march_string_lit(ss->data + i, 1);
        list = make_cons(ch, list);
    }
    return list;
}

/* Returns List(Int).  UTF-8 per RFC 3629, the same decoder as the
 * interpreter's `string_to_codepoints` and stdlib String.to_codepoints: a
 * lead byte must be followed by enough continuation bytes (10xxxxxx), and
 * overlong forms, surrogates and values above 0x10FFFF are invalid.  A byte
 * that does not start a valid sequence gives its own value (0x80..0xFF) and
 * advances one byte, so a truncated sequence such as F0 9F 98 comes back as
 * [240, 159, 152]. */
static int cp_cont(const unsigned char *d, int64_t len, int64_t k) {
    return k < len && (d[k] & 0xC0) == 0x80;
}

void *march_string_to_codepoints(void *s) {
    march_string *ss = (march_string *)s;
    const unsigned char *d = (const unsigned char *)ss->data;
    int64_t len = ss->len;
    /* Collect forward into a temporary array, then cons up in reverse — the
     * list has to come out in source order and Cons builds back-to-front. */
    int64_t cap = len > 0 ? len : 1, n = 0;
    int64_t *cps = (int64_t *)malloc(sizeof(int64_t) * (size_t)cap);
    for (int64_t i = 0; i < len; ) {
        int64_t b = d[i], cp = -1, w = 1;
        if (b < 0x80) { cp = b; }
        else if (b >= 0xC2 && b <= 0xDF && cp_cont(d, len, i + 1)) {
            cp = ((b & 0x1F) << 6) | (d[i+1] & 0x3F); w = 2;
        } else if (b >= 0xE0 && b <= 0xEF && cp_cont(d, len, i + 1) && cp_cont(d, len, i + 2)) {
            cp = ((b & 0x0F) << 12) | ((int64_t)(d[i+1] & 0x3F) << 6) | (d[i+2] & 0x3F); w = 3;
            if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) cp = -1;
        } else if (b >= 0xF0 && b <= 0xF4 && cp_cont(d, len, i + 1) && cp_cont(d, len, i + 2)
                   && cp_cont(d, len, i + 3)) {
            cp = ((b & 0x07) << 18) | ((int64_t)(d[i+1] & 0x3F) << 12)
               | ((int64_t)(d[i+2] & 0x3F) << 6) | (d[i+3] & 0x3F); w = 4;
            if (cp < 0x10000 || cp > 0x10FFFF) cp = -1;
        }
        if (cp < 0) { cps[n++] = b; i += 1; }
        else        { cps[n++] = cp; i += w; }
    }
    void *list = make_nil();
    for (int64_t i = n - 1; i >= 0; i--)
        list = make_cons(make_some_i64(cps[i]), list);
    free(cps);
    return list;
}

/* Returns Option(String) in the NICHE encoding (None = 0, Some(p) = p), which
 * is what a heap-pointer payload gets — same as march_process_env.
 * None for an out-of-range codepoint or a UTF-16 surrogate half. */
void *march_string_from_codepoint(int64_t cp) {
    if (cp < 0 || cp > 0x10FFFF) return make_none();
    if (cp >= 0xD800 && cp <= 0xDFFF) return make_none();
    char buf[4];
    int64_t n;
    if (cp <= 0x7F) {
        buf[0] = (char)cp; n = 1;
    } else if (cp <= 0x7FF) {
        buf[0] = (char)(0xC0 | (cp >> 6));
        buf[1] = (char)(0x80 | (cp & 0x3F)); n = 2;
    } else if (cp <= 0xFFFF) {
        buf[0] = (char)(0xE0 | (cp >> 12));
        buf[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        buf[2] = (char)(0x80 | (cp & 0x3F)); n = 3;
    } else {
        buf[0] = (char)(0xF0 | (cp >> 18));
        buf[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
        buf[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
        buf[3] = (char)(0x80 | (cp & 0x3F)); n = 4;
    }
    return make_some_ptr(march_string_lit(buf, n));
}

/* Join a List of strings (single-char or multi-char) into one string. */
void *march_string_from_chars(void *lst) {
    /* First pass: compute total length. */
    int64_t total = 0;
    void *cur = lst;
    while (1) {
        int32_t tag = *(int32_t *)((char *)cur + 8);
        if (tag == 0) break; /* Nil */
        march_string *ch = *(march_string **)((char *)cur + 16);
        total += ch->len;
        cur = *(void **)((char *)cur + 24);
    }
    march_string *r = march_string_alloc(total);
    int64_t off = 0;
    cur = lst;
    while (1) {
        int32_t tag = *(int32_t *)((char *)cur + 8);
        if (tag == 0) break; /* Nil */
        march_string *ch = *(march_string **)((char *)cur + 16);
        march_str_copy(r->data + off, ch->data, (size_t)ch->len);
        off += ch->len;
        cur = *(void **)((char *)cur + 24);
    }
    r->data[total] = '\0';
    return r;
}
/* index_of starting at a byte offset.  Returns Option(Int).
 *
 * The index is in S's OWN coordinates, not relative to [start], so a caller can
 * feed the result straight back in as the next start when tokenizing.  Without
 * this entry point the only way to find the next separator is to slice off the
 * tail and search that, which re-copies the remaining bytes at every step and
 * makes a full tokenize O(n^2) — bench/string_slice_walk and
 * bench/string_parallel_scan both had to be written around exactly that.
 *
 * Clamping mirrors march_string_index_of: an empty needle matches immediately
 * (here, at the clamped start), a negative start is treated as 0, and a start
 * past the end finds nothing. */
void *march_string_index_of_from(void *s, void *sub, int64_t start) {
    march_string *ss = (march_string *)s;
    march_string *su = (march_string *)sub;
    if (start < 0) start = 0;
    if (start > ss->len) return make_none();
    if (su->len == 0) return make_some_i64(start);
    if (su->len > ss->len - start) return make_none();
    const char *hit = march_memmem(ss->data + start, ss->len - start,
                                   su->data, su->len);
    return hit ? make_some_i64(hit - ss->data) : make_none();
}

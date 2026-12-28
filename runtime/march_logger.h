/* Logger: the level, per-module levels, the field stack and the appenders.
 *
 * Included once by each runtime: march_runtime.c or march_extras.c (native) and
 * march_runtime_wasm.c.  Not a header to include anywhere else.  What differs
 * between the two (the width of a slot, scratch memory) goes through the MR_
 * macros of march_portable.h; the C library calls used here are the ones
 * march_runtime_wasm.c supplies itself, since a browser module links none. */

/* ── Logger builtins ─────────────────────────────────────────────────── */
/*
 * Every logger builtin is a `march_logger_*` C function reached through an
 * explicit row (with a declare) in lib/tir/llvm_builtins.ml.  Until
 * 2026-09-26 the v2 half (field stack, appenders, module levels) was a set of
 * UNPREFIXED C functions (`logger_add_field`, `logger_dispatch`, ...) that
 * linked only through mangle_extern's identity fallthrough, with a `declare`
 * synthesized from each call site's March types
 * (specs/progress/2026-09-26-same-named-builtin-abi-audit.md).
 *
 * Unit-returning entries return NULL: the compiled Unit value is 0 (see
 * mk_ok_unit), and a fresh 16-byte cell here was never released by anyone.
 *
 * Ownership (lib/tir/borrow.ml): add_context / add_field and
 * register_appender STORE their arguments (owned); every other heap
 * argument is only read (borrowed). */

static int64_t march_logger_level_val = 1;   /* Debug=0, Info=1, Warn=2, Error=3; Info
                                                by default, as the interpreter
                                                (eval_runtime.ml's logger_level) */
static pthread_mutex_t march_logger_mutex = PTHREAD_MUTEX_INITIALIZER;

static void *logger_nil(void) {
    return make_nil();
}

static void *logger_cons(void *head, void *tail) {
    return make_cons(head, tail);
}

static void *logger_tuple2(void *a, void *b) {
    void *tup = march_alloc(32);
    /* tag stays 0 */
    *(void **)((char *)tup + 16) = a;
    *(void **)((char *)tup + 24) = b;
    return tup;
}

/* Print a March List((String,String)) as  key=val, key2=val2 */
static void logger_print_pairs(void *lst) {
    int first = 1;
    while (1) {
        int32_t tag = *(int32_t *)((char *)lst + 8);
        if (tag == 0) break;  /* Nil */
        void *tup  = *(void **)((char *)lst + 16);
        lst        = *(void **)((char *)lst + 24);
        void *k    = *(void **)((char *)tup + 16);
        void *v    = *(void **)((char *)tup + 24);
        march_string *ks = (march_string *)k;
        march_string *vs = (march_string *)v;
        if (!first) fputs(", ", stderr);
        fwrite(ks->data, 1, (size_t)ks->len, stderr);
        fputc('=', stderr);
        fwrite(vs->data, 1, (size_t)vs->len, stderr);
        first = 0;
    }
}

void *march_logger_set_level(int64_t level) {
    pthread_mutex_lock(&march_logger_mutex);
    march_logger_level_val = level;
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

int64_t march_logger_get_level(void) {
    return march_logger_level_val;
}

/* logger_write(level_str, msg, ctx, extra) → unit.  Borrows all four.
 * Writes:  [LEVEL] message {ctx_key=val, extra_key=val}  to stderr. */
void *march_logger_write(void *level_str, void *msg, void *ctx, void *extra) {
    march_string *ls = (march_string *)level_str;
    march_string *ms = (march_string *)msg;
    fputc('[', stderr);
    fwrite(ls->data, 1, (size_t)ls->len, stderr);
    fputs("] ", stderr);
    fwrite(ms->data, 1, (size_t)ms->len, stderr);
    /* Check if either ctx or extra has any entries */
    int32_t ctx_tag   = *(int32_t *)((char *)ctx   + 8);
    int32_t extra_tag = *(int32_t *)((char *)extra  + 8);
    if (ctx_tag != 0 || extra_tag != 0) {
        fputs(" {", stderr);
        logger_print_pairs(ctx);
        /* If both non-empty, separate with comma */
        if (ctx_tag != 0 && extra_tag != 0) fputs(", ", stderr);
        logger_print_pairs(extra);
        fputc('}', stderr);
    }
    fputc('\n', stderr);
    return NULL;
}

/* ── Logger v2 builtins (structured fields + appenders) ──────────────── */

/* List(LogField), head = most recent push.  The runtime owns one reference
 * to the head cell; each cell owns its field and its tail. */
static void *logger_v2_field_stack = NULL;

static void *logger_v2_stack(void) {
    if (!logger_v2_field_stack) logger_v2_field_stack = logger_nil();
    return logger_v2_field_stack;
}

static int64_t logger_v2_depth(void *lst) {
    int64_t n = 0;
    while (*(int32_t *)((char *)lst + 8) != 0) {
        lst = *(void **)((char *)lst + 24);
        n++;
    }
    return n;
}

/* Release one reference to a LogValue.  Only LStr (tag 0) has a heap
 * payload; LInt / LFloat / LBool / LAtom carry scalars.  Children are read
 * BEFORE the decrement: once another holder may be the last one, the cell is
 * theirs to free or reuse. */
static void logger_release_value(void *v) {
    if (!IS_HEAP_PTR(v)) return;
    int32_t tag = *(int32_t *)((char *)v + 8);
    void *payload = *(void **)((char *)v + 16);
    if (march_decrc_freed(v) && tag == 0) march_decrc(payload);
}

/* Release one reference to a LogField(key, value). */
static void logger_release_field(void *f) {
    if (!IS_HEAP_PTR(f)) return;
    void *k = *(void **)((char *)f + 16);
    void *v = *(void **)((char *)f + 24);
    if (march_decrc_freed(f)) {
        march_decrc(k);
        logger_release_value(v);
    }
}

/* Pop the head cell of the stack: the stack takes its own reference to the
 * tail, then releases its reference to the popped cell (and, if that was the
 * last one, the cell's field and its reference to the tail).  A list handed
 * out by logger_get_fields that still holds the cell keeps it alive. */
static void logger_v2_pop_one(void) {
    void *cell = logger_v2_field_stack;
    void *field = *(void **)((char *)cell + 16);
    void *tail  = *(void **)((char *)cell + 24);
    march_incrc(tail);
    logger_v2_field_stack = tail;
    if (march_decrc_freed(cell)) {
        logger_release_field(field);
        march_decrc(tail);
    }
}

/* A LogFloat rendered as the interpreter renders it: OCaml's
 * string_of_float, i.e. "%.12g" plus a trailing "." when the result would
 * otherwise read as an integer ("2." not "2", "1.5", "1e+20", "inf"). */
static void logger_float_str(double f, char *buf, size_t cap) {
    if (isnan(f)) { snprintf(buf, cap, "nan"); return; }  /* never "-nan": see march_format_float_ocaml */
    snprintf(buf, cap, "%.12g", f);
    for (const char *c = buf; *c; c++)
        if (!(*c == '-' || (*c >= '0' && *c <= '9'))) return;
    size_t n = strlen(buf);
    if (n + 1 < cap) { buf[n] = '.'; buf[n + 1] = '\0'; }
}

/* The text of a non-String LogValue, as eval_runtime.ml's
 * log_value_to_string renders it.  An LAtom renders as ":name" through the
 * program's atom table (until 2026-09-28 it always rendered as "null"). */
static void logvalue_scalar_str(void *lv, char *buf, size_t cap) {
    int32_t tag = IS_HEAP_PTR(lv) ? *(int32_t *)((char *)lv + 8) : -1;
    switch (tag) {
    case 1: snprintf(buf, cap, "%" PRId64, *(int64_t *)((char *)lv + 16)); break;
    case 2: { double f; memcpy(&f, (char *)lv + 16, 8); logger_float_str(f, buf, cap); break; }
    case 3: snprintf(buf, cap, "%s", *(int64_t *)((char *)lv + 16) ? "true" : "false"); break;
    case 4: {
        void *name = march_atom_name_lookup(*(int64_t *)((char *)lv + 16));
        if (!name) { snprintf(buf, cap, "null"); break; }
        char sso[MARCH_SSO_MAX + 1];
        int64_t n = march_str_len(name);
        if ((size_t)n >= cap) n = (int64_t)cap - 1;
        memcpy(buf, march_str_data(name, sso), (size_t)n);
        buf[n] = '\0';
        march_decrc(name);
        break;
    }
    default: snprintf(buf, cap, "null"); break;
    }
}

/* A log line under construction.  The no-appender fallback formats the
 * whole line here and hands it to stderr in ONE fwrite: stderr is
 * unbuffered, so the old per-piece fputc/fwrite/fputs calls cost one
 * write(2) each -- about eight per line, all under march_logger_mutex.
 * Profiling a Bastion app (2026-12) put ~87% of a plaintext request's CPU
 * in those writes.  One write per line also keeps concurrent lines from
 * interleaving mid-line. */
typedef struct {
    char  *p;
    size_t len, cap;
    char   inl[512];
} logger_line;

static void logger_line_init(logger_line *b) {
    b->p = b->inl; b->len = 0; b->cap = sizeof b->inl;
}

static void logger_line_put(logger_line *b, const char *s, size_t n) {
    if (b->len + n > b->cap) {
        size_t cap = b->cap * 2;
        while (cap < b->len + n) cap *= 2;
        char *np = malloc(cap);
        if (!np) return;                      /* drop the piece, keep the line */
        memcpy(np, b->p, b->len);
        if (b->p != b->inl) free(b->p);
        b->p = np; b->cap = cap;
    }
    memcpy(b->p + b->len, s, n);
    b->len += n;
}

static void logger_line_puts(logger_line *b, const char *s) {
    logger_line_put(b, s, strlen(s));
}

/* A March String (heap or SSO immediate). */
static void logger_line_str(logger_line *b, void *s) {
    char sso[MARCH_SSO_MAX + 1];
    logger_line_put(b, march_str_data(s, sso), (size_t)march_str_len(s));
}

static void logger_line_emit(logger_line *b) {
    LOG_WRITE(b->p, b->len);
    if (b->p != b->inl) free(b->p);
}

static void logvalue_print(logger_line *b, void *lv) {
    if (IS_HEAP_PTR(lv) && *(int32_t *)((char *)lv + 8) == 0) {   /* LStr */
        logger_line_str(b, *(void **)((char *)lv + 16));
        return;
    }
    char buf[64];
    logvalue_scalar_str(lv, buf, sizeof buf);
    logger_line_puts(b, buf);
}

static void logger_v2_print_fields(logger_line *b, void *lst) {
    int first = 1;
    while (*(int32_t *)((char *)lst + 8) != 0) {
        void *field = *(void **)((char *)lst + 16);
        lst         = *(void **)((char *)lst + 24);
        void *k = *(void **)((char *)field + 16);
        void *v = *(void **)((char *)field + 24);
        if (!first) logger_line_put(b, ", ", 2);
        logger_line_str(b, k);
        logger_line_put(b, "=", 1);
        logvalue_print(b, v);
        first = 0;
    }
}

/* Stores key and value in the new LogField (owned). */
void *march_logger_add_field(void *key, void *value) {
    pthread_mutex_lock(&march_logger_mutex);
    MR_ROOT(logger_v2_field_stack);
    void *field = march_alloc(32);  /* LogField(key,value): hdr(16)+key(8)+value(8) */
    *(void **)((char *)field + 16) = key;
    *(void **)((char *)field + 24) = value;
    logger_v2_field_stack = logger_cons(field, logger_v2_stack());
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

int64_t march_logger_field_count(void) {
    pthread_mutex_lock(&march_logger_mutex);
    int64_t n = logger_v2_depth(logger_v2_stack());
    pthread_mutex_unlock(&march_logger_mutex);
    return n;
}

/* A NEW reference to the stack.  Until 2026-09-26 this returned the stored
 * list without march_incrc, so the caller's drop freed the runtime's own
 * stack: `Logger.current_fields()` followed by any logger call aborted with
 * "RC underflow" (or read freed memory). */
void *march_logger_get_fields(void) {
    pthread_mutex_lock(&march_logger_mutex);
    void *lst = logger_v2_stack();
    march_incrc(lst);
    pthread_mutex_unlock(&march_logger_mutex);
    return lst;
}

void *march_logger_pop_to_depth(int64_t depth) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_v2_stack();
    while (logger_v2_depth(logger_v2_field_stack) > depth)
        logger_v2_pop_one();
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

/* ── v1 context: the SAME stack as the v2 fields ──────────────────────
 * The interpreter keeps one field stack: logger_add_context pushes
 * LogField(key, LStr(value)) onto it, logger_clear_context empties it, and
 * logger_get_context renders it as List((String, String)).  Until 2026-09-26
 * the compiled runtime kept a separate v1 list, so Logger.with_context never
 * reached a v2 log line, and Logger.clear_context ("Remove all log fields
 * (v1 + v2)") left every v2 field in place. */
void *march_logger_add_context(void *key, void *value) {
    void *lstr = march_alloc(24);          /* LStr(value): tag 0 */
    *(void **)((char *)lstr + 16) = value;
    return march_logger_add_field(key, lstr);
}

void *march_logger_clear_context(void) {
    return march_logger_pop_to_depth(0);
}

/* A FRESH List((String, String)), most recent first; non-String values are
 * rendered as text.  The caller owns the result.  (Until 2026-09-26 this
 * returned the runtime's stored v1 list without a reference, so the caller's
 * drop freed it.) */
void *march_logger_get_context(void) {
    pthread_mutex_lock(&march_logger_mutex);
    int64_t n = logger_v2_depth(logger_v2_stack());
    void **pairs = n > 0 ? malloc((size_t)n * sizeof(void *)) : NULL;
    int64_t i = 0;
    for (void *lst = logger_v2_field_stack; *(int32_t *)((char *)lst + 8) != 0;
         lst = *(void **)((char *)lst + 24)) {
        void *field = *(void **)((char *)lst + 16);
        void *k = *(void **)((char *)field + 16);
        void *v = *(void **)((char *)field + 24);
        void *vs;
        if (IS_HEAP_PTR(v) && *(int32_t *)((char *)v + 8) == 0) {
            vs = *(void **)((char *)v + 16);
            march_incrc(vs);
        } else {
            char buf[64];
            logvalue_scalar_str(v, buf, sizeof buf);
            vs = march_string_lit(buf, (int64_t)strlen(buf));
        }
        march_incrc(k);
        pairs[i++] = logger_tuple2(k, vs);
    }
    pthread_mutex_unlock(&march_logger_mutex);
    void *out = logger_nil();
    while (i > 0) out = logger_cons(pairs[--i], out);
    free(pairs);
    return out;
}

/* Appenders: (name, LogEntry -> Unit) callbacks, newest first, as the
 * interpreter keeps them (eval_builtins.ml: register prepends and replaces
 * any entry of the same name; logger_appender_names lists newest first;
 * dispatch calls every appender in that order).
 *
 * Ownership (lib/tir/borrow.ml): logger_register_appender STORES both its
 * arguments, so they arrive owned and the registry holds that reference
 * until the entry is replaced, removed or cleared, when it releases both.
 * remove_appender only reads its name (borrowed).  Releasing a closure can
 * free what it captured, so every release happens after the mutex is
 * dropped.
 *
 * Until 2026-09-28 the compiled runtime kept no registry at all: register
 * was a no-op, list_appenders was always [], and dispatch always printed the
 * no-appender fallback line. */
typedef struct logger_appender {
    void *name;                     /* March String, owned */
    void *cb;                       /* March closure LogEntry -> Unit, owned */
    struct logger_appender *next;
} logger_appender;
static logger_appender *logger_appenders = NULL;

static int logger_str_eq(void *a, void *b) {
    char sa[MARCH_SSO_MAX + 1], sb[MARCH_SSO_MAX + 1];
    int64_t la = march_str_len(a), lb = march_str_len(b);
    return la == lb && memcmp(march_str_data(a, sa), march_str_data(b, sb), (size_t)la) == 0;
}

/* Unlink every entry named [name]; the caller releases them unlocked. */
static logger_appender *logger_appender_unlink_locked(void *name) {
    logger_appender *removed = NULL;
    logger_appender **pp = &logger_appenders;
    while (*pp) {
        logger_appender *e = *pp;
        if (logger_str_eq(e->name, name)) {
            *pp = e->next;
            e->next = removed;
            removed = e;
        } else {
            pp = &e->next;
        }
    }
    return removed;
}

static void logger_appender_free_list(logger_appender *e) {
    while (e) {
        logger_appender *next = e->next;
        march_decrc(e->name);
        march_decrc(e->cb);
        free(e);
        e = next;
    }
}

void *march_logger_register_appender(void *name, void *cb) {
    LOG_ON_REGISTER();
    MR_ROOT(logger_appenders);
    logger_appender *e = malloc(sizeof *e);
    e->name = name;
    e->cb = cb;
    pthread_mutex_lock(&march_logger_mutex);
    logger_appender *old = logger_appender_unlink_locked(name);
    e->next = logger_appenders;
    logger_appenders = e;
    pthread_mutex_unlock(&march_logger_mutex);
    logger_appender_free_list(old);
    return NULL;
}

void *march_logger_remove_appender(void *name) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_appender *old = logger_appender_unlink_locked(name);
    pthread_mutex_unlock(&march_logger_mutex);
    logger_appender_free_list(old);
    return NULL;
}

void *march_logger_clear_appenders(void) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_appender *old = logger_appenders;
    logger_appenders = NULL;
    pthread_mutex_unlock(&march_logger_mutex);
    logger_appender_free_list(old);
    return NULL;
}

/* A FRESH List(String) of the names, newest first; the caller owns it. */
void *march_logger_appender_names(void) {
    pthread_mutex_lock(&march_logger_mutex);
    int64_t n = 0;
    for (logger_appender *e = logger_appenders; e; e = e->next) n++;
    void **names = n > 0 ? malloc((size_t)n * sizeof(void *)) : NULL;
    int64_t i = 0;
    for (logger_appender *e = logger_appenders; e; e = e->next) {
        march_incrc(e->name);
        names[i++] = e->name;
    }
    pthread_mutex_unlock(&march_logger_mutex);
    void *out = logger_nil();
    while (i > 0) out = logger_cons(names[--i], out);
    free(names);
    return out;
}

/* What an appender callback receives: Logger.AppenderCall(level_string,
 * msg, ts_ms, source, fields), a fresh cell holding its own reference to
 * each heap argument (the caller's are borrowed).  The callback is
 * stdlib/logger.march's `deliver` wrapper, which builds the LogEntry in
 * March: the runtime cannot build a Logger.Level itself, because the
 * compiler picks its constructor tags (they are not 0..3 when another type
 * is also named Level).  AppenderCall is a single-constructor type with a
 * name nothing else uses, so its tag is 0; like any constructor field its
 * Int is stored raw. */
static void *logger_appender_call(void *level_str, void *msg, int64_t ts_ms,
                                  void *source, void *fields) {
    void *cell = march_alloc(16 + 5 * 8);
    char *fp = (char *)cell + 16;
    march_incrc(level_str); *(void **)fp = level_str;
    march_incrc(msg);       *(void **)(fp + 8) = msg;
    *(int64_t *)(fp + 16) = ts_ms;
    march_incrc(source);    *(void **)(fp + 24) = source;
    march_incrc(fields);    *(void **)(fp + 32) = fields;
    return cell;
}

/* logger_dispatch(level, msg, source, fields): borrows all four.  `fields`
 * is the COMPLETE field list: stdlib/logger.march's do_log / do_log_in
 * already append the context stack (logger_get_fields) to it, so the stack
 * is not printed again here -- until 2026-09-26 every context field was
 * printed twice compiled.
 *
 * With appenders registered, each one is called with a fresh AppenderCall,
 * newest registration first, and nothing is printed; with none, this is the
 * interpreter's no-appender fallback line on stderr.  The mutex is NOT held
 * across an appender call: an appender may log, register or remove. */
void *march_logger_dispatch(void *level_str, void *msg, void *module_name, void *fields) {
    pthread_mutex_lock(&march_logger_mutex);
    int64_t n = 0;
    for (logger_appender *e = logger_appenders; e; e = e->next) n++;
    if (n == 0) {
        /* The arguments are borrowed from the caller, so formatting needs
         * no lock: the mutex guards only the appender list. */
        pthread_mutex_unlock(&march_logger_mutex);
        logger_line b;
        logger_line_init(&b);
        logger_line_put(&b, "[", 1);
        logger_line_str(&b, level_str);
        logger_line_put(&b, "] ", 2);
        logger_line_str(&b, msg);
        if (fields && *(int32_t *)((char *)fields + 8) != 0) {
            logger_line_put(&b, " {", 2);
            logger_v2_print_fields(&b, fields);
            logger_line_put(&b, "}", 1);
        }
        logger_line_put(&b, "\n", 1);
        logger_line_emit(&b);
        return NULL;
    }
    /* Snapshot: each callback gets its own reference, which its call
     * consumes (the closure-call convention, march_runtime.h), so a
     * concurrent remove/clear cannot free one mid-call. */
    void **cbs = malloc((size_t)n * sizeof(void *));
    int64_t i = 0;
    for (logger_appender *e = logger_appenders; e; e = e->next) {
        march_incrc(e->cb);
        cbs[i++] = e->cb;
    }
    pthread_mutex_unlock(&march_logger_mutex);
    int64_t ts_ms = LOG_NOW_MS();
    /* The appenders' println / IO.warn lines go to the log buffer.  Read the
     * slot again afterwards: the green thread may have moved to another OS
     * thread inside a callback, but march_proc.log_depth moves with it. */
    LOG_ENTER();
    for (i = 0; i < n; i++) {
        void *entry = logger_appender_call(level_str, msg, ts_ms, module_name, fields);
        (void)call_closure_1(cbs[i], entry);   /* consumes cb ref and entry; Unit */
    }
    LOG_LEAVE();
    free(cbs);
    return NULL;
}

/* Per-module level overrides.  Until 2026-09-26 set/clear were no-ops and
 * logger_module_level always answered the global level, so
 * Logger.set_module_level / Logger.log_in filtered differently compiled.
 * The module name is copied; the String argument is borrowed. */
typedef struct logger_mod_level {
    char *name;
    size_t len;
    int64_t level;
    struct logger_mod_level *next;
} logger_mod_level;
static logger_mod_level *logger_mod_levels = NULL;

static logger_mod_level **logger_mod_find(march_string *m) {
    logger_mod_level **pp = &logger_mod_levels;
    while (*pp) {
        if ((*pp)->len == (size_t)m->len && memcmp((*pp)->name, m->data, (size_t)m->len) == 0)
            return pp;
        pp = &(*pp)->next;
    }
    return pp;
}

void *march_logger_set_module_level(void *mod, int64_t lv) {
    march_string *m = (march_string *)mod;
    pthread_mutex_lock(&march_logger_mutex);
    logger_mod_level **pp = logger_mod_find(m);
    if (*pp) {
        (*pp)->level = lv;
    } else {
        MR_ROOT(logger_mod_levels);
        logger_mod_level *e = malloc(sizeof *e);
        e->name = malloc((size_t)m->len + 1);
        memcpy(e->name, m->data, (size_t)m->len);
        e->name[m->len] = '\0';
        e->len = (size_t)m->len;
        e->level = lv;
        e->next = NULL;
        *pp = e;
    }
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

void *march_logger_clear_module_level(void *mod) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_mod_level **pp = logger_mod_find((march_string *)mod);
    if (*pp) {
        logger_mod_level *e = *pp;
        *pp = e->next;
        free(e->name);
        free(e);
    }
    pthread_mutex_unlock(&march_logger_mutex);
    return NULL;
}

int64_t march_logger_module_level(void *mod) {
    pthread_mutex_lock(&march_logger_mutex);
    logger_mod_level **pp = logger_mod_find((march_string *)mod);
    int64_t lv = *pp ? (*pp)->level : march_logger_level_val;
    pthread_mutex_unlock(&march_logger_mutex);
    return lv;
}

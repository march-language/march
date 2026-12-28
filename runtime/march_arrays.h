/* TypedArray, NativeArray (i64, f64, f32, i32, u8), stable List sorting by a
 * closure, and RingBuf.
 *
 * Included once by each runtime: march_runtime.c or march_extras.c (native) and
 * march_runtime_wasm.c.  Not a header to include anywhere else.  What differs
 * between the two (the width of a slot, scratch memory) goes through the MR_
 * macros of march_portable.h; the C library calls used here are the ones
 * march_runtime_wasm.c supplies itself, since a browser module links none. */

/* ── TypedArray builtins ─────────────────────────────────────────────── */
/* TypedArray is a heap object with layout:
 *   [rc:i64][tag:i32][pad:i32][len:i64][cap:i64][elements: void*[]]
 * Each element slot is 8 bytes — can hold i64, double (bitcast), or ptr.
 *
 * SAFETY INVARIANTS (maintained by all functions below):
 *   1. All index arguments must satisfy 0 <= i < len (checked at entry).
 *   2. len*8 must not overflow int64_t (checked in typed_array_alloc).
 *   3. Closure arguments to map/filter/fold must be non-NULL; callers are
 *      responsible for passing a valid March closure object.
 *
 * Closure layout assumed by map/filter/fold:
 *   offset  0: i64  rc / tag word
 *   offset  8: ptr  function pointer (called as fn(closure, arg, ...))
 *   offset 16+: captured environment fields
 * The compiler always emits closures with this layout via lower.ml. */
#define TYPED_ARRAY_HDR_SIZE (16 + 8 + 8)  /* hdr + len + cap */

static void *typed_array_alloc(int64_t len) {
    /* Bug fix: len * 8 can overflow int64_t for len > INT64_MAX/8, producing a
     * tiny allocation whose writes later corrupt adjacent heap objects. */
    int64_t body;
    if (__builtin_mul_overflow(len, (int64_t)8, &body)) {
        fputs("march: runtime error: array too large (allocation overflow)\n", stderr); exit(1);
    }
    size_t sz = (size_t)(TYPED_ARRAY_HDR_SIZE + body);
    void *arr = march_alloc((int64_t)sz);
    /* Its own tag, so a free releases the elements (march_run_resource_dtor).
     * Every caller fills all [len] slots before the array is published. */
    ((march_hdr *)arr)->tag = MARCH_TYPED_ARR_TAG;
    *(int64_t *)((char *)arr + 16) = len;   /* len field */
    *(int64_t *)((char *)arr + 24) = len;   /* cap field */
    return arr;
}

/* Index bounds check shared by get/set.  Aborts with a clear message rather
 * than silently reading or writing adjacent heap memory. */
static void typed_array_check_bounds(int64_t i, int64_t len) {
    if (i < 0 || i >= len) {
        fprintf(stderr,
            "march: runtime error: array index out of bounds (index %lld, length %lld)\n",
            (long long)i, (long long)len);
        exit(1);
    }
}

/* Dispatch a 1-argument closure stored in a March closure object.
 * Layout: fn ptr at byte offset +16 of the closure (field[0]; see
 * march_hdr's 16-byte header ahead of the closure's own fields — the same
 * offset clo_apply_ptr below uses); closure is passed as the first argument
 * so the function can access its captured environment. */
static inline void *call_closure_1(void *clo, void *arg) {
    void *(*fn)(void*, void*) = *(void *(**)(void*, void*))((char *)clo + 16);
    return fn(clo, arg);
}

static inline int64_t call_closure_1_int(void *clo, void *arg) {
    int64_t (*fn)(void*, void*) = *(int64_t (**)(void*, void*))((char *)clo + 16);
    return fn(clo, arg);
}

static inline void *call_closure_2(void *clo, void *a, void *b) {
    void *(*fn)(void*, void*, void*) = *(void *(**)(void*, void*, void*))((char *)clo + 16);
    return fn(clo, a, b);
}

/* RC contract (the typed_array_ builtins, borrow.ml's extern_borrow_table;
 * create, which stores its default value, is the owned exception):
 * the source array / list / mask is BORROWED -- never stored
 * or freed here, the caller drops it after its last use -- and every element
 * copied into a fresh array or list gets its own reference (march_incrc; a
 * no-op on a tagged immediate).  Before 2026-10-07 the sources were owned and
 * never released (one leaked array or list per call), and the copies took no
 * reference, which only stayed safe because nothing released the source. */
void *march_typed_array_from_list(void *list) {
    /* Count list length first */
    int64_t n = 0;
    void *tmp = list;
    while (*(int32_t *)((char *)tmp + 8) == 1) {
        n++;
        tmp = *(void **)((char *)tmp + 24);
    }
    void *arr = typed_array_alloc(n);
    void *cur = list;
    for (int64_t i = 0; i < n; i++) {
        void *elem = *(void **)((char *)cur + 16);
        march_incrc(elem);   /* the list keeps its element */
        *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8) = elem;
        cur = *(void **)((char *)cur + 24);
    }
    return arr;
}

void *march_typed_array_to_list(void *arr) {
    int64_t len = *(int64_t *)((char *)arr + 16);
    /* Build list in reverse order, then it's correct */
    void *lst = make_nil();
    for (int64_t i = len - 1; i >= 0; i--) {
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
        /* The cons cell owns its head and releases it when the list dies;
         * the array still holds the element, so the cell needs its own +1
         * (same reasoning as march_typed_array_get). */
        march_incrc(elem);
        lst = make_cons(elem, lst);
    }
    return lst;
}

int64_t march_typed_array_length(void *arr) {
    return *(int64_t *)((char *)arr + 16);
}

/* Returns an OWNED reference: the element stays in the array, so the caller
 * gets its own +1.  It used to return the bare slot, which only stayed
 * balanced because every consumer that received it was (wrongly) treated as
 * consuming a reference it never released -- `==`, string_length, to_string.
 * Once those borrow (borrow.ml), a borrowed consumer releases its dead-after
 * argument, and a bare slot would be freed under the array.  A tagged
 * immediate needs no reference (march_incrc ignores it). */
void *march_typed_array_get(void *arr, int64_t i) {
    int64_t len = march_typed_array_length(arr);
    typed_array_check_bounds(i, len);
    void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
    march_incrc(elem);
    return elem;
}

void *march_typed_array_set(void *arr, int64_t i, void *val) {
    int64_t len = march_typed_array_length(arr);
    typed_array_check_bounds(i, len);
    void *new_arr = typed_array_alloc(len);
    for (int64_t j = 0; j < len; j++) {
        if (j == i) continue;
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + j * 8);
        march_incrc(elem);   /* [arr] keeps its element */
        *(void **)((char *)new_arr + TYPED_ARRAY_HDR_SIZE + j * 8) = elem;
    }
    /* [val] is owned (consumed): its reference moves into the slot. */
    *(void **)((char *)new_arr + TYPED_ARRAY_HDR_SIZE + i * 8) = val;
    return new_arr;
}

void *march_typed_array_create(int64_t len, void *default_val) {
    void *arr = typed_array_alloc(len);
    /* [default_val] is OWNED (create stays in extern_owned_builtins): the
     * transferred reference fills slot 0 and every other slot takes its own,
     * so each slot owns one.  An empty array stores nothing and releases it. */
    if (len <= 0) { march_decrc(default_val); return arr; }
    for (int64_t i = 0; i < len; i++) {
        if (i > 0) march_incrc(default_val);
        *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8) = default_val;
    }
    return arr;
}

/* typed_array_slice(arr, start, len): a fresh array holding a COPY of the
 * clamped range, never an alias of [arr].
 *
 * Bounds CLAMP, matching the interpreter (eval_builtins.ml) exactly, and never
 * fail:  s = max 0 (min start alen);  e = max s (min (s + len) alen).
 * So a negative start reads from 0, a start at/after the end or a
 * non-positive len gives an empty array, and a len running past the end
 * stops at the end. [s + len] is computed without overflow (the interpreter's
 * 63-bit ints wrap there; a huge len here simply means "to the end").
 *
 * RC contract: [arr] is BORROWED (borrow.ml's extern_borrow_table): this
 * function neither stores nor releases it, and the caller drops it after its
 * last use. Each copied element gets its own reference (march_incrc; a no-op
 * on a tagged immediate), since the slice owns its slots independently of
 * [arr], which may be freed first. */
void *march_typed_array_slice(void *arr, int64_t start, int64_t len) {
    int64_t alen = march_typed_array_length(arr);
    int64_t s = start < 0 ? 0 : (start > alen ? alen : start);
    int64_t avail = alen - s;                       /* >= 0 */
    int64_t n = len <= 0 ? 0 : (len > avail ? avail : len);
    void *out = typed_array_alloc(n);
    for (int64_t i = 0; i < n; i++) {
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + (s + i) * 8);
        march_incrc(elem);
        *(void **)((char *)out + TYPED_ARRAY_HDR_SIZE + i * 8) = elem;
    }
    return out;
}

/* RC contract: [f] arrives as ONE transferred (owned) reference — Perceus
 * inserts an EIncRC at the March call site iff the caller still needs [f]
 * afterward (confirmed via TIR: `inc_rc closure; NativeArray.map_int(a1,
 * closure)` when `closure` is called again later), meaning a last-use call
 * site transfers its only reference here with no extra protection.
 *
 * But [f]'s apply function is called ONCE PER ELEMENT here, and — since
 * lib/tir/perceus.ml's insert_apply_fn_clo_drop — a CAPTURING closure's
 * apply function releases $clo internally on every single call.  Without
 * the march_incrc below, element 0's call already frees [f] (if the
 * caller's reference was the only one) and every subsequent element calls
 * through freed memory: SIGABRT/SIGTRAP, reproduced by
 * test/native/native_arr_map_inline_capture.march.  march_incrc(f) before
 * each call balances that call's internal drop, and the final
 * march_decrc(f) releases the one reference this function was transferred
 * — net effect over the whole loop is identical to the pre-drop behaviour,
 * where calling never touched f's rc at all. */
void *march_typed_array_map(void *arr, void *f) {
    int64_t len = march_typed_array_length(arr);
    void *new_arr = typed_array_alloc(len);
    for (int64_t i = 0; i < len; i++) {
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
        march_incrc(f);
        march_clo_arg_retain(elem);   /* the array keeps its element */
        void *result = call_closure_1(f, elem);
        *(void **)((char *)new_arr + TYPED_ARRAY_HDR_SIZE + i * 8) = result;
    }
    march_decrc(f);
    return new_arr;
}

/* typed_array_filter(arr, mask): keep elements of arr where the parallel
 * TypedArray(Bool) mask is true.  Bool elements are tagged scalars:
 * true=(1<<1)|1=3, false=(0<<1)|1=1; raw >> 1 gives the actual boolean. */
void *march_typed_array_filter(void *arr, void *mask) {
    int64_t len  = march_typed_array_length(arr);
    int64_t mlen = march_typed_array_length(mask);
    if (len != mlen) {
        fprintf(stderr,
            "march: typed_array_filter: array length %lld != mask length %lld\n",
            (long long)len, (long long)mlen); exit(1);
    }
    int64_t body;
    if (__builtin_mul_overflow(len, (int64_t)8, &body)) {
        fputs("march: runtime error: array too large (filter overflow)\n", stderr); exit(1);
    }
    int64_t *temp = malloc((size_t)body);   /* slots, 8 bytes each */
    if (!temp && len > 0) { fputs("march: out of memory\n", stderr); exit(1); }
    int64_t count = 0;
    for (int64_t i = 0; i < len; i++) {
        void *on = *(void **)((char *)mask + TYPED_ARRAY_HDR_SIZE + i * 8);
        if (MR_SLOT_INT(on)) {
            void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
            march_incrc(elem);   /* [arr] keeps its element */
            temp[count++] = (int64_t)(uintptr_t)elem;
        }
    }
    void *new_arr = typed_array_alloc(count);
    memcpy((char *)new_arr + TYPED_ARRAY_HDR_SIZE, temp, (size_t)(count * 8));
    free(temp);
    return new_arr;
}

/* Release a fold's PREVIOUS accumulator when the closure did not. [prev] is
 * the accumulator just handed to the closure, [acc] the fold's INITIAL
 * accumulator.
 *
 * A closure call consumes its heap arguments (march_clo_arg_retain in
 * march_runtime.h), so a non-Float [prev] is the callee's to release or to
 * hand back as [result]; this loop owns nothing more, and may not even look
 * at it again: the callee may already have freed it. That is why the Float
 * test is taken BEFORE the call ([fold_acc_is_float], passed in as
 * [prev_is_float]) — reading [prev]'s tag afterwards is a use-after-free
 * (caught by ASAN on native_arr_fold_acc_leak_probe).
 *
 * A boxed Float is the exception: a closure callee never spends the caller's
 * reference to it. An apply fn with a Float param unboxes it in its prologue
 * and re-boxes any Float it returns; one whose param is erased (TVar) takes its
 * own reference first (march_clo_param_own), so even handing [prev] straight
 * back as [result] returns a second reference. A Float [prev] is therefore
 * still ours after the call, and released whether or not it is [result]. Until
 * 2026-09-30 this skipped prev == result, on the theory that the callee had
 * handed our own reference back; an erased callee that ignored [prev] freed it
 * instead (specs/progress/2026-09-30-native-float-arr-fold-unused-elem-double-free.md).
 *
 * [acc] used to be excluded here too, on the intuition that the fold's INITIAL
 * accumulator belongs to the caller. It does not: every one of these helpers
 * is classified in [extern_owned_builtins], so the caller TRANSFERS its
 * reference, and the call site's boxed-generic-param coercion
 * (Llvm_builtins.builtin_boxed_generic_params_tbl) makes that box FRESH at
 * every call -- `fold_float(a, 0.0, f)` emits a march_alloc_float whose only
 * owner is the call. Excluding it leaked exactly one box per call, independent
 * of length (4/16/64/256 elements all grew by the same amount over 2,000
 * calls), which is what gave the leak away as a boundary cost rather than a
 * per-element one. Dropping the exclusion makes the helper honour the owned
 * convention it is declared under. A zero-length fold never enters the loop,
 * so [acc] is handed straight back as [result] and the caller releases it
 * once. See
 * specs/todos/2026-09-16-native-float-arr-fold-leaks-two-boxes-per-call.md.
 *
 * Pinned by test/native/native_arr_fold_acc_leak_probe.march: the Float and
 * String accumulator legs (leak direction) and the identity + element-alias
 * legs (double-free direction). */
static inline int fold_acc_is_float(void *prev) {
    return IS_HEAP_PTR(prev) && ((march_hdr *)prev)->tag == MARCH_FLOAT_TAG;
}

static inline void fold_release_prev_acc(void *prev, int prev_is_float) {
    if (!prev_is_float) return;
    march_decrc(prev);
}

/* RC contract identical to march_typed_array_map above: [f] is one
 * transferred reference, called once per element, march_incrc before each
 * call balances that call's internal $clo drop, final march_decrc releases
 * the transferred reference. */
void *march_typed_array_fold(void *arr, void *acc, void *f) {
    int64_t len = march_typed_array_length(arr);
    void *result = acc;
    for (int64_t i = 0; i < len; i++) {
        void *elem = *(void **)((char *)arr + TYPED_ARRAY_HDR_SIZE + i * 8);
        void *prev = result;
        int prev_is_float = fold_acc_is_float(prev);
        march_incrc(f);
        /* Unlike every other fold helper here, [elem] is a pointer the ARRAY
         * owns (the int/i32/u8 helpers wire-tag an immediate; the f64/f32
         * helpers box a fresh one and release it themselves), and the call
         * consumes it, so the callee gets its own reference. That also makes
         * a closure that hands the element straight back (`fn (acc, x) -> x`)
         * return a reference this loop owns. */
        march_clo_arg_retain(elem);
        result = call_closure_2(f, prev, elem);
        fold_release_prev_acc(prev, prev_is_float);
    }
    march_decrc(f);
    return result;
}

/* ── Native int/float arrays ──────────────────────────────────────────── */
/* NATIVE_ARR_HDR / NATIVE_ELEM_* and the layout they describe are declared
 * once in march_runtime.h so march_extras.c can share them without a second
 * #define. */

static void *native_arr_alloc(int64_t len, int64_t elem_size, uint8_t kind) {
    if (len < 0) { fputs("march: native array: negative length\n", stderr); exit(1); }
    int64_t body;
    if (__builtin_mul_overflow(len, elem_size, &body) ||
        body > INT64_MAX - NATIVE_ARR_HDR) {
        fputs("march: native array: array too large\n", stderr); exit(1);
    }
    void *arr = MR_ALLOC_SCALAR(NATIVE_ARR_HDR + body);
    /* march_alloc returns 16-aligned memory and NATIVE_ARR_HDR is a multiple
     * of 16, so data is unconditionally 16-aligned — assert it so a future
     * allocator change fails loudly instead of faulting a vector load. */
    if (MR_VECTOR_ALIGN && (((uintptr_t)arr + NATIVE_ARR_HDR) & 15) != 0) {
        fputs("march: native array: misaligned allocation\n", stderr); exit(1);
    }
    ((march_hdr *)arr)->tag = MARCH_NATIVE_ARR_TAG;
    *(int64_t *)((char *)arr + 16) = len;
    /* Whole kind word: march_alloc does not zero, and only byte 24 carries
     * the kind -- bytes 25..31 are header padding nothing may read as
     * garbage.  The element body (NATIVE_ARR_HDR..) is the caller's to fill;
     * every *_alloc_raw consumer (the inline nmap loops, the SIMD set copy
     * path, Bytes->u8) writes all `len` elements. */
    *(int64_t *)((char *)arr + 24) = 0;
    *(uint8_t *)((char *)arr + 24) = kind;
    return arr;
}

/* Closure calling helpers (fn_ptr at field[0] = offset 16 from object).
 *
 * All March closures — including a bare `fn x -> ...` lambda — present the
 * uniform erased-ptr ABI documented at llvm_calls.ml's clo_wrap_define /
 * is_apply_fn: the fn pointer takes/returns `ptr`, with scalars (Int/Bool)
 * wire-tagged `(n<<1)|1` and Float args/returns boxed via
 * march_alloc_float/march_unbox_float. There is no native-typed variant to
 * call into — a closure is never compiled with a `double(void*,double)` or
 * raw `int64_t(void*,int64_t)` signature.
 *
 * Reinterpreting the fn pointer as such a native signature (the previous
 * implementation here) happened to limp along for ints, because a raw
 * untagged int64 and a tagged wire value both occupy one GPR-width slot at
 * the C ABI level — silently wrong for odd inputs/outputs, since the callee
 * unconditionally treats the low bit as the tag. For doubles it is not even
 * register-compatible: floats pass in FP/vector registers while the wire
 * ABI expects a boxed pointer in a GPR, so the argument and return value are
 * both total garbage — this is what crashed native_float_arr_map. */
static inline void *clo_apply_ptr(void *clo, void *arg) {
    void *(*fn)(void*, void*) = *(void *(**)(void*, void*))((char *)clo + 16);
    return fn(clo, arg);
}
static inline int64_t clo_call_int_int(void *clo, int64_t x) {
    void *wire_arg = MR_INT_SLOT(x);
    void *wire_ret = clo_apply_ptr(clo, wire_arg);
    return MR_SLOT_INT(wire_ret);
}
/* Float boxes cross the closure ABI owned by the caller both ways: the
 * callee takes its own reference to an argument box it keeps
 * (march_clo_param_own), and returns a box the caller owns. So the argument
 * box is released after the call and the returned box after it is read --
 * exactly what native_float_arr_fold does. Before 2026-10-06 neither was
 * released: two leaked boxes per element of every runtime Float/f32 map
 * (specs/progress/2026-10-06-nativearray-builtins-leak-their-argument.md).
 * An identity callback returns the argument box itself with its own extra
 * reference, so the two releases are still balanced. */
static inline double clo_call_dbl_dbl(void *clo, double x) {
    void *arg = march_alloc_float(x);
    void *wire_ret = clo_apply_ptr(clo, arg);
    double r = march_unbox_float(wire_ret);
    march_decrc(wire_ret);
    march_decrc(arg);
    return r;
}

/* Two-argument variants for native_{int,float}_arr_map2 (a genuine 2-param
 * March lambda, e.g. `fn (a, b) -> a + b`, compiles to a 3-param apply fn:
 * ($clo, a, b) -- confirmed via -emit-llvm, not a tuple-destructured
 * single param). Same wire-tagged/boxed ABI as the 1-arg helpers above. */
static inline void *clo_apply_ptr2(void *clo, void *arg1, void *arg2) {
    void *(*fn)(void*, void*, void*) = *(void *(**)(void*, void*, void*))((char *)clo + 16);
    return fn(clo, arg1, arg2);
}
static inline int64_t clo_call_int_int_int(void *clo, int64_t x, int64_t y) {
    void *wire_x = MR_INT_SLOT(x);
    void *wire_y = MR_INT_SLOT(y);
    void *wire_ret = clo_apply_ptr2(clo, wire_x, wire_y);
    return MR_SLOT_INT(wire_ret);
}
static inline double clo_call_dbl_dbl_dbl(void *clo, double x, double y) {
    void *ax = march_alloc_float(x);
    void *ay = march_alloc_float(y);
    void *wire_ret = clo_apply_ptr2(clo, ax, ay);
    double r = march_unbox_float(wire_ret);
    march_decrc(wire_ret);
    march_decrc(ax);
    march_decrc(ay);
    return r;
}

/* ── Stable sort of a List by a comparator: Array.sort_by, RRB.Vec.sort_by ──
 *
 * march_list_stable_sort_by(xs, le) and march_list_sort_by_int_key(xs, key) -- the
 * builtins behind Array.sort_by / sort_by_key and RRB.Vec.sort_by /
 * sort_by_key (specs/progress/2026-09-28-array-sort-by-stable.md).
 *
 * Contract, the same as List.sort_by's: le(a, b) true means a may come
 * before b, and the sort is stable for a `<=`-style le (a total preorder):
 * equal elements keep their input order. With a strict `<` the relative
 * order of equal elements is unspecified, as it is for List.sort_by.
 *
 * The list is BORROWED (march_decrc frees a cell shallowly, so consuming a
 * list here would mean walking it): the elements are read into a flat
 * buffer, sorted, and a fresh list is built holding one new reference to
 * each element. The closure is OWNED: one reference is taken per call (a
 * call consumes the closure it is given) and ours is released at the end,
 * as native_int_arr_map does. Elements are passed to the closure in their
 * wire form, exactly as a List cell holds them (tagged Int/Bool, boxed
 * Float, pointers), each with a reference of its own: a closure call owns
 * its arguments (see ssort_le_closure).
 *
 * The algorithm is an adaptive stable merge sort, chosen because every
 * comparison is a closure call, so comparisons dominate and merging is
 * close to the minimum number of them: natural runs (ascending, or strictly
 * descending and reversed -- reversing a strictly descending run is stable)
 * are found first, runs shorter than a minimum are extended by binary
 * insertion, then adjacent runs are merged bottom-up. Each merge first
 * skips the prefix of the left run and the suffix of the right run that are
 * already in place (binary search), then copies the SMALLER of the two
 * remaining parts to a scratch buffer and merges from the end that makes
 * the merge in place: an already sorted or reversed input costs n - 1
 * comparisons and no merge. This is the run detection, extension and
 * trimmed merge of driftsort / timsort; it omits driftsort's lazy
 * "unsorted chunk + stable quicksort" path, which trades extra comparisons
 * (cheap for Rust's inlined comparators, not for a closure call) for fewer
 * moves.
 *
 * list_sort_by_int_key calls the key closure ONCE per element (not once per
 * comparison), then sorts element indices by key with the same merge sort
 * and an inline `<=` on the keys, so equal keys keep input order. */
#define SSORT_DEFINE(NAME, E, LE)                                              \
static int64_t NAME##_upper(E const *v, int64_t n, E x, void *ctx) {           \
    int64_t lo = 0, hi = n;       /* first i with !LE(v[i], x) */              \
    while (lo < hi) {                                                          \
        int64_t mid = lo + (hi - lo) / 2;                                      \
        if (LE(ctx, v[mid], x)) lo = mid + 1; else hi = mid;                   \
    }                                                                          \
    return lo;                                                                 \
}                                                                              \
static int64_t NAME##_first_ge(E const *v, int64_t n, E x, void *ctx) {        \
    int64_t lo = 0, hi = n;       /* first i with LE(x, v[i]) */               \
    while (lo < hi) {                                                          \
        int64_t mid = lo + (hi - lo) / 2;                                      \
        if (LE(ctx, x, v[mid])) hi = mid; else lo = mid + 1;                   \
    }                                                                          \
    return lo;                                                                 \
}                                                                              \
static void NAME##_insert(E *v, int64_t sorted, int64_t n, void *ctx) {        \
    for (int64_t i = sorted; i < n; i++) {                                     \
        E x = v[i];                                                            \
        int64_t at = NAME##_upper(v, i, x, ctx);                               \
        memmove(v + at + 1, v + at, (size_t)(i - at) * sizeof(E));             \
        v[at] = x;                                                             \
    }                                                                          \
}                                                                              \
/* merge v[a..m) and v[m..b), both sorted; buf holds >= (b - a) / 2 + 1 */     \
static void NAME##_merge(E *v, int64_t a, int64_t m, int64_t b, E *buf,        \
                         void *ctx) {                                          \
    if (LE(ctx, v[m - 1], v[m])) return;          /* already in order */       \
    int64_t i = a + NAME##_upper(v + a, m - a, v[m], ctx);                     \
    int64_t j = m + NAME##_first_ge(v + m, b - m, v[m - 1], ctx);              \
    int64_t la = m - i, lb = j - m;                                            \
    if (la <= lb) {                                                            \
        memcpy(buf, v + i, (size_t)la * sizeof(E));                            \
        int64_t o = i, x = 0, y = m;                                           \
        while (x < la && y < j) {                                              \
            if (LE(ctx, buf[x], v[y])) v[o++] = buf[x++];                      \
            else v[o++] = v[y++];                                              \
        }                                                                      \
        memcpy(v + o, buf + x, (size_t)(la - x) * sizeof(E));                  \
    } else {                                                                   \
        memcpy(buf, v + m, (size_t)lb * sizeof(E));                            \
        int64_t o = j, x = m, y = lb;                                          \
        while (x > i && y > 0) {                                               \
            if (LE(ctx, v[x - 1], buf[y - 1])) v[--o] = buf[--y];              \
            else v[--o] = v[--x];                                              \
        }                                                                      \
        memcpy(v + o - y, buf, (size_t)y * sizeof(E));                         \
    }                                                                          \
}                                                                              \
static int NAME##_sort(E *v, int64_t n, void *ctx) {                           \
    if (n < 2) return 1;                                                       \
    const int64_t minrun = 16;                                                 \
    int64_t cap = 64, r = 0;                                                   \
    int64_t *st = (int64_t *)malloc((size_t)cap * sizeof(int64_t));            \
    if (!st) return 0;                                                         \
    for (int64_t i = 0; i < n;) {                                              \
        int64_t j = i + 1;                                                     \
        if (j < n && !LE(ctx, v[i], v[j])) {                                   \
            while (j < n && !LE(ctx, v[j - 1], v[j])) j++;                     \
            for (int64_t lo = i, hi = j - 1; lo < hi; lo++, hi--) {            \
                E t = v[lo]; v[lo] = v[hi]; v[hi] = t;                         \
            }                                                                  \
        } else {                                                               \
            while (j < n && LE(ctx, v[j - 1], v[j])) j++;                      \
        }                                                                      \
        if (j - i < minrun && j < n) {                                         \
            int64_t e = i + minrun < n ? i + minrun : n;                       \
            NAME##_insert(v + i, j - i, e - i, ctx);                           \
            j = e;                                                             \
        }                                                                      \
        if (r + 2 > cap) {                                                     \
            cap *= 2;                                                          \
            int64_t *ns = (int64_t *)MR_REALLOC(st, (size_t)(cap / 2) * sizeof(int64_t), (size_t)cap * sizeof(int64_t)); \
            if (!ns) { free(st); return 0; }                                   \
            st = ns;                                                           \
        }                                                                      \
        st[r++] = i;                                                           \
        i = j;                                                                 \
    }                                                                          \
    if (r > 1) {                                                               \
        E *buf = (E *)malloc((size_t)(n / 2 + 1) * sizeof(E));                 \
        if (!buf) { free(st); return 0; }                                      \
        st[r] = n;                                                             \
        while (r > 1) {                                                        \
            int64_t w = 0;                                                     \
            for (int64_t k = 0; k < r; k += 2) {                               \
                if (k + 1 < r) NAME##_merge(v, st[k], st[k + 1], st[k + 2], buf, ctx); \
                st[w++] = st[k];                                               \
            }                                                                  \
            st[w] = n; r = w;                                                  \
        }                                                                      \
        free(buf);                                                             \
    }                                                                          \
    free(st);                                                                  \
    return 1;                                                                  \
}

/* Every closure call transfers a reference to the closure AND to each
 * argument: an apply function's parameters are all owned (Borrow pins them;
 * see Clo_flags), so a comparator that destructures a tuple releases it. The
 * list cells still hold the elements, so each call gets fresh references. */
static inline int ssort_le_closure(void *clo, void *a, void *b) {
    march_incrc(clo);
    march_incrc(a);
    march_incrc(b);
    return MR_SLOT_INT(clo_apply_ptr2(clo, a, b)) != 0;
}
#define SSORT_LE_CLO(ctx, a, b) ssort_le_closure((ctx), (a), (b))
#define SSORT_LE_KEY(ctx, a, b) (((const int64_t *)(ctx))[a] <= ((const int64_t *)(ctx))[b])
SSORT_DEFINE(ssort_clo, void *, SSORT_LE_CLO)
SSORT_DEFINE(ssort_key, int64_t, SSORT_LE_KEY)

static int64_t ssort_list_len(void *lst) {
    int64_t n = 0;
    for (void *c = lst; *(int32_t *)((char *)c + 8) == 1; c = *(void **)((char *)c + 24)) n++;
    return n;
}

static void ssort_oom(const char *who) {
    fprintf(stderr, "march: %s: out of memory\n", who);
    exit(1);
}

/* Build a fresh list of v[0..n) (one new reference per element). */
static void *ssort_build_list(void **v, int64_t n) {
    void *lst = make_nil();
    for (int64_t i = n; i-- > 0;) {
        march_incrc(v[i]);
        lst = make_cons(v[i], lst);
    }
    return lst;
}

void *march_list_stable_sort_by(void *lst, void *le) {
    int64_t n = ssort_list_len(lst);
    void **v = (void **)malloc((size_t)(n > 0 ? n : 1) * sizeof(void *));
    if (!v) ssort_oom("list_stable_sort_by");
    int64_t i = 0;
    for (void *c = lst; i < n; c = *(void **)((char *)c + 24)) v[i++] = *(void **)((char *)c + 16);
    if (!ssort_clo_sort(v, n, le)) ssort_oom("list_stable_sort_by");
    void *out = ssort_build_list(v, n);
    free(v);
    march_decrc(le);
    return out;
}

void *march_list_sort_by_int_key(void *lst, void *key) {
    int64_t n = ssort_list_len(lst);
    size_t sz = (size_t)(n > 0 ? n : 1);
    void **v = (void **)malloc(sz * sizeof(void *));
    int64_t *keys = (int64_t *)malloc(sz * sizeof(int64_t));
    int64_t *idx = (int64_t *)malloc(sz * sizeof(int64_t));
    if (!v || !keys || !idx) ssort_oom("list_sort_by_int_key");
    int64_t i = 0;
    for (void *c = lst; i < n; c = *(void **)((char *)c + 24), i++) {
        v[i] = *(void **)((char *)c + 16);
        march_incrc(key);
        march_incrc(v[i]);          /* the call owns its argument */
        keys[i] = MR_SLOT_INT(clo_apply_ptr(key, v[i]));
        idx[i] = i;
    }
    if (!ssort_key_sort(idx, n, keys)) ssort_oom("list_sort_by_int_key");
    void *out = make_nil();
    for (int64_t k = n; k-- > 0;) {
        march_incrc(v[idx[k]]);
        out = make_cons(v[idx[k]], out);
    }
    free(v); free(keys); free(idx);
    march_decrc(key);
    return out;
}

/* Uninitialized allocation for llvm_emit's inline map loop (native_map_inline.ml):
 * every slot is written by the loop before any read, so leaving them
 * uninitialized (unlike native_int_arr_make/native_float_arr_make, which
 * fill with a default) is safe and avoids a redundant full pass. */
void *native_int_arr_alloc_raw(int64_t len) { return native_arr_alloc(len, 8, NATIVE_ELEM_I64); }
void *native_float_arr_alloc_raw(int64_t len) { return native_arr_alloc(len, 8, NATIVE_ELEM_F64); }

void *native_int_arr_make(int64_t len, int64_t def) {
    void *arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++)
        *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8) = def;
    return arr;
}

/* Index bounds check for the NativeArray element accessors.
 *
 * Every native_*_arr_get/_set used to be a raw load/store at
 * `arr + NATIVE_ARR_HDR + i * sizeof(elem)` with no range test, so an
 * out-of-range index from SAFE March code read or wrote arbitrary heap
 * memory — `_set` worst of all, since both its FBIP in-place path and its
 * copy path stored at the unchecked offset. stdlib/native_array.march has
 * always documented "Panics if out of bounds" and the interpreter has always
 * honoured it (lib/eval/eval.ml), so this was an interp/compiled divergence
 * as well as a memory-safety hole — and one the oracle sweep could not see,
 * because it only compares programs that stay in range.
 *
 * `fn` names the accessor so the message pins WHICH one tripped, and the
 * "<fn>: index N out of bounds (len=M)" tail is byte-identical to the
 * interpreter's wording; test/native/native_arr_bounds_panic.march asserts
 * that substring for all ten accessors, so the two backends cannot drift.
 * The "march: runtime error: " prefix matches the other compiled bounds
 * panics (typed_array_check_bounds, march_simd_bounds_panic) rather than the
 * interpreter's bare form — see simd_bounds_panic.march's note that the two
 * backends deliberately differ in prefix only.
 *
 * Length lives at byte offset 16 for every native array width, which is what
 * the per-width native_*_arr_length accessors read.
 *
 * Scope: the USER-FACING accessors only. The inline map/fold fast paths
 * (llvm_emit's $mapfast$ / nmap_body clones, and the *_fold bodies here)
 * generate their own indices from a length they just read, so they are in
 * range by construction; checking them would add a branch per element to
 * exactly the loops NativeArray exists to make fast. */
static void native_arr_check_bounds(const char *fn, int64_t i, int64_t len) {
    if (i < 0 || i >= len) {
        fprintf(stderr,
            "march: runtime error: %s: index %lld out of bounds (len=%lld)\n",
            fn, (long long)i, (long long)len);
        exit(1);
    }
}

int64_t native_int_arr_length(void *arr) {
    return *(int64_t *)((char *)arr + 16);
}

int64_t native_int_arr_get(void *arr, int64_t i) {
    native_arr_check_bounds("native_int_arr_get", i, native_int_arr_length(arr));
    return *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
}

/* FBIP in-place update at unique ownership.
 *
 * [arr] is passed under the owned/consumed convention — native_int_arr_set is
 * absent from borrow.ml's extern_borrow_table, so Perceus transfers one
 * reference into this call and emits no dec_rc after it. This function
 * therefore owns exactly one reference to [arr] and is responsible for
 * releasing it.
 *
 * When that reference is the ONLY one (march_rc_is_unique: an acquire load of
 * ->rc reading 1, the same unique-ownership predicate LLVM-generated FBIP
 * `reuse … as …` uses; acquire so that a reference another thread dropped a
 * moment ago has its last reads ordered before our write, see the helper's
 * comment in march_runtime.h), we mutate the backing array in place and hand
 * our reference straight to the result: O(1), no allocation, no copy, no free.
 * That is what keeps a threaded-forward set_int accumulator flat in RSS
 * instead of leaking (or churning) a fresh 8-element copy on every call.
 *
 * When the array is SHARED (rc > 1) an alias may still observe it, so
 * copy-on-write MUST be preserved: allocate a fresh array, copy, write the new
 * value, then release our owned reference (march_decrc drops our count; the
 * alias keeps its own). The rc == 1 gate also excludes interned/immortal
 * arrays (rc >= MARCH_RC_IMMORTAL), which are never mutated in place. */
void *native_int_arr_set(void *arr, int64_t i, int64_t val) {
    native_arr_check_bounds("native_int_arr_set", i, native_int_arr_length(arr));
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8) = val;
        return arr;
    }
    int64_t len = native_int_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR, (size_t)(len * 8));
    *(int64_t *)((char *)new_arr + NATIVE_ARR_HDR + i * 8) = val;
    march_decrc(arr);
    return new_arr;
}

int64_t native_int_arr_sum(void *arr) {
    int64_t len = native_int_arr_length(arr), s = 0;
    for (int64_t i = 0; i < len; i++)
        s += *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
    return s;
}

/* Caller (DataFrame.col_native_min_max) guarantees len >= 1; empty arrays
 * never reach this loop. */
int64_t native_int_arr_min(void *arr) {
    int64_t len = native_int_arr_length(arr);
    int64_t m = *(int64_t *)((char *)arr + NATIVE_ARR_HDR);
    for (int64_t i = 1; i < len; i++) {
        int64_t v = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        if (v < m) m = v;
    }
    return m;
}

int64_t native_int_arr_max(void *arr) {
    int64_t len = native_int_arr_length(arr);
    int64_t m = *(int64_t *)((char *)arr + NATIVE_ARR_HDR);
    for (int64_t i = 1; i < len; i++) {
        int64_t v = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        if (v > m) m = v;
    }
    return m;
}

/* ── NativeArray.sort_int: in-place ipnsort-style sort ──────────────────────
 *
 * Design + measurements: specs/progress/2026-09-25-native-array-sort-narrow-widths.md
 * (5-30x libc qsort at n=5M on 7 of 8 input patterns; harness is
 * bench/c/native_sort_bench.c, which verifies every variant against qsort).
 *
 * Unstable, in place, no scratch allocation. Stability is unobservable for
 * bare i64 elements, which is what makes the unstable design free here.
 *
 * Four pieces carry the speed, and each has a regression test that goes red
 * when it is removed (test/native/native_arr_sort.march):
 *   1. a top-level full-run scan      — sorted/reversed input in O(n)
 *   2. equal-partition on a repeated pivot — low-cardinality input in O(n·log k)
 *   3. branchless Lomuto partitioning — clang emits csel, no branch misses
 *   4. an 8-element sorting network   — the small-sort base case
 * Plus a heapsort fallback at depth 2·log2(n) for the O(n log n) bound.
 */

/* The core is written once, as NSORT_DEFINE_CORE(W, T) below, and
 * instantiated for i64 (sort_int, and sort_float on 64-bit totalOrder keys)
 * and i32 (sort_i32, and sort_f32 on 32-bit totalOrder keys). Every helper is
 * suffixed with its width: nsort_heap_i64, nsort_net8_i32, ... The width-free
 * pieces (the xorshift rng and the depth-limit test hook) are shared. u8 does
 * not use the core at all: it is a counting sort (native_u8_arr_sort).
 *
 * Notes on the pieces, since comments inside a multi-line #define are awkward:
 *
 * NSORT_CSWAP_T — branchless compare-exchange. Written as a select on both
 *   slots so clang emits two csel and no branch; an `if (a > b) swap` here
 *   measured slower.
 *
 * nsort_swap_W — parameters are deliberately not named `a`/`b`:
 *   scripts/check-actor-rc-stores.sh is a grep-level guard that treats
 *   `*a = ...` as a refcount store, because an actor alias named `a` is
 *   declared elsewhere in this file.
 *
 * nsort_net8_W — optimal 19-comparator sorting network for 8 elements
 *   (Knuth 5.3.4). Verified by the 0-1 principle (256 cases) in
 *   bench/c/native_sort_bench.c.
 *
 * nsort_small_W — the n <= 32 base case, Rust's small_sort_network layout
 *   (core::slice::sort::shared::smallsort): below 18 elements one region,
 *   otherwise each half is a region; nsort_region_W presorts a region's first
 *   13 / 9 / 8 elements with an optimal network (nsort_net13_W, 45
 *   comparators; nsort_net9_W, 25; nsort_net8_W, 19 -- the last is not in
 *   Rust, whose 8-element region is plain insertion and measured 5.9x slower
 *   than net8 at n = 8) and extends it by insertion; the two halves are then
 *   merged branchlessly from both ends at once into a 32-slot stack buffer
 *   and copied back. Below 8 it is plain insertion. Replaced "net8 on every
 *   aligned block, then one insertion pass" on 2026-09-28: 2.1x faster summed
 *   over n = 2..32 on random input, and 0.74-0.80x of the old time for a
 *   whole random sort at n = 1k / 100k / 5M, with no ordered pattern slower
 *   (bench/c/native_sort_bench.c `small` and default modes; numbers in
 *   specs/progress/2026-09-28-native-sort-rust-small-sort-network.md).
 *   net9 and net13 are verified by the 0-1 principle (512 and 8192 inputs),
 *   and the whole routine by every 0/1 input for n <= 22, in that harness.
 *
 * nsort_pivot_W — pseudo-median of 9 at stride n/8 for n >= 64, median of 3
 *   below.
 *
 * nsort_part_lt_W / nsort_part_le_W — branchless Lomuto. Both slots are
 *   written unconditionally and only the output cursor advances
 *   conditionally, so there is no data-dependent branch in the loop.
 *   Elements satisfying the predicate land in v[0..ret). Do not "simplify"
 *   these into `if (pred) swap`: that reintroduces exactly the branch
 *   misprediction this shape exists to avoid, and measured ~3x slower on
 *   random input.
 *
 * nsort_break_patterns_W — pattern-breaking (pdqsort). Fixed-stride pivot
 *   sampling is defeated by periodic input: when the period divides the
 *   stride, all nine samples read the same value, every pivot is the segment
 *   minimum, and the depth limit dumps the whole array into heapsort.
 *   Measured on `i % 1000` at n=5M: 337ms without this, 38-97ms with it.
 *   Only runs on a partition that actually came out lopsided, so balanced
 *   input never pays for it. The seed is derived from the length rather than
 *   from a clock, so a given input always takes the same path; a
 *   non-reproducible sort is miserable to debug.
 *
 * nsort_rec_W — [ancestor], when non-NULL, points at a pivot that every
 *   element of [v] is known to be >= . If the newly chosen pivot is not
 *   greater than it, the two are equal, and so is every element <= the new
 *   pivot: partition those out and drop them from consideration entirely.
 *   This is what turns a low-cardinality array from O(n log n) into roughly
 *   O(n log k). Recurse left, loop right; depth is bounded by [limit], so the
 *   recursion cannot outrun the stack even on an adversarial input.
 *
 * nsort_W — the entry. Top-level full-run scan first: a wholly sorted or
 *   wholly descending array is finished in one pass. Only at the top level,
 *   as ipnsort does; checking every segment costs more than it saves. Then,
 *   for n >= 1024, two presorted shapes the quicksort handles badly (added
 *   2026-09-28, specs/progress/2026-09-28-native-sort-natural-run-merging.md):
 *     - two runs (the rest after the first run is one more run, ascending or
 *       strictly descending, e.g. organ-pipe input): nsort_merge2_W merges
 *       them in place after trimming the prefix/suffix already in position,
 *       with a malloc'd buffer the size of the smaller trimmed run (<= n/2);
 *     - nearly sorted (at most 4 descents among the first 64 elements):
 *       nsort_outliers_W streams the array once, keeping a sorted main
 *       sequence compacted in place and moving the elements that break it --
 *       evicting up to 8 kept elements when a later one shows they were the
 *       misfits -- into a buffer of at most n/16; it gives up (returns 0) as
 *       soon as the outlier rate passes 1/16 after 256 elements, putting the
 *       moved elements back into the exactly-sized gap they left, so the
 *       array is still a permutation of the input. On success the outliers
 *       are sorted (by nsort_W) and merged back from the end in O(n).
 *   Either step falls through to the quicksort if its allocation fails.
 *   Measured in bench/c/native_sort_bench.c `pre` against the plain core:
 *   nearly-sorted 0.14-0.20x, organ 0.19-0.32x from n = 10k to 5M, every
 *   other pattern 0.97-1.02x at n = 256..5M. The depth limit is
 *   2*floor(log2 n), unless the MARCH_TEST_NSORT_DEPTH_LIMIT
 *   hook (nsort_forced_limit) overrides it, which every width honours. */

static inline uint64_t nsort_rng(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    *s = x;
    return x;
}

/* Test hook: MARCH_TEST_NSORT_DEPTH_LIMIT=<k> replaces the 2·log2(n) depth
 * limit with k, so k = 0 sends every segment above the small-sort cutoff
 * straight to nsort_heap_W. That is the only way to exercise the heapsort
 * fallback directly: the pattern-breaking step makes it practically
 * unreachable from any input. test/dune runs native_arr_sort and
 * native_arr_sort_narrow a second time with this set to 0 and diffs against
 * the same golden. Read once; the benign race on first use stores the same
 * value from every thread. */
static int nsort_forced_limit(void) {
    static int cached = -2;             /* -2 unread, -1 unset, else the limit */
    int c = __atomic_load_n(&cached, __ATOMIC_RELAXED);
    if (c == -2) {
        const char *e = getenv("MARCH_TEST_NSORT_DEPTH_LIMIT");
        c = (e && e[0]) ? atoi(e) : -1;
        if (c < -1) c = -1;
        __atomic_store_n(&cached, c, __ATOMIC_RELAXED);
    }
    return c;
}

#define NSORT_CSWAP_T(T, i, j)                                                 \
    do {                                                                       \
        T _x = v[i], _y = v[j];                                                \
        int _lt = _y < _x;                                                     \
        v[i] = _lt ? _y : _x;                                                  \
        v[j] = _lt ? _x : _y;                                                  \
    } while (0)

#define NSORT_DEFINE_CORE(W, T)                                                \
static inline void nsort_swap_##W(T *lhs, T *rhs) {                            \
    T t = *lhs; *lhs = *rhs; *rhs = t;                                         \
}                                                                              \
                                                                               \
static inline void nsort_net8_##W(T *v) {                                      \
    NSORT_CSWAP_T(T, 0, 2); NSORT_CSWAP_T(T, 1, 3);                            \
    NSORT_CSWAP_T(T, 4, 6); NSORT_CSWAP_T(T, 5, 7);                            \
    NSORT_CSWAP_T(T, 0, 4); NSORT_CSWAP_T(T, 1, 5);                            \
    NSORT_CSWAP_T(T, 2, 6); NSORT_CSWAP_T(T, 3, 7);                            \
    NSORT_CSWAP_T(T, 0, 1); NSORT_CSWAP_T(T, 2, 3);                            \
    NSORT_CSWAP_T(T, 4, 5); NSORT_CSWAP_T(T, 6, 7);                            \
    NSORT_CSWAP_T(T, 2, 4); NSORT_CSWAP_T(T, 3, 5);                            \
    NSORT_CSWAP_T(T, 1, 4); NSORT_CSWAP_T(T, 3, 6);                            \
    NSORT_CSWAP_T(T, 1, 2); NSORT_CSWAP_T(T, 3, 4); NSORT_CSWAP_T(T, 5, 6);    \
}                                                                              \
                                                                               \
static void nsort_insertion_##W(T *v, int64_t n) {                             \
    for (int64_t i = 1; i < n; i++) {                                          \
        T x = v[i]; int64_t j = i;                                             \
        while (j > 0 && v[j - 1] > x) { v[j] = v[j - 1]; j--; }                \
        v[j] = x;                                                              \
    }                                                                          \
}                                                                              \
                                                                               \
static inline void nsort_net9_##W(T *v) {                                      \
    NSORT_CSWAP_T(T, 0, 3); NSORT_CSWAP_T(T, 1, 7);                            \
    NSORT_CSWAP_T(T, 2, 5); NSORT_CSWAP_T(T, 4, 8);                            \
    NSORT_CSWAP_T(T, 0, 7); NSORT_CSWAP_T(T, 2, 4);                            \
    NSORT_CSWAP_T(T, 3, 8); NSORT_CSWAP_T(T, 5, 6);                            \
    NSORT_CSWAP_T(T, 0, 2); NSORT_CSWAP_T(T, 1, 3);                            \
    NSORT_CSWAP_T(T, 4, 5); NSORT_CSWAP_T(T, 7, 8);                            \
    NSORT_CSWAP_T(T, 1, 4); NSORT_CSWAP_T(T, 3, 6); NSORT_CSWAP_T(T, 5, 7);    \
    NSORT_CSWAP_T(T, 0, 1); NSORT_CSWAP_T(T, 2, 4);                            \
    NSORT_CSWAP_T(T, 3, 5); NSORT_CSWAP_T(T, 6, 8);                            \
    NSORT_CSWAP_T(T, 2, 3); NSORT_CSWAP_T(T, 4, 5); NSORT_CSWAP_T(T, 6, 7);    \
    NSORT_CSWAP_T(T, 1, 2); NSORT_CSWAP_T(T, 3, 4); NSORT_CSWAP_T(T, 5, 6);    \
}                                                                              \
                                                                               \
static inline void nsort_net13_##W(T *v) {                                     \
    NSORT_CSWAP_T(T, 0, 12); NSORT_CSWAP_T(T, 1, 10); NSORT_CSWAP_T(T, 2, 9);  \
    NSORT_CSWAP_T(T, 3, 7);  NSORT_CSWAP_T(T, 5, 11); NSORT_CSWAP_T(T, 6, 8);  \
    NSORT_CSWAP_T(T, 1, 6);  NSORT_CSWAP_T(T, 2, 3);  NSORT_CSWAP_T(T, 4, 11); \
    NSORT_CSWAP_T(T, 7, 9);  NSORT_CSWAP_T(T, 8, 10);                          \
    NSORT_CSWAP_T(T, 0, 4);  NSORT_CSWAP_T(T, 1, 2);  NSORT_CSWAP_T(T, 3, 6);  \
    NSORT_CSWAP_T(T, 7, 8);  NSORT_CSWAP_T(T, 9, 10); NSORT_CSWAP_T(T, 11, 12);\
    NSORT_CSWAP_T(T, 4, 6);  NSORT_CSWAP_T(T, 5, 9);  NSORT_CSWAP_T(T, 8, 11); \
    NSORT_CSWAP_T(T, 10, 12);                                                  \
    NSORT_CSWAP_T(T, 0, 5);  NSORT_CSWAP_T(T, 3, 8);  NSORT_CSWAP_T(T, 4, 7);  \
    NSORT_CSWAP_T(T, 6, 11); NSORT_CSWAP_T(T, 9, 10);                          \
    NSORT_CSWAP_T(T, 0, 1);  NSORT_CSWAP_T(T, 2, 5);  NSORT_CSWAP_T(T, 6, 9);  \
    NSORT_CSWAP_T(T, 7, 8);  NSORT_CSWAP_T(T, 10, 11);                         \
    NSORT_CSWAP_T(T, 1, 3);  NSORT_CSWAP_T(T, 2, 4);  NSORT_CSWAP_T(T, 5, 6);  \
    NSORT_CSWAP_T(T, 9, 10);                                                   \
    NSORT_CSWAP_T(T, 1, 2);  NSORT_CSWAP_T(T, 3, 4);  NSORT_CSWAP_T(T, 5, 7);  \
    NSORT_CSWAP_T(T, 6, 8);                                                    \
    NSORT_CSWAP_T(T, 2, 3);  NSORT_CSWAP_T(T, 4, 5);  NSORT_CSWAP_T(T, 6, 7);  \
    NSORT_CSWAP_T(T, 8, 9);                                                    \
    NSORT_CSWAP_T(T, 3, 4);  NSORT_CSWAP_T(T, 5, 6);                           \
}                                                                              \
                                                                               \
static inline void nsort_region_##W(T *v, int64_t n) {                         \
    int64_t pre = 1;                                                           \
    if (n >= 13)     { nsort_net13_##W(v); pre = 13; }                         \
    else if (n >= 9) { nsort_net9_##W(v);  pre = 9;  }                         \
    else if (n >= 8) { nsort_net8_##W(v);  pre = 8;  }                         \
    for (int64_t i = pre; i < n; i++) {                                        \
        T x = v[i]; int64_t j = i;                                             \
        while (j > 0 && v[j - 1] > x) { v[j] = v[j - 1]; j--; }                \
        v[j] = x;                                                              \
    }                                                                          \
}                                                                              \
                                                                               \
static void nsort_small_##W(T *v, int64_t n) {                                 \
    if (n < 8) { nsort_insertion_##W(v, n); return; }                          \
    if (n < 18) { nsort_region_##W(v, n); return; }                            \
    int64_t half = n / 2;                                                      \
    nsort_region_##W(v, half);                                                 \
    nsort_region_##W(v + half, n - half);                                      \
    T buf[32];                                                                 \
    const T *l = v, *r = v + half, *lr = v + half - 1, *rr = v + n - 1;        \
    T *out = buf, *out_rev = buf + n - 1;                                      \
    for (int64_t i = 0; i < half; i++) {                                       \
        int take_l = !(*r < *l);                                               \
        *out++ = take_l ? *l : *r;                                             \
        l += take_l; r += !take_l;                                             \
        int take_lr = *rr < *lr;                                               \
        *out_rev-- = take_lr ? *lr : *rr;                                      \
        lr -= take_lr; rr -= !take_lr;                                         \
    }                                                                          \
    if (n & 1) *out = (l <= lr) ? *l : *r;                                     \
    memcpy(v, buf, (size_t)n * sizeof(T));                                     \
}                                                                              \
                                                                               \
static void nsort_heap_##W(T *v, int64_t n) {                                  \
    for (int64_t start = n / 2; start-- > 0;) {                                \
        int64_t root = start;                                                  \
        for (;;) {                                                             \
            int64_t child = 2 * root + 1;                                      \
            if (child >= n) break;                                             \
            if (child + 1 < n && v[child] < v[child + 1]) child++;             \
            if (v[root] >= v[child]) break;                                    \
            nsort_swap_##W(&v[root], &v[child]);                               \
            root = child;                                                      \
        }                                                                      \
    }                                                                          \
    for (int64_t end = n; end-- > 1;) {                                        \
        nsort_swap_##W(&v[0], &v[end]);                                        \
        int64_t root = 0;                                                      \
        for (;;) {                                                             \
            int64_t child = 2 * root + 1;                                      \
            if (child >= end) break;                                           \
            if (child + 1 < end && v[child] < v[child + 1]) child++;           \
            if (v[root] >= v[child]) break;                                    \
            nsort_swap_##W(&v[root], &v[child]);                               \
            root = child;                                                      \
        }                                                                      \
    }                                                                          \
}                                                                              \
                                                                               \
static inline int64_t nsort_median3_##W(const T *v, int64_t i0, int64_t i1,    \
                                        int64_t i2) {                          \
    int ab = v[i0] < v[i1], ac = v[i0] < v[i2], bc = v[i1] < v[i2];            \
    if (ab == bc) return i1;                                                   \
    if (ab == ac) return i2;                                                   \
    return i0;                                                                 \
}                                                                              \
                                                                               \
static int64_t nsort_pivot_##W(const T *v, int64_t n) {                        \
    if (n >= 64) {                                                             \
        int64_t s = n / 8;                                                     \
        int64_t p0 = nsort_median3_##W(v, 0, s, 2 * s);                        \
        int64_t p1 = nsort_median3_##W(v, 3 * s, 4 * s, 5 * s);                \
        int64_t p2 = nsort_median3_##W(v, 6 * s, 7 * s, n - 1);                \
        return nsort_median3_##W(v, p0, p1, p2);                               \
    }                                                                          \
    return nsort_median3_##W(v, 0, n / 2, n - 1);                              \
}                                                                              \
                                                                               \
static int64_t nsort_part_lt_##W(T *v, int64_t n, T pivot) {                   \
    int64_t j = 0;                                                             \
    for (int64_t i = 0; i < n; i++) {                                          \
        T x = v[i], y = v[j];                                                  \
        v[i] = y; v[j] = x;                                                    \
        j += (x < pivot);                                                      \
    }                                                                          \
    return j;                                                                  \
}                                                                              \
                                                                               \
static int64_t nsort_part_le_##W(T *v, int64_t n, T pivot) {                   \
    int64_t j = 0;                                                             \
    for (int64_t i = 0; i < n; i++) {                                          \
        T x = v[i], y = v[j];                                                  \
        v[i] = y; v[j] = x;                                                    \
        j += (x <= pivot);                                                     \
    }                                                                          \
    return j;                                                                  \
}                                                                              \
                                                                               \
static void nsort_break_patterns_##W(T *v, int64_t n, uint64_t *seed) {        \
    if (n < 8) return;                                                         \
    int64_t q = n / 4;                                                         \
    nsort_swap_##W(&v[0],     &v[nsort_rng(seed) % (uint64_t)n]);              \
    nsort_swap_##W(&v[q],     &v[nsort_rng(seed) % (uint64_t)n]);              \
    nsort_swap_##W(&v[2 * q], &v[nsort_rng(seed) % (uint64_t)n]);              \
    nsort_swap_##W(&v[n - 1], &v[nsort_rng(seed) % (uint64_t)n]);              \
}                                                                              \
                                                                               \
static void nsort_rec_##W(T *v, int64_t n, const T *ancestor,                  \
                          int limit, uint64_t *seed) {                         \
    for (;;) {                                                                 \
        if (n <= 32) { nsort_small_##W(v, n); return; }                        \
        if (limit == 0) { nsort_heap_##W(v, n); return; }                      \
        limit--;                                                               \
                                                                               \
        int64_t pi = nsort_pivot_##W(v, n);                                    \
        T pivot = v[pi];                                                       \
                                                                               \
        if (ancestor != NULL && !(*ancestor < pivot)) {                        \
            int64_t eq = nsort_part_le_##W(v, n, pivot);                       \
            v += eq; n -= eq; ancestor = NULL;                                 \
            continue;                                                          \
        }                                                                      \
                                                                               \
        nsort_swap_##W(&v[0], &v[pi]);                                         \
        int64_t lt = nsort_part_lt_##W(v + 1, n - 1, pivot);                   \
        nsort_swap_##W(&v[0], &v[lt]);  /* pivot comes to rest at v[lt] */     \
                                                                               \
        int64_t rn = n - 1 - lt;                                               \
        if (lt < n / 8 || rn < n / 8) {                                        \
            nsort_break_patterns_##W(v, lt, seed);                             \
            nsort_break_patterns_##W(v + lt + 1, rn, seed);                    \
        }                                                                      \
                                                                               \
        nsort_rec_##W(v, lt, ancestor, limit, seed);                           \
        ancestor = &v[lt];                                                     \
        v += lt + 1; n -= lt + 1;                                              \
    }                                                                          \
}                                                                              \
                                                                               \
static void nsort_##W(T *v, int64_t n);                                        \
                                                                               \
static int64_t nsort_upper_##W(const T *v, int64_t n, T x) {                   \
    int64_t lo = 0, hi = n;                                                    \
    while (lo < hi) {                                                          \
        int64_t mid = lo + (hi - lo) / 2;                                      \
        if (!(x < v[mid])) lo = mid + 1; else hi = mid;                        \
    }                                                                          \
    return lo;                                                                 \
}                                                                              \
                                                                               \
static int64_t nsort_lower_##W(const T *v, int64_t n, T x) {                   \
    int64_t lo = 0, hi = n;                                                    \
    while (lo < hi) {                                                          \
        int64_t mid = lo + (hi - lo) / 2;                                      \
        if (v[mid] < x) lo = mid + 1; else hi = mid;                           \
    }                                                                          \
    return lo;                                                                 \
}                                                                              \
                                                                               \
static int nsort_merge2_##W(T *v, int64_t m, int64_t n) {                      \
    int64_t i = nsort_upper_##W(v, m, v[m]);                                   \
    int64_t j = m + nsort_lower_##W(v + m, n - m, v[m - 1]);                   \
    int64_t la = m - i, lb = j - m;                                            \
    if (la == 0 || lb == 0) return 1;                                          \
    if (la <= lb) {                                                            \
        T *buf = (T *)malloc((size_t)la * sizeof(T));                          \
        if (!buf) return 0;                                                    \
        memcpy(buf, v + i, (size_t)la * sizeof(T));                            \
        int64_t o = i, x = 0, y = m;                                           \
        while (x < la && y < j) {                                              \
            int take_y = v[y] < buf[x];                                        \
            v[o++] = take_y ? v[y] : buf[x];                                   \
            y += take_y; x += !take_y;                                         \
        }                                                                      \
        memcpy(v + o, buf + x, (size_t)(la - x) * sizeof(T));                  \
        free(buf);                                                             \
    } else {                                                                   \
        T *buf = (T *)malloc((size_t)lb * sizeof(T));                          \
        if (!buf) return 0;                                                    \
        memcpy(buf, v + m, (size_t)lb * sizeof(T));                            \
        int64_t o = j, x = m, y = lb;                                          \
        while (x > i && y > 0) {                                               \
            int take_x = buf[y - 1] < v[x - 1];                                \
            v[--o] = take_x ? v[x - 1] : buf[y - 1];                           \
            x -= take_x; y -= !take_x;                                         \
        }                                                                      \
        memcpy(v + o - y, buf, (size_t)y * sizeof(T));                         \
        free(buf);                                                             \
    }                                                                          \
    return 1;                                                                  \
}                                                                              \
                                                                               \
static int nsort_outliers_##W(T *v, int64_t n) {                               \
    int64_t cap = n / 16;                                                      \
    if (cap < 16) return 0;                                                    \
    T *out = (T *)malloc((size_t)cap * sizeof(T));                             \
    if (!out) return 0;                                                        \
    int64_t m = 0, k = 0, i = 0;                                               \
    for (; i < n; i++) {                                                       \
        T x = v[i];                                                            \
        int64_t pop = 0;                                                       \
        if (m > 0 && x < v[m - 1] && (i + 1 >= n || !(v[i + 1] < x))) {       \
            int64_t j = m;                                                     \
            while (j > 0 && m - j < 8 && x < v[j - 1]) j--;                    \
            if (j == 0 || !(x < v[j - 1])) pop = m - j;                        \
        }                                                                      \
        int outlier = pop == 0                                                 \
            && ((m > 0 && x < v[m - 1])                                        \
                || (i + 1 < n && v[i + 1] < x                                  \
                    && (m == 0 || !(v[i + 1] < v[m - 1]))));                   \
        if (pop > 0 || outlier) {                                              \
            if (k + pop + 1 > cap || (i >= 256 && (k + pop) * 16 > i)) {       \
                memcpy(v + m, out, (size_t)k * sizeof(T));                     \
                free(out);                                                     \
                return 0;                                                      \
            }                                                                  \
            if (pop > 0) {                                                     \
                memcpy(out + k, v + m - pop, (size_t)pop * sizeof(T));         \
                k += pop; m -= pop;                                            \
                v[m++] = x;                                                    \
            } else {                                                           \
                out[k++] = x;                                                  \
            }                                                                  \
        } else {                                                               \
            v[m++] = x;                                                        \
        }                                                                      \
    }                                                                          \
    nsort_##W(out, k);                                                         \
    for (int64_t o = n, am = m, b = k; b > 0;) {                               \
        if (am > 0 && out[b - 1] < v[am - 1]) v[--o] = v[--am];                \
        else v[--o] = out[--b];                                                \
    }                                                                          \
    free(out);                                                                 \
    return 1;                                                                  \
}                                                                              \
                                                                               \
static void nsort_##W(T *v, int64_t n) {                                       \
    if (n < 2) return;                                                         \
    if (n <= 32) { nsort_small_##W(v, n); return; }                            \
                                                                               \
    int64_t i = 1;                                                             \
    int first_desc = v[1] < v[0];                                              \
    if (first_desc) {                                                          \
        while (i < n && v[i] < v[i - 1]) i++;                                  \
        if (i == n) {                                                          \
            for (int64_t lo = 0, hi = n - 1; lo < hi; lo++, hi--)              \
                nsort_swap_##W(&v[lo], &v[hi]);                                \
            return;                                                            \
        }                                                                      \
    } else {                                                                   \
        while (i < n && !(v[i] < v[i - 1])) i++;                               \
        if (i == n) return;                                                    \
    }                                                                          \
                                                                               \
    if (n >= 1024) {                                                           \
        int64_t j = i + 1;                                                     \
        int second_desc = j < n && v[j] < v[i];                                \
        if (second_desc) { while (j < n && v[j] < v[j - 1]) j++; }             \
        else { while (j < n && !(v[j] < v[j - 1])) j++; }                      \
        if (j == n) {                                                          \
            if (first_desc)                                                    \
                for (int64_t lo = 0, hi = i - 1; lo < hi; lo++, hi--)          \
                    nsort_swap_##W(&v[lo], &v[hi]);                            \
            if (second_desc)                                                   \
                for (int64_t lo = i, hi = n - 1; lo < hi; lo++, hi--)          \
                    nsort_swap_##W(&v[lo], &v[hi]);                            \
            if (nsort_merge2_##W(v, i, n)) return;                             \
        } else {                                                               \
            int desc = 0;                                                      \
            for (int64_t k = 1; k < 64; k++) desc += v[k] < v[k - 1];          \
            if (desc <= 4 && nsort_outliers_##W(v, n)) return;                 \
        }                                                                      \
    }                                                                          \
                                                                               \
    int limit = 0;                                                             \
    for (int64_t m = n; m > 1; m >>= 1) limit += 2;                            \
    int forced = nsort_forced_limit();                                         \
    if (forced >= 0) limit = forced;                                           \
    uint64_t seed = (uint64_t)n * 0x9E3779B97F4A7C15ULL;                       \
    nsort_rec_##W(v, n, NULL, limit, &seed);                                   \
}

NSORT_DEFINE_CORE(i64, int64_t)
NSORT_DEFINE_CORE(i32, int32_t)

/* FBIP/COW contract identical to native_int_arr_set above: [arr] is owned and
 * consumed, so at rc == 1 we sort in place and hand our reference straight
 * back (no allocation, no copy), and at rc > 1 an alias may still observe the
 * original, so we sort a fresh copy and release our own reference. */
void *native_int_arr_sort(void *arr) {
    int64_t len = native_int_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        nsort_i64((int64_t *)((char *)arr + NATIVE_ARR_HDR), len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,
           (size_t)(len * 8));
    nsort_i64((int64_t *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

/* ── NativeArray.sort_float: the same sort, on IEEE 754 totalOrder keys ────
 *
 * `<` on doubles is not a total order (every comparison with NaN is false),
 * and a quicksort fed an inconsistent comparator can break its own
 * partition invariants. So doubles sort by their totalOrder key:
 *
 *   key(bits) = bits ^ (((int64_t)bits >> 63) & 0x7FFFFFFFFFFFFFFF)
 *
 * compared as a signed i64. Negative doubles get their magnitude bits
 * flipped and keep the sign bit, which yields
 *   -NaN < -Inf < ... < -1 < -0 < +0 < 1 < ... < +Inf < +NaN.
 * Note -0.0 sorts strictly before +0.0, although `compare(-0.0, 0.0)` and
 * `==` treat them as equal.
 *
 * key() leaves the sign bit alone, so it is an involution: applying it twice
 * restores the original bits. That allows "transform in, sort, transform out"
 * with nsort_i64 reused verbatim, which is what this does. The alternative,
 * comparing through key() on every comparison, was measured in
 * bench/c/native_sort_bench.c (`nsb f64`): 10-14% slower on the
 * comparison-bound patterns (random, organ, nearly), 5-14% faster only on
 * the already-O(n) ones (sorted, reversed, equal) where the two extra
 * vectorized passes are the whole cost. Both are bit-identical to qsort
 * with a totalOrder comparator.
 *
 * The interpreter arm (lib/eval/eval_builtins.ml) sorts on the same key; it
 * must not use OCaml's `compare`, which puts every NaN first regardless of
 * sign. */
static inline int64_t nsort_f64_key(int64_t bits) {
    return bits ^ (int64_t)((uint64_t)(bits >> 63) >> 1);
}

static void nsort_f64(double *d, int64_t n) {
    int64_t *v = (int64_t *)d;          /* -fno-strict-aliasing: bit view */
    for (int64_t i = 0; i < n; i++) v[i] = nsort_f64_key(v[i]);
    nsort_i64(v, n);
    for (int64_t i = 0; i < n; i++) v[i] = nsort_f64_key(v[i]);
}
/* native_float_arr_sort itself sits after native_float_arr_set, below, next
 * to the rest of the f64 array entry points. */

/* ── NativeArray.sort_f32: the same decision on 32-bit keys ────────────────
 *
 *   key(bits) = bits ^ (((int32_t)bits >> 31) & 0x7FFFFFFF)
 *
 * compared as a signed i32 is binary32 totalOrder, exactly as the 64-bit key
 * is for binary64, and it is an involution for the same reason. So f32 is
 * transform in / nsort_i32 / transform out. It is deliberately NOT widened to
 * f64: that would double the memory traffic of the sort and need a scratch
 * array, and the i32 core is needed for sort_i32 anyway. (Widening is
 * order-preserving, NaN sign and payload included, so the interpreter arm is
 * free to compute either key; it uses this one.) */
static inline int32_t nsort_f32_key(int32_t bits) {
    return bits ^ (int32_t)((uint32_t)(bits >> 31) >> 1);
}

static void nsort_f32(float *d, int64_t n) {
    int32_t *v = (int32_t *)d;          /* -fno-strict-aliasing: bit view */
    for (int64_t i = 0; i < n; i++) v[i] = nsort_f32_key(v[i]);
    nsort_i32(v, n);
    for (int64_t i = 0; i < n; i++) v[i] = nsort_f32_key(v[i]);
}

/* ── NativeArray.sort_u8: counting sort ─────────────────────────────────────
 *
 * 256 possible values, so a histogram and one fill pass is O(n + 256) with
 * no comparisons, no data-dependent branches and a 2 KiB stack table; no
 * comparison sort can match it at any n that matters. It needs no depth limit
 * and has no heapsort fallback, so MARCH_TEST_NSORT_DEPTH_LIMIT does not
 * apply. [src] and [dst] may be the same buffer (the rc == 1 path): the
 * histogram is complete before the first write. */
static void nsort_u8(const uint8_t *src, uint8_t *dst, int64_t n) {
    int64_t count[256];
    memset(count, 0, sizeof count);
    for (int64_t i = 0; i < n; i++) count[src[i]]++;
    uint8_t *out = dst;
    for (int k = 0; k < 256; k++) {
        if (count[k]) { memset(out, k, (size_t)count[k]); out += count[k]; }
    }
}

/* Sum of squared deviations from a precomputed mean — the stable second pass
 * of the standard two-pass variance algorithm. int elements promote to
 * double for the deviation. */
double native_int_arr_sumsq_dev(void *arr, double mean) {
    int64_t len = native_int_arr_length(arr);
    double s = 0.0;
    for (int64_t i = 0; i < len; i++) {
        double v = (double)(*(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8));
        double d = v - mean;
        s += d * d;
    }
    return s;
}

/* RC contract: see march_typed_array_map's doc comment — [f] is one
 * transferred reference, march_incrc before each per-element call balances
 * that call's internal $clo drop (insert_apply_fn_clo_drop,
 * lib/tir/perceus.ml), final march_decrc releases the transferred
 * reference. Without this, a capturing closure map callback frees itself on
 * the first element and every later element calls through freed memory —
 * reproduced by test/native/native_arr_map_inline_capture.march. */
void *native_int_arr_map(void *arr, void *f) {
    int64_t len = native_int_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++) {
        int64_t x = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        march_incrc(f);
        *(int64_t *)((char *)new_arr + NATIVE_ARR_HDR + i * 8) = clo_call_int_int(f, x);
    }
    march_decrc(f);
    return new_arr;
}

/* Elementwise binary op over two same-length int arrays -- the two-array
 * counterpart to native_int_arr_map, for DataFrame.col_add_col-shaped
 * column-column arithmetic. Caller (stdlib) checks the length match; a
 * mismatch here is a genuine caller bug (both callers already validate),
 * so it's an assert rather than a Result -- matching native_int_arr_min/max's
 * "caller guarantees" convention above, not a new error-handling contract. */
/* RC contract identical to native_int_arr_map above. */
void *native_int_arr_map2(void *arr1, void *arr2, void *f) {
    int64_t len = native_int_arr_length(arr1);
    if (len != native_int_arr_length(arr2)) {
        fputs("march: native_int_arr_map2: array length mismatch\n", stderr); exit(1);
    }
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++) {
        int64_t x = *(int64_t *)((char *)arr1 + NATIVE_ARR_HDR + i * 8);
        int64_t y = *(int64_t *)((char *)arr2 + NATIVE_ARR_HDR + i * 8);
        march_incrc(f);
        *(int64_t *)((char *)new_arr + NATIVE_ARR_HDR + i * 8) = clo_call_int_int_int(f, x, y);
    }
    march_decrc(f);
    return new_arr;
}

/* fold: the accumulator is a GENERIC 'a, so it stays in the erased/boxed
 * representation for the whole loop and the caller's codegen owns boxing it
 * in and out.  RC discipline copied verbatim from march_typed_array_fold
 * (above in this file; grep the name rather than trusting a line number)
 * — incrc(f) per element, one decrc(f) after the loop.
 * ARG ORDER IS (acc, arr, f) — matching the March builtin, NOT
 * march_typed_array_fold's (arr, acc, f). */
void *native_int_arr_fold(void *acc, void *arr, void *f) {
    int64_t len = native_int_arr_length(arr);
    void *result = acc;
    for (int64_t i = 0; i < len; i++) {
        int64_t x = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        void *elem = MR_INT_SLOT(x);   /* wire-tag */
        void *prev = result;
        int prev_is_float = fold_acc_is_float(prev);
        march_incrc(f);
        result = call_closure_2(f, prev, elem);
        fold_release_prev_acc(prev, prev_is_float);
    }
    march_decrc(f);
    return result;
}

/* Length-mismatch panic shared by the compiled map2 INLINE loop
 * (lib/tir/native_map_inline.ml / llvm_emit.ml's emit_native_map2_inline_loop).
 * That loop bypasses native_int_arr_map2/native_float_arr_map2 entirely
 * (calls the lifted apply fn directly instead of going through this file),
 * so it needs its own length check to preserve the "panics on length
 * mismatch" contract documented on NativeArray.map2_int/map2_float. */
void native_arr_map2_check_len(int64_t len1, int64_t len2) {
    if (len1 != len2) {
        fputs("march: native_arr_map2: array length mismatch\n", stderr); exit(1);
    }
}

/* Widen an int array to float, elementwise -- used by col_add_col's mixed
 * Int/Float branches to bring both sides to Float before native_float_arr_map2,
 * instead of round-tripping through List(Value). Pure conversion, no
 * closure -- should auto-vectorize (int64->double SIMD convert) same as
 * native_int_arr_sum already does for the reduction case. */
void *native_int_arr_to_float_arr(void *arr) {
    int64_t len = native_int_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++) {
        int64_t x = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        double d = (double)x;
        memcpy((char *)new_arr + NATIVE_ARR_HDR + i * 8, &d, 8);
    }
    return new_arr;
}

void *native_int_arr_from_list(void *lst) {
    int64_t n = 0;
    void *tmp = lst;
    while (*(int32_t *)((char *)tmp + 8) == 1) { n++; tmp = *(void **)((char *)tmp + 24); }
    void *arr = native_arr_alloc(n, 8, NATIVE_ELEM_I64);
    void *cur = lst;
    for (int64_t i = 0; i < n; i++) {
        /* List Cons cells store Int elements as tagged ptrs: (n<<1)|1. Untag. */
        *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8) = MR_ELEM_INT(*(void **)((char *)cur + 16));
        cur = *(void **)((char *)cur + 24);
    }
    return arr;
}

void *native_int_arr_to_list(void *arr) {
    int64_t len = native_int_arr_length(arr);
    void *lst = make_nil();
    for (int64_t i = len - 1; i >= 0; i--) {
        int64_t v = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
        void *cons = march_alloc(32);
        *(int32_t *)((char *)cons + 8) = 1;
        /* Tag as (n<<1)|1 so pattern-match untagging on the March side recovers v. */
        *(void **)((char *)cons + 16) = MR_INT_SLOT(v);
        *(void **)((char *)cons + 24) = lst;
        lst = cons;
    }
    return lst;
}

void *native_float_arr_make(int64_t len, double def) {
    void *arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++)
        memcpy((char *)arr + NATIVE_ARR_HDR + i * 8, &def, 8);
    return arr;
}

int64_t native_float_arr_length(void *arr) {
    return *(int64_t *)((char *)arr + 16);
}

double native_float_arr_get(void *arr, int64_t i) {
    native_arr_check_bounds("native_float_arr_get", i, native_float_arr_length(arr));
    double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8); return v;
}

/* In-place-at-rc==1 FBIP update — see native_int_arr_set above for the full
 * ownership contract (identical: owned/consumed arg, unique-owner mutates in
 * place, shared array copies-on-write then releases our reference). */
void *native_float_arr_set(void *arr, int64_t i, double val) {
    native_arr_check_bounds("native_float_arr_set", i, native_float_arr_length(arr));
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        memcpy((char *)arr + NATIVE_ARR_HDR + i * 8, &val, 8);
        return arr;
    }
    int64_t len = native_float_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR, (size_t)(len * 8));
    memcpy((char *)new_arr + NATIVE_ARR_HDR + i * 8, &val, 8);
    march_decrc(arr);
    return new_arr;
}

/* NativeArray.sort_float — totalOrder ipnsort; see nsort_f64 above. FBIP/COW
 * contract identical to native_int_arr_sort: [arr] is owned and consumed, in
 * place at rc == 1, a sorted fresh copy (our reference released) at rc > 1. */
void *native_float_arr_sort(void *arr) {
    int64_t len = native_float_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        nsort_f64((double *)((char *)arr + NATIVE_ARR_HDR), len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,
           (size_t)(len * 8));
    nsort_f64((double *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

double native_float_arr_sum(void *arr) {
    int64_t len = native_float_arr_length(arr);
    double s = 0.0;
    /* Strict IEEE 754 forbids the compiler from reassociating float adds, which
     * blocks auto-vectorization of this reduction (LLVM emits vector loads but
     * scalar fadds). Scope reassociation to just this loop -- not a blanket
     * -ffast-math -- so it vectorizes to packed NEON/SSE fadds; the multi-lane
     * (effectively pairwise) summation order this produces changes rounding in
     * the last bit vs. strict left-to-right but is no less accurate. */
    {
#pragma clang fp reassociate(on)
        for (int64_t i = 0; i < len; i++) { double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8); s += v; }
    }
    return s;
}

/* Caller (DataFrame.col_native_min_max) guarantees len >= 1; empty arrays
 * never reach this loop. */
double native_float_arr_min(void *arr) {
    int64_t len = native_float_arr_length(arr);
    double m; memcpy(&m, (char *)arr + NATIVE_ARR_HDR, 8);
    for (int64_t i = 1; i < len; i++) {
        double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        if (v < m) m = v;
    }
    return m;
}

double native_float_arr_max(void *arr) {
    int64_t len = native_float_arr_length(arr);
    double m; memcpy(&m, (char *)arr + NATIVE_ARR_HDR, 8);
    for (int64_t i = 1; i < len; i++) {
        double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        if (v > m) m = v;
    }
    return m;
}

/* Sum of squared deviations from a precomputed mean — the stable second pass
 * of the standard two-pass variance algorithm. */
double native_float_arr_sumsq_dev(void *arr, double mean) {
    int64_t len = native_float_arr_length(arr);
    double s = 0.0;
    for (int64_t i = 0; i < len; i++) {
        double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        double d = v - mean;
        s += d * d;
    }
    return s;
}

/* RC contract identical to native_int_arr_map above. */
void *native_float_arr_map(void *arr, void *f) {
    int64_t len = native_float_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++) {
        double x; memcpy(&x, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        march_incrc(f);
        double r = clo_call_dbl_dbl(f, x);
        memcpy((char *)new_arr + NATIVE_ARR_HDR + i * 8, &r, 8);
    }
    march_decrc(f);
    return new_arr;
}

/* Elementwise binary op over two same-length float arrays -- see
 * native_int_arr_map2's doc comment (same two-array shape, Float instead
 * of Int). Both sides must already be Float; col_add_col's mixed-type
 * cases widen the Int side via native_int_arr_to_float_arr first. */
/* RC contract identical to native_int_arr_map above. */
void *native_float_arr_map2(void *arr1, void *arr2, void *f) {
    int64_t len = native_float_arr_length(arr1);
    if (len != native_float_arr_length(arr2)) {
        fputs("march: native_float_arr_map2: array length mismatch\n", stderr); exit(1);
    }
    void *new_arr = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++) {
        double x, y;
        memcpy(&x, (char *)arr1 + NATIVE_ARR_HDR + i * 8, 8);
        memcpy(&y, (char *)arr2 + NATIVE_ARR_HDR + i * 8, 8);
        march_incrc(f);
        double r = clo_call_dbl_dbl_dbl(f, x, y);
        memcpy((char *)new_arr + NATIVE_ARR_HDR + i * 8, &r, 8);
    }
    march_decrc(f);
    return new_arr;
}

/* fold: element is a raw double, materialised via march_alloc_float (boxed) —
 * unlike native_int_arr_fold's wire-tagged scalar. Same RC discipline and
 * (acc, arr, f) argument order as native_int_arr_fold above.
 *
 * march_decrc(elem) after the call releases the FRESH per-element box we
 * just allocated. A closure callee never spends our reference to a Float box
 * (march_clo_arg_retain in march_runtime.h): a Float-typed param is unboxed
 * in the apply fn's prologue, and an ERASED one (a let-generalized
 * `fn (p, x) -> p` passed in as a value) first takes its own reference
 * (march_clo_param_own), which is what its unused-param drop, a store, or
 * returning the element spends. Before that prologue existed, the erased
 * callee's entry drop freed this box and the decrc below freed it again
 * (specs/progress/2026-09-30-native-float-arr-fold-unused-elem-double-free.md).
 * Without this decrc, elem leaks: ~32B/element, unbounded in loop length
 * (confirmed via RSS measurement — see task-2-report.md). This decrc is
 * pinned by test/native/native_arr_fold_leak_probe.march; deleting it takes
 * that fixture's peak RSS from 48 MB to 171 MB.
 *
 * The ACCUMULATOR half — each iteration's march_alloc_float result becoming
 * the next accumulator with nobody releasing the previous one — was the
 * second ~32 B/element leak in this loop. Fixed 2026-08-20 by the
 * fold_release_prev_acc call below; see that helper for why the release is
 * MARCH_FLOAT_TAG-guarded rather than unconditional. Pinned by
 * test/native/native_arr_fold_acc_leak_probe.march. */
void *native_float_arr_fold(void *acc, void *arr, void *f) {
    int64_t len = native_float_arr_length(arr);
    void *result = acc;
    for (int64_t i = 0; i < len; i++) {
        double x;
        memcpy(&x, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        void *elem = march_alloc_float(x);
        void *prev = result;
        int prev_is_float = fold_acc_is_float(prev);
        march_incrc(f);
        result = call_closure_2(f, prev, elem);
        march_decrc(elem);
        fold_release_prev_acc(prev, prev_is_float);
    }
    march_decrc(f);
    return result;
}

void *native_float_arr_from_list(void *lst) {
    int64_t n = 0;
    void *tmp = lst;
    while (*(int32_t *)((char *)tmp + 8) == 1) { n++; tmp = *(void **)((char *)tmp + 24); }
    void *arr = native_arr_alloc(n, 8, NATIVE_ELEM_F64);
    void *cur = lst;
    for (int64_t i = 0; i < n; i++) {
        /* List(Float) elements are BOXED (see native_float_arr_to_list): the
         * Cons element slot holds a march_alloc_float pointer, so unbox it
         * rather than reading the slot as a raw double. */
        void *boxed = *(void **)((char *)cur + 16);
        double v = march_unbox_float(boxed);
        memcpy((char *)arr + NATIVE_ARR_HDR + i * 8, &v, 8);
        cur = *(void **)((char *)cur + 24);
    }
    return arr;
}

void *native_float_arr_to_list(void *arr) {
    int64_t len = native_float_arr_length(arr);
    void *lst = make_nil();
    for (int64_t i = len - 1; i >= 0; i--) {
        /* List(Float) elements are BOXED in compiled code — the Cons element
         * slot (offset 16) is a uniform pointer-width word, and a raw IEEE-754
         * double stored there would later be dereferenced by march_unbox_float
         * as a heap-float pointer (SIGSEGV at the float's bit pattern + 16).
         * Box each element with march_alloc_float so the produced list matches
         * the compiler's representation. Mirrors native_int_arr_to_list's
         * tagged-immediate storage — floats can't be tagged, so they box. */
        double v;
        memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        void *boxed = march_alloc_float(v);
        void *cons = march_alloc(32);
        *(int32_t *)((char *)cons + 8) = 1;
        *(void **)((char *)cons + 16) = boxed;
        *(void **)((char *)cons + 24) = lst;
        lst = cons;
    }
    return lst;
}

/* ── Narrow element widths: f32 / i32 / u8 ─────────────────────────────
 * March-side scalars stay int64_t/double; stores narrow by C cast
 * (two's-complement wrap for ints, round-to-nearest-even for f32) and
 * loads widen exactly (uint8_t zero-extends, int32_t sign-extends).
 * Layout/RC/FBIP contracts identical to the i64/f64 families above. */

#define DEF_NARROW_INT_ARR(PREFIX, CTYPE, KIND)                               \
void *PREFIX##_alloc_raw(int64_t len) {                                       \
    return native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);               \
}                                                                             \
void *PREFIX##_make(int64_t len, int64_t def) {                               \
    void *arr = native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);          \
    CTYPE d = (CTYPE)def;                                                     \
    for (int64_t i = 0; i < len; i++)                                         \
        *(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) = d;     \
    return arr;                                                               \
}                                                                             \
int64_t PREFIX##_length(void *arr) { return *(int64_t *)((char *)arr + 16); } \
int64_t PREFIX##_get(void *arr, int64_t i) {                                  \
    native_arr_check_bounds(#PREFIX "_get", i, PREFIX##_length(arr));         \
    return (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
}                                                                             \
void *PREFIX##_set(void *arr, int64_t i, int64_t val) {                       \
    native_arr_check_bounds(#PREFIX "_set", i, PREFIX##_length(arr));         \
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {                    \
        *(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) = (CTYPE)val; \
        return arr;                                                           \
    }                                                                         \
    int64_t len = PREFIX##_length(arr);                                       \
    void *new_arr = native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);      \
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,    \
           (size_t)(len * (int64_t)sizeof(CTYPE)));                           \
    *(CTYPE *)((char *)new_arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) = (CTYPE)val; \
    march_decrc(arr);                                                         \
    return new_arr;                                                           \
}                                                                             \
int64_t PREFIX##_sum(void *arr) {                                             \
    int64_t len = PREFIX##_length(arr), s = 0;                                \
    for (int64_t i = 0; i < len; i++)                                         \
        s += (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
    return s;                                                                 \
}                                                                             \
/* RC contract identical to native_int_arr_map above. */                      \
void *PREFIX##_map(void *arr, void *f) {                                      \
    int64_t len = PREFIX##_length(arr);                                       \
    void *new_arr = native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);      \
    for (int64_t i = 0; i < len; i++) {                                       \
        int64_t x = (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        march_incrc(f);                                                       \
        *(CTYPE *)((char *)new_arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) =    \
            (CTYPE)clo_call_int_int(f, x);                                    \
    }                                                                         \
    march_decrc(f);                                                           \
    return new_arr;                                                           \
}                                                                             \
void *PREFIX##_map2(void *arr1, void *arr2, void *f) {                        \
    int64_t len = PREFIX##_length(arr1);                                      \
    if (len != PREFIX##_length(arr2)) {                                       \
        fputs("march: " #PREFIX "_map2: array length mismatch\n", stderr); exit(1); \
    }                                                                         \
    void *new_arr = native_arr_alloc(len, (int64_t)sizeof(CTYPE), KIND);      \
    for (int64_t i = 0; i < len; i++) {                                       \
        int64_t x = (int64_t)*(CTYPE *)((char *)arr1 + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        int64_t y = (int64_t)*(CTYPE *)((char *)arr2 + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        march_incrc(f);                                                       \
        *(CTYPE *)((char *)new_arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) =    \
            (CTYPE)clo_call_int_int_int(f, x, y);                             \
    }                                                                         \
    march_decrc(f);                                                           \
    return new_arr;                                                           \
}                                                                             \
/* fold: (int64_t)*(CTYPE *)... already sign-extends int32_t and             \
 * zero-extends uint8_t exactly like PREFIX##_get above, so one shared       \
 * fold body is correct for both instantiations without a per-width         \
 * materialisation branch. Same RC discipline and (acc, arr, f) argument     \
 * order as native_int_arr_fold above. */                                    \
void *PREFIX##_fold(void *acc, void *arr, void *f) {                         \
    int64_t len = PREFIX##_length(arr);                                      \
    void *result = acc;                                                      \
    for (int64_t i = 0; i < len; i++) {                                      \
        int64_t x = (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        void *elem = MR_INT_SLOT(x);                       \
        void *prev = result;                                                 \
        int prev_is_float = fold_acc_is_float(prev);                         \
        march_incrc(f);                                                      \
        result = call_closure_2(f, prev, elem);                              \
        fold_release_prev_acc(prev, prev_is_float);                          \
    }                                                                        \
    march_decrc(f);                                                          \
    return result;                                                           \
}                                                                             \
void *PREFIX##_from_list(void *lst) {                                         \
    int64_t n = 0;                                                            \
    void *tmp = lst;                                                          \
    while (*(int32_t *)((char *)tmp + 8) == 1) { n++; tmp = *(void **)((char *)tmp + 24); } \
    void *arr = native_arr_alloc(n, (int64_t)sizeof(CTYPE), KIND);            \
    void *cur = lst;                                                          \
    for (int64_t i = 0; i < n; i++) {                                         \
        int64_t v = MR_ELEM_INT(*(void **)((char *)cur + 16));                \
        *(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)) = (CTYPE)v; \
        cur = *(void **)((char *)cur + 24);                                   \
    }                                                                         \
    return arr;                                                               \
}                                                                             \
void *PREFIX##_to_list(void *arr) {                                           \
    int64_t len = PREFIX##_length(arr);                                       \
    void *lst = make_nil();                                                   \
    for (int64_t i = len - 1; i >= 0; i--) {                                  \
        int64_t v = (int64_t)*(CTYPE *)((char *)arr + NATIVE_ARR_HDR + i * sizeof(CTYPE)); \
        void *cons = march_alloc(32);                                         \
        *(int32_t *)((char *)cons + 8) = 1;                                   \
        *(void **)((char *)cons + 16) = MR_INT_SLOT(v);                       \
        *(void **)((char *)cons + 24) = lst;                                  \
        lst = cons;                                                           \
    }                                                                         \
    return lst;                                                               \
}

DEF_NARROW_INT_ARR(native_i32_arr, int32_t, NATIVE_ELEM_I32)
DEF_NARROW_INT_ARR(native_u8_arr,  uint8_t, NATIVE_ELEM_U8)

/* NativeArray.sort_i32 — the ipnsort core instantiated at int32_t
 * (nsort_i32). FBIP/COW contract identical to native_int_arr_sort: [arr] is
 * owned and consumed, sorted in place at rc == 1, a sorted fresh copy (our
 * reference released) at rc > 1. */
void *native_i32_arr_sort(void *arr) {
    int64_t len = native_i32_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        nsort_i32((int32_t *)((char *)arr + NATIVE_ARR_HDR), len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_I32);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,
           (size_t)(len * 4));
    nsort_i32((int32_t *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

/* NativeArray.sort_u8 — counting sort (nsort_u8). Same ownership contract.
 * The rc > 1 path counts straight from the shared original into the fresh
 * array, so it needs no memcpy first. */
void *native_u8_arr_sort(void *arr) {
    int64_t len = native_u8_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        uint8_t *d = (uint8_t *)((char *)arr + NATIVE_ARR_HDR);
        nsort_u8(d, d, len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 1, NATIVE_ELEM_U8);
    nsort_u8((const uint8_t *)((char *)arr + NATIVE_ARR_HDR),
             (uint8_t *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

void *native_f32_arr_alloc_raw(int64_t len) {
    return native_arr_alloc(len, 4, NATIVE_ELEM_F32);
}

void *native_f32_arr_make(int64_t len, double def) {
    void *arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    float d = (float)def;    /* round to nearest-even binary32 */
    for (int64_t i = 0; i < len; i++)
        *(float *)((char *)arr + NATIVE_ARR_HDR + i * 4) = d;
    return arr;
}

int64_t native_f32_arr_length(void *arr) { return *(int64_t *)((char *)arr + 16); }

double native_f32_arr_get(void *arr, int64_t i) {
    native_arr_check_bounds("native_f32_arr_get", i, native_f32_arr_length(arr));
    return (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
}

/* FBIP/COW contract identical to native_float_arr_set above. */
void *native_f32_arr_set(void *arr, int64_t i, double val) {
    native_arr_check_bounds("native_f32_arr_set", i, native_f32_arr_length(arr));
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        *(float *)((char *)arr + NATIVE_ARR_HDR + i * 4) = (float)val;
        return arr;
    }
    int64_t len = native_f32_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR, (size_t)(len * 4));
    *(float *)((char *)new_arr + NATIVE_ARR_HDR + i * 4) = (float)val;
    march_decrc(arr);
    return new_arr;
}

/* NativeArray.sort_f32 — binary32 totalOrder ipnsort; see nsort_f32 above.
 * FBIP/COW contract identical to native_float_arr_sort. */
void *native_f32_arr_sort(void *arr) {
    int64_t len = native_f32_arr_length(arr);
    if (IS_HEAP_PTR(arr) && march_rc_is_unique(arr)) {
        nsort_f32((float *)((char *)arr + NATIVE_ARR_HDR), len);
        return arr;
    }
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    memcpy((char *)new_arr + NATIVE_ARR_HDR, (char *)arr + NATIVE_ARR_HDR,
           (size_t)(len * 4));
    nsort_f32((float *)((char *)new_arr + NATIVE_ARR_HDR), len);
    march_decrc(arr);
    return new_arr;
}

double native_f32_arr_sum(void *arr) {
    int64_t len = native_f32_arr_length(arr);
    double s = 0.0;
    /* Same scoped reassociation as native_float_arr_sum — see its comment. */
    {
#pragma clang fp reassociate(on)
        for (int64_t i = 0; i < len; i++)
            s += (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
    }
    return s;
}

/* RC contract identical to native_int_arr_map above. */
void *native_f32_arr_map(void *arr, void *f) {
    int64_t len = native_f32_arr_length(arr);
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++) {
        double x = (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
        march_incrc(f);
        *(float *)((char *)new_arr + NATIVE_ARR_HDR + i * 4) = (float)clo_call_dbl_dbl(f, x);
    }
    march_decrc(f);
    return new_arr;
}

void *native_f32_arr_map2(void *arr1, void *arr2, void *f) {
    int64_t len = native_f32_arr_length(arr1);
    if (len != native_f32_arr_length(arr2)) {
        fputs("march: native_f32_arr_map2: array length mismatch\n", stderr); exit(1);
    }
    void *new_arr = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++) {
        double x = (double)*(float *)((char *)arr1 + NATIVE_ARR_HDR + i * 4);
        double y = (double)*(float *)((char *)arr2 + NATIVE_ARR_HDR + i * 4);
        march_incrc(f);
        *(float *)((char *)new_arr + NATIVE_ARR_HDR + i * 4) = (float)clo_call_dbl_dbl_dbl(f, x, y);
    }
    march_decrc(f);
    return new_arr;
}

/* fold: element is a stored float, widened to double and materialised via
 * march_alloc_float (the wire ABI has no native f32 box — see the ABI
 * comment above clo_apply_ptr). Same RC discipline and (acc, arr, f)
 * argument order as native_int_arr_fold above. march_decrc(elem) after the
 * call releases our per-element box — see native_float_arr_fold's comment
 * above for why this is confirmed safe (borrowed-argument convention, no
 * alias survives the call) rather than a use-after-free. Pinned by
 * test/native/native_arr_fold_leak_probe.march's f32 leg. The accumulator
 * chain is released by fold_release_prev_acc, exactly as in
 * native_float_arr_fold above (fixed 2026-08-20). */
void *native_f32_arr_fold(void *acc, void *arr, void *f) {
    int64_t len = native_f32_arr_length(arr);
    void *result = acc;
    for (int64_t i = 0; i < len; i++) {
        double x = (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
        void *elem = march_alloc_float(x);
        void *prev = result;
        int prev_is_float = fold_acc_is_float(prev);
        march_incrc(f);
        result = call_closure_2(f, prev, elem);
        march_decrc(elem);
        fold_release_prev_acc(prev, prev_is_float);
    }
    march_decrc(f);
    return result;
}

void *native_f32_arr_from_list(void *lst) {
    int64_t n = 0;
    void *tmp = lst;
    while (*(int32_t *)((char *)tmp + 8) == 1) { n++; tmp = *(void **)((char *)tmp + 24); }
    void *arr = native_arr_alloc(n, 4, NATIVE_ELEM_F32);
    void *cur = lst;
    for (int64_t i = 0; i < n; i++) {
        /* List(Float) elements are BOXED — see native_float_arr_from_list. */
        void *boxed = *(void **)((char *)cur + 16);
        *(float *)((char *)arr + NATIVE_ARR_HDR + i * 4) = (float)march_unbox_float(boxed);
        cur = *(void **)((char *)cur + 24);
    }
    return arr;
}

void *native_f32_arr_to_list(void *arr) {
    int64_t len = native_f32_arr_length(arr);
    void *lst = make_nil();
    for (int64_t i = len - 1; i >= 0; i--) {
        /* Box each element — see native_float_arr_to_list's comment. */
        double v = (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
        void *boxed = march_alloc_float(v);
        void *cons = march_alloc(32);
        *(int32_t *)((char *)cons + 8) = 1;
        *(void **)((char *)cons + 16) = boxed;
        *(void **)((char *)cons + 24) = lst;
        lst = cons;
    }
    return lst;
}

/* ── Width conversions ── wrap/round per the narrow-store rule; never trap. */
void *native_float_to_f32_arr(void *arr) {
    int64_t len = native_float_arr_length(arr);
    void *out = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++) {
        double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
        *(float *)((char *)out + NATIVE_ARR_HDR + i * 4) = (float)v;
    }
    return out;
}
void *native_f32_to_float_arr(void *arr) {
    int64_t len = native_f32_arr_length(arr);
    void *out = native_arr_alloc(len, 8, NATIVE_ELEM_F64);
    for (int64_t i = 0; i < len; i++) {
        double v = (double)*(float *)((char *)arr + NATIVE_ARR_HDR + i * 4);
        memcpy((char *)out + NATIVE_ARR_HDR + i * 8, &v, 8);
    }
    return out;
}
void *native_int_to_i32_arr(void *arr) {
    int64_t len = native_int_arr_length(arr);
    void *out = native_arr_alloc(len, 4, NATIVE_ELEM_I32);
    for (int64_t i = 0; i < len; i++)
        *(int32_t *)((char *)out + NATIVE_ARR_HDR + i * 4) =
            (int32_t)*(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
    return out;
}
void *native_i32_to_int_arr(void *arr) {
    int64_t len = native_i32_arr_length(arr);
    void *out = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++)
        *(int64_t *)((char *)out + NATIVE_ARR_HDR + i * 8) =
            (int64_t)*(int32_t *)((char *)arr + NATIVE_ARR_HDR + i * 4);
    return out;
}
void *native_int_to_u8_arr(void *arr) {
    int64_t len = native_int_arr_length(arr);
    void *out = native_arr_alloc(len, 1, NATIVE_ELEM_U8);
    for (int64_t i = 0; i < len; i++)
        *(uint8_t *)((char *)out + NATIVE_ARR_HDR + i) =
            (uint8_t)*(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
    return out;
}
void *native_u8_to_int_arr(void *arr) {
    int64_t len = native_u8_arr_length(arr);
    void *out = native_arr_alloc(len, 8, NATIVE_ELEM_I64);
    for (int64_t i = 0; i < len; i++)
        *(int64_t *)((char *)out + NATIVE_ARR_HDR + i * 8) =
            (int64_t)*(uint8_t *)((char *)arr + NATIVE_ARR_HDR + i);
    return out;
}
void *native_i32_to_f32_arr(void *arr) {
    int64_t len = native_i32_arr_length(arr);
    void *out = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++)
        *(float *)((char *)out + NATIVE_ARR_HDR + i * 4) =
            (float)*(int32_t *)((char *)arr + NATIVE_ARR_HDR + i * 4);
    return out;
}
void *native_u8_to_f32_arr(void *arr) {
    int64_t len = native_u8_arr_length(arr);
    void *out = native_arr_alloc(len, 4, NATIVE_ELEM_F32);
    for (int64_t i = 0; i < len; i++)
        *(float *)((char *)out + NATIVE_ARR_HDR + i * 4) =
            (float)*(uint8_t *)((char *)arr + NATIVE_ARR_HDR + i);
    return out;
}

/* native_int_arr_filter_mask / native_float_arr_filter_mask:
 * Keep elements where the parallel TypedArray(Bool) mask is true.
 * TypedArray Bool elements are tagged scalars: true=(1<<1)|1=3, false=(0<<1)|1=1.
 * Raw >> 1 gives the actual boolean (1 for true, 0 for false). */
void *native_int_arr_filter_mask(void *arr, void *mask) {
    int64_t len = *(int64_t *)((char *)arr  + 16);
    int64_t mlen = *(int64_t *)((char *)mask + 16);
    if (len != mlen) {
        fprintf(stderr,
            "march: native_int_arr_filter_mask: array length %lld != mask length %lld\n",
            (long long)len, (long long)mlen); exit(1);
    }
    void *tmp = malloc((size_t)(len * 8));
    if (!tmp && len > 0) { fputs("march: out of memory\n", stderr); exit(1); }
    int64_t count = 0;
    for (int64_t i = 0; i < len; i++) {
        void *on = *(void **)((char *)mask + TYPED_ARRAY_HDR_SIZE + i * 8);
        if (MR_SLOT_INT(on))
            ((int64_t *)tmp)[count++] = *(int64_t *)((char *)arr + NATIVE_ARR_HDR + i * 8);
    }
    void *out = native_arr_alloc(count, 8, NATIVE_ELEM_I64);
    memcpy((char *)out + NATIVE_ARR_HDR, tmp, (size_t)(count * 8));
    free(tmp);
    return out;
}

void *native_float_arr_filter_mask(void *arr, void *mask) {
    int64_t len = *(int64_t *)((char *)arr  + 16);
    int64_t mlen = *(int64_t *)((char *)mask + 16);
    if (len != mlen) {
        fprintf(stderr,
            "march: native_float_arr_filter_mask: array length %lld != mask length %lld\n",
            (long long)len, (long long)mlen); exit(1);
    }
    void *tmp = malloc((size_t)(len * 8));
    if (!tmp && len > 0) { fputs("march: out of memory\n", stderr); exit(1); }
    int64_t count = 0;
    for (int64_t i = 0; i < len; i++) {
        void *on = *(void **)((char *)mask + TYPED_ARRAY_HDR_SIZE + i * 8);
        if (MR_SLOT_INT(on)) {
            double v; memcpy(&v, (char *)arr + NATIVE_ARR_HDR + i * 8, 8);
            memcpy((char *)tmp + count * 8, &v, 8);
            count++;
        }
    }
    void *out = native_arr_alloc(count, 8, NATIVE_ELEM_F64);
    memcpy((char *)out + NATIVE_ARR_HDR, tmp, (size_t)(count * 8));
    free(tmp);
    return out;
}

/* ── RingBuf: fixed-capacity circular buffer, always_linear ───────────────
 * Compiled backend for stdlib/ring_buf.march.  Mirrors the interpreter
 * (lib/eval/eval_runtime.ml ring_create/ring_push/ring_get/ring_pop_oldest).
 *
 * RingBuf is always_linear (lib/typecheck/typecheck_env.ml seeds the name),
 * so the typechecker guarantees every buffer has exactly one owner and every
 * operation is a consuming use.  The reference-count CONTRACT that lets the
 * in-place write stay unconditional (Part C, Phase C2 of
 * specs/plans/2026-09-25-send-data-race-freedom-plan.md):
 *
 *   A live cell has rc == 1 from make to its terminator, and no
 *   compiler-emitted RC operation ever touches it.  Every builtin here
 *   CONSUMES the buffer (owned, lib/tir/borrow.ml) and either returns the
 *   same cell with rc untouched (push, clear), returns it inside a fresh
 *   2-tuple (every reader: pop, get, peek_*, size, cap, snapshot), or
 *   releases it with march_decrc so the destructor runs (to_list, drop).
 *
 * Three facts of the compiled pipeline make that enough: Perceus emits no
 * inc or dec for a Lin variable; `let (v, rb2) = …` moves the pair's fields
 * out and frees only the shell; and a linear send hands the single reference
 * to the mailbox.  A cell can therefore cross an actor boundary (a move), but
 * never has two live references, so there is still no concurrent-alias
 * concern.  Tuple slots use the uniform convention (scalars low-bit tagged,
 * heap values raw): size/cap store (n << 1) | 1.
 *
 * A RingBuf(a) value is a resource cell (MARCH_RESOURCE_TAG, 40-byte layout
 *   [rc@0][tag@8][pad@12][native_ptr@16][dtor@24][type_id@32])
 * whose native_ptr points at a separately-calloc'd backing store and whose
 * dtor (march_ring_dtor) decrefs any live elements and frees the store when
 * the cell is released -- by march_decrc at zero (to_list, drop) or by
 * march_free (a dead linear binding; since C0 it runs the destructor too).
 * The backing store is deliberately NOT march_alloc'd: it is freed manually
 * by the dtor, so keeping it off the RC / live-alloc ledger stays symmetric.
 *
 * Elements are stored as uniform march_value words (heap ptr as-is, Int as
 * (n<<1)|1).  march_incrc/march_decrc are IS_HEAP_PTR-guarded, so immediates
 * are refcount-free.  Element ownership (mirrors NativeArray's element RC):
 *   - push transfers one reference into a slot (owned arg, no incref);
 *     overwriting a full slot decrefs the displaced oldest element.
 *   - pop moves a reference out (slot cleared, no decref).
 *   - get / peek / snapshot / to_list alias a COPY out (march_incrc first;
 *     the buffer keeps its own reference until it is released).
 *   - the dtor decrefs every still-occupied slot.
 * clear only resets the cursors (matches the interpreter: the backing array is
 * not zeroed), so its stale references are released later by overwrite or drop.
 *
 * Backing store: { int64 cap, head, size; int64 slots[cap] }.  head = next
 * write position; the logical index convention (0 = oldest) matches the March
 * API.  Occupancy is driven entirely by head/size, never by slot nullness. */
typedef struct { int64_t cap; int64_t head; int64_t size; int64_t slots[]; } march_ring;
/* RingBuf's fixed maximum capacity (elements); lib/eval/eval_builtins.ml and
 * stdlib/ring_buf.march state the same number. */
#define MARCH_RING_MAX_CAP 4294967296LL
#if SIZE_MAX > 0xFFFFFFFFu
_Static_assert(MARCH_RING_MAX_CAP <= (SIZE_MAX - sizeof(march_ring)) / 8,
               "ring_buf_make's store size, sizeof(march_ring) + cap * 8, must fit in size_t "
               "for every cap up to MARCH_RING_MAX_CAP");
#endif

static void march_ring_dtor(void *p) {
    march_ring *r = (march_ring *)p;
    if (!r) return;
    for (int64_t i = 0; i < r->cap; i++)
        if (r->slots[i]) march_decrc((void *)(uintptr_t)r->slots[i]);
    free(r);
}

static inline march_ring *ring_of(void *cell) {
    return (march_ring *)*(void **)((char *)cell + 16);
}

/* Physical slot index for logical position [i] (0 = oldest). Caller guarantees
 * 0 <= i < size. Oldest lives at head-size; C's signed % can go negative, so
 * normalise with (+cap)%cap. */
static inline int64_t ring_slot_idx(march_ring *r, int64_t i) {
    return (((r->head - r->size + i) % r->cap) + r->cap) % r->cap;
}

void *ring_buf_make(int64_t cap) {
    if (cap <= 0) {
        fprintf(stderr, "march: ring_buf_make: capacity must be > 0, got %lld\n",
                (long long)cap);
        exit(1);
    }
    /* RingBuf's fixed maximum capacity, 2^32 elements, checked before any
     * allocation: a larger cap fails the same way in every mode, whatever
     * calloc would do (under overcommit it can succeed lazily for tens of GB).
     * With a 64-bit size_t it also keeps sizeof(march_ring) + cap * 8 far
     * inside size_t (static-asserted above).  The interpreter's ring_buf_make
     * (lib/eval/eval_builtins.ml) prints the same message for the same caps. */
    if (cap > MARCH_RING_MAX_CAP) {
        fprintf(stderr, "march: ring_buf_make: capacity %lld exceeds the maximum %lld\n",
                (long long)cap, (long long)MARCH_RING_MAX_CAP);
        exit(1);
    }
    /* A 32-bit size_t cannot hold every store up to the maximum: such a cap
     * cannot be allocated, so it is out of memory rather than a wrapped size. */
    if ((uint64_t)cap > (SIZE_MAX - sizeof(march_ring)) / 8) {
        fprintf(stderr, "march: ring_buf_make: out of memory, capacity %lld\n", (long long)cap);
        exit(1);
    }
    march_ring *r = (march_ring *)calloc(1, sizeof(march_ring) + (size_t)cap * 8);
    if (!r) {
        fprintf(stderr, "march: ring_buf_make: out of memory, capacity %lld\n", (long long)cap);
        exit(1);
    }
    r->cap = cap; r->head = 0; r->size = 0;
    void *cell = march_alloc(40);
    ((march_hdr *)cell)->tag = MARCH_RESOURCE_TAG;
    *(void **)((char *)cell + 16) = r;
    *(void (**)(void *))((char *)cell + 24) = march_ring_dtor;
    /* type_id@32 = 0, stored explicitly (march_alloc does not zero); ring
     * cells never go through march_resource_get. */
    *(int64_t *)((char *)cell + 32) = 0;
    return cell;
}

/* Build the (answer, buffer) pair every reader returns.  The pair is a fresh
 * 16+16-byte tuple cell; [cell] goes in raw (rc untouched: the pair now holds
 * the one reference the caller handed us), [answer] is already a uniform
 * word (a niche Option pointer, a List pointer, or a tagged Int). */
static inline void *ring_pair(void *answer, void *cell) {
    void *tup = march_alloc(16 + 16);
    *(void **)((char *)tup + 16) = answer;
    *(void **)((char *)tup + 24) = cell;
    return tup;
}

/* push(rb, x): x arrives as a uniform march_value word. Owned — stored without
 * an incref. Overwriting a full slot decrefs the displaced oldest element.
 * Returns the same cell. */
void *ring_buf_push(void *cell, void *x) {
    march_ring *r = ring_of(cell);
    int64_t old = r->slots[r->head];
    if (old) march_decrc((void *)(uintptr_t)old);
    r->slots[r->head] = (int64_t)(uintptr_t)x;
    r->head = (r->head + 1) % r->cap;
    if (r->size < r->cap) r->size++;
    return cell;
}

/* pop(rb): (Option(a), RingBuf(a)). The oldest element is removed and
 * returned as Option(a) (niche: None=0, Some(v)=v); ownership of the element
 * moves to the caller, the slot is cleared without a decref. */
void *ring_buf_pop(void *cell) {
    march_ring *r = ring_of(cell);
    if (r->size == 0) return ring_pair((void *)0, cell);
    int64_t idx = ring_slot_idx(r, 0);
    void *v = (void *)(uintptr_t)r->slots[idx];
    r->slots[idx] = 0;
    r->size--;
    return ring_pair(v, cell);
}

/* get(rb, i): (Option(a), RingBuf(a)); element at logical index i (0 =
 * oldest). The buffer keeps its reference, so the aliased-out copy is
 * incref'd. */
void *ring_buf_get(void *cell, int64_t i) {
    march_ring *r = ring_of(cell);
    if (i < 0 || i >= r->size) return ring_pair((void *)0, cell);
    void *v = (void *)(uintptr_t)r->slots[ring_slot_idx(r, i)];
    march_incrc(v);
    return ring_pair(v, cell);
}

void *ring_buf_peek_oldest(void *cell) {
    return ring_buf_get(cell, 0);
}

void *ring_buf_peek_newest(void *cell) {
    march_ring *r = ring_of(cell);
    return ring_buf_get(cell, r->size - 1);
}

/* has(rb, i): 1 when logical index i (0 = oldest) holds an element, else 0.
 * Not a March builtin: the compiled reader call sites ask it BEFORE pop/get/
 * peek_* whenever Option(a) is a boxed cell there (lib/tir/llvm_emit.ml,
 * emit_ring_buf_read).  The readers' niche answer cannot say it: a stored
 * element can itself be null (None, Dot, a nullary ctor of any niche-shaped
 * type), and then (None, rb) and (Some(None), rb) are the same words.  Pop
 * and both peeks hold an answer exactly when has(rb, 0); get(rb, i) exactly
 * when has(rb, i).  Borrows the cell. */
int64_t ring_buf_has(void *cell, int64_t i) {
    march_ring *r = ring_of(cell);
    return i >= 0 && i < r->size;
}

/* size(rb), cap(rb): (Int, RingBuf(a)); the Int is low-bit tagged, the
 * tuple-slot convention for scalars. */
void *ring_buf_size(void *cell) {
    return ring_pair(MR_INT_SLOT(ring_of(cell)->size), cell);
}
void *ring_buf_cap(void *cell) {
    return ring_pair(MR_INT_SLOT(ring_of(cell)->cap), cell);
}

/* clear(rb): reset cursors only, return the same cell. Matches the
 * interpreter — the backing array is not zeroed, so any stale references
 * remain owned by the buffer and are released on a later overwrite or when
 * the buffer is released. */
void *ring_buf_clear(void *cell) {
    march_ring *r = ring_of(cell);
    r->head = 0;
    r->size = 0;
    return cell;
}

/* Oldest-to-newest as List(a). Each aliased element is incref'd (the list
 * gets its own references; the buffer keeps its copies). */
static void *ring_elements_as_list(march_ring *r) {
    void *lst = make_nil();
    for (int64_t i = r->size - 1; i >= 0; i--) {
        void *v = (void *)(uintptr_t)r->slots[ring_slot_idx(r, i)];
        march_incrc(v);
        lst = make_cons(v, lst);
    }
    return lst;
}

/* snapshot(rb): (List(a), RingBuf(a)); read the elements out and keep the
 * buffer. */
void *ring_buf_snapshot(void *cell) {
    return ring_pair(ring_elements_as_list(ring_of(cell)), cell);
}

/* to_list(rb): List(a), and the buffer ENDS: our (only) reference is released
 * and the destructor frees the store and decrefs the elements the list did
 * not already take its own references to. */
void *ring_buf_to_list(void *cell) {
    void *lst = ring_elements_as_list(ring_of(cell));
    march_decrc(cell);
    return lst;
}

/* drop(rb): Unit; the buffer ENDS. Returns NULL, the compiled Unit value. */
void *ring_buf_drop(void *cell) {
    march_decrc(cell);
    return (void *)0;
}

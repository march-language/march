/* What the runtime code shared by the native and the browser runtime needs, and
 * the two do differently.  march_runtime_wasm.c defines MARCH_RUNTIME_WASM and
 * its own versions of the MR_ macros before including this.
 *
 * A "slot" is a uniform word: a List head, a closure argument, an Option(Int)
 * Some.  It is pointer-wide in an 8-byte field.  An Int in one is
 * (n << 1) | 1; on wasm32, where that holds 31 bits, a larger one is a box. */
#ifndef MARCH_PORTABLE_H
#define MARCH_PORTABLE_H

#ifndef MARCH_RUNTIME_WASM
#define MR_INT_SLOT(n)    ((void *)(intptr_t)(((int64_t)(n) << 1) | 1))
#define MR_SLOT_INT(w)    ((int64_t)((intptr_t)(w) >> 1))
/* A slot word that is an Int, but may be a raw one (an erased flow). */
#define MR_ELEM_INT(w)    ((((uintptr_t)(w)) & 1u) ? MR_SLOT_INT(w) : (int64_t)(intptr_t)(w))
#define MR_IS_INT(w)      ((((uintptr_t)(w)) & 1u) != 0)
#define MR_IS_INT_BOX(w)  ((void)(w), 0)
/* A Float as the compiler passes it to record_put: its bits; on wasm32, whose
 * slots hold 32 bits, a march_alloc_float box. */
#define MR_ARG_FLOAT_BITS(bits) (bits)
/* What reading a Float field of unknown type gives, from the field's bits. */
#define MR_FLOAT_RESULT(bits)   ((void *)(intptr_t)(bits))
#define MR_REALLOC(p, used, n) realloc((p), (n))
/* A per-thread scratch buffer larger than this is given back after use. */
#define MR_SCRATCH_KEEP   (1u << 20)
/* An object whose payload holds no pointers. */
#define MR_ALLOC_SCALAR(n) march_alloc(n)
/* [v] is a static that keeps a March value or malloc'd block between calls. */
#define MR_ROOT(v)        ((void)0)
/* march_alloc returns 16-byte aligned memory, which vector code relies on. */
#define MR_VECTOR_ALIGN   1
#endif

/* "00" .. "99": two decimal digits per step. */
static const char march_dec_pairs[201] =
    "00010203040506070809101112131415161718192021222324252627282930313233343536373839"
    "40414243444546474849505152535455565758596061626364656667686970717273747576777879"
    "8081828384858687888990919293949596979899";

#endif

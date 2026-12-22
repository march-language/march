/* runtime/march_extras.c — Vault, crypto, base64, UUID, sys, and other builtins.
 *
 * This file provides runtime implementations for March standard-library
 * builtins that are not in march_runtime.c or march_http.c.
 *
 * Implemented here:
 *   - Vault (in-memory named hash tables — ETS-like)
 *   - SHA-256, HMAC-SHA256, PBKDF2-SHA256 (via CommonCrypto on Apple; pure-C elsewhere)
 *   - Base64 encode/decode (march_ wrappers)
 *   - Random bytes (arc4random_buf / /dev/urandom)
 *   - UUID v4
 *   - sys_* builtins (uptime, cpu_count, heap_bytes, word_size, gc_counts, actor_count)
 *   - sys_os / sys_arch (lowercase uname-derived Strings)
 *   - SHA-512 (pure C)
 */

#include "march_runtime.h"
#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include "march_ctx_escape.h"
#include <stdarg.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/types.h>
#include <stdatomic.h>
#include <sched.h>
#include <sys/utsname.h>

#ifdef __APPLE__
#  include <sys/sysctl.h>
#  include <mach/mach.h>
#  include <CommonCrypto/CommonCrypto.h>
#  include <CommonCrypto/CommonDigest.h>
#  include <CommonCrypto/CommonHMAC.h>
#  include <CommonCrypto/CommonKeyDerivation.h>
#  define HAS_COMMON_CRYPTO 1
#else
#  include <sys/sysinfo.h>
#  if defined(__linux__)
#    include <sys/random.h>   /* getrandom, for march_random_int */
#  endif
#  define HAS_COMMON_CRYPTO 0
#endif

/* ── SHA-256 (pure C fallback when CommonCrypto unavailable) ──────────── */

#if !HAS_COMMON_CRYPTO

#define ROTR32(x, n) (((x) >> (n)) | ((x) << (32 - (n))))
#define SHR(x, n)    ((x) >> (n))
#define CH(x,y,z)    (((x)&(y))^(~(x)&(z)))
#define MAJ(x,y,z)   (((x)&(y))^((x)&(z))^((y)&(z)))
#define EP0(x)       (ROTR32(x,2)^ROTR32(x,13)^ROTR32(x,22))
#define EP1(x)       (ROTR32(x,6)^ROTR32(x,11)^ROTR32(x,25))
#define SIG0(x)      (ROTR32(x,7)^ROTR32(x,18)^SHR(x,3))
#define SIG1(x)      (ROTR32(x,17)^ROTR32(x,19)^SHR(x,10))

static const uint32_t sha256_K[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,
    0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,
    0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,
    0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,
    0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,
    0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,
    0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,
    0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,
    0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};

static void sha256_transform(uint32_t H[8], const uint8_t blk[64]) {
    uint32_t W[64], a,b,c,d,e,f,g,h,T1,T2;
    for (int i = 0; i < 16; i++)
        W[i] = ((uint32_t)blk[4*i]<<24)|((uint32_t)blk[4*i+1]<<16)|
               ((uint32_t)blk[4*i+2]<<8)|(uint32_t)blk[4*i+3];
    for (int i = 16; i < 64; i++)
        W[i] = SIG1(W[i-2])+W[i-7]+SIG0(W[i-15])+W[i-16];
    a=H[0];b=H[1];c=H[2];d=H[3];e=H[4];f=H[5];g=H[6];h=H[7];
    for (int i = 0; i < 64; i++) {
        T1=h+EP1(e)+CH(e,f,g)+sha256_K[i]+W[i];
        T2=EP0(a)+MAJ(a,b,c);
        h=g;g=f;f=e;e=d+T1;d=c;c=b;b=a;a=T1+T2;
    }
    H[0]+=a;H[1]+=b;H[2]+=c;H[3]+=d;
    H[4]+=e;H[5]+=f;H[6]+=g;H[7]+=h;
}

static void sha256_raw(const uint8_t *data, size_t len, uint8_t out[32]) {
    uint32_t H[8] = {
        0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
        0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19
    };
    uint8_t block[64]; size_t i = 0;
    for (; i + 64 <= len; i += 64) sha256_transform(H, data + i);
    size_t rem = len - i;
    memset(block,0,64); memcpy(block, data+i, rem);
    block[rem] = 0x80;
    uint64_t bits = (uint64_t)len * 8;
    if (rem >= 56) { sha256_transform(H,block); memset(block,0,64); }
    block[56]=(uint8_t)(bits>>56);block[57]=(uint8_t)(bits>>48);
    block[58]=(uint8_t)(bits>>40);block[59]=(uint8_t)(bits>>32);
    block[60]=(uint8_t)(bits>>24);block[61]=(uint8_t)(bits>>16);
    block[62]=(uint8_t)(bits>>8); block[63]=(uint8_t)bits;
    sha256_transform(H,block);
    for (int j=0;j<8;j++){
        out[4*j]=(uint8_t)(H[j]>>24);out[4*j+1]=(uint8_t)(H[j]>>16);
        out[4*j+2]=(uint8_t)(H[j]>>8);out[4*j+3]=(uint8_t)(H[j]);
    }
}

static void hmac_sha256_raw(const uint8_t *key, size_t klen,
                             const uint8_t *msg, size_t mlen,
                             uint8_t out[32]) {
    uint8_t K[64], ipad[64], opad[64], tmp[32];
    if (klen > 64) { sha256_raw(key, klen, K); klen = 32; key = K; }
    memset(ipad,0x36,64); memset(opad,0x5c,64);
    for (size_t i=0;i<klen;i++){ipad[i]^=key[i];opad[i]^=key[i];}
    /* inner = sha256(ipad || msg) */
    size_t ilen = 64 + mlen;
    uint8_t *ibuf = malloc(ilen);
    memcpy(ibuf, ipad, 64); memcpy(ibuf+64, msg, mlen);
    sha256_raw(ibuf, ilen, tmp); free(ibuf);
    /* outer = sha256(opad || inner) */
    uint8_t obuf[64+32];
    memcpy(obuf, opad, 64); memcpy(obuf+64, tmp, 32);
    sha256_raw(obuf, 64+32, out);
}

static void pbkdf2_sha256_raw(const uint8_t *pass, size_t plen,
                               const uint8_t *salt, size_t slen,
                               uint64_t iters, uint32_t dklen,
                               uint8_t *dk) {
    /* Single PRF block (dklen <= 32) */
    uint8_t *u = malloc(slen + 4);
    memcpy(u, salt, slen);
    u[slen]=0;u[slen+1]=0;u[slen+2]=0;u[slen+3]=1;
    uint8_t U[32], T[32];
    hmac_sha256_raw(pass, plen, u, slen+4, U);
    free(u);
    memcpy(T, U, 32);
    for (uint64_t i=1; i<iters; i++) {
        hmac_sha256_raw(pass, plen, U, 32, U);
        for (int j=0;j<32;j++) T[j]^=U[j];
    }
    memcpy(dk, T, dklen < 32 ? dklen : 32);
}

#endif /* !HAS_COMMON_CRYPTO */

/* ── Platform SHA-256 / HMAC / PBKDF2 wrappers ───────────────────────── */

static void do_sha256(const uint8_t *data, size_t len, uint8_t out[32]) {
#if HAS_COMMON_CRYPTO
    CC_SHA256(data, (CC_LONG)len, out);
#else
    sha256_raw(data, len, out);
#endif
}

static void do_hmac_sha256(const uint8_t *key, size_t klen,
                            const uint8_t *msg, size_t mlen,
                            uint8_t out[32]) {
#if HAS_COMMON_CRYPTO
    CCHmac(kCCHmacAlgSHA256, key, klen, msg, mlen, out);
#else
    hmac_sha256_raw(key, klen, msg, mlen, out);
#endif
}

static void do_pbkdf2_sha256(const uint8_t *pass, size_t plen,
                              const uint8_t *salt, size_t slen,
                              uint64_t iters, uint32_t dklen,
                              uint8_t *dk) {
#if HAS_COMMON_CRYPTO
    CCKeyDerivationPBKDF(kCCPBKDF2, (const char *)pass, plen,
                         salt, slen, kCCPRFHmacAlgSHA256,
                         (uint)iters, dk, dklen);
#else
    pbkdf2_sha256_raw(pass, plen, salt, slen, iters, dklen, dk);
#endif
}

/* ── Random bytes ─────────────────────────────────────────────────────── */

static void platform_random_bytes(uint8_t *buf, size_t n) {
#ifdef __APPLE__
    arc4random_buf(buf, n);
#else
    int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        size_t got = 0;
        while (got < n) {
            ssize_t r = read(fd, buf + got, n - got);
            if (r <= 0) break;
            got += (size_t)r;
        }
        close(fd);
    }
#endif
}

/* ── Base64 (using the existing base64.c encoder) ─────────────────────── */

/* Forward-declare the low-level function from base64.c */
int base64_encode(const uint8_t *in, size_t len, char *out, size_t out_sz);

/* Decode table: -1 = invalid, -2 = padding, 0-63 = value */
static int b64_decode_table[256];
static pthread_once_t b64_decode_init_once = PTHREAD_ONCE_INIT;

static void b64_decode_init(void) {
    memset(b64_decode_table, -1, sizeof(b64_decode_table));
    const char *enc = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (int i = 0; i < 64; i++)
        b64_decode_table[(unsigned char)enc[i]] = i;
    b64_decode_table[(unsigned char)'='] = -2;
}

/* ── Bytes(List(Int)) helpers ─────────────────────────────────────────── */

/* Create a Bytes(payload) wrapper.  Transfers ownership of payload.
 * The wrapper cell layout is unchanged from the Bytes(List(Int)) era — a
 * one-field boxed ADT cell with field 0 at offset 16 — only the payload's
 * type changed, from a cons spine to a march_string.  Keeping the cell is
 * deliberate: lib/tir/repr.ml, llvm_case.ml and drop.ml all encode
 * assumptions about this shape.  See
 * specs/plans/2026-08-10-array-backed-bytes-design.md. */
static void *bytes_wrap(void *payload) {
    void *b = march_alloc(16 + 8);       /* hdr(16) + ptr(8) */
    /* tag stays 0 = Bytes ctor */
    ((march_hdr *)b)->pad = march_bytes_type_id();
    *(void **)((char *)b + 16) = payload;
    return b;
}

/* Build a Bytes from raw bytes.  Returns owned reference.
 *
 * This used to allocate one ~32-byte cons cell PER BYTE, so a 12 MB
 * march_gzip_decode allocated ~12M cells (hundreds of MB) before any March
 * code ran.  march_string_lit is one allocation and one memcpy. */
static void *bytes_from_raw(const uint8_t *data, size_t len) {
    return bytes_wrap(march_string_lit((const char *)data, (int64_t)len));
}

/* Extract raw bytes from a Bytes value. Returns malloc'd buffer, sets
 * *out_len. Caller must free.
 *
 * The payload is already contiguous, so this is a single memcpy where it used
 * to be two full spine walks (one to count, one to copy).  The copy is kept
 * rather than borrowing march_string::data directly because every caller here
 * free()s the result and several mutate it in place; a borrowing variant is a
 * separate, larger change to those call sites. */
static uint8_t *bytes_to_raw(void *bytes_val, size_t *out_len) {
    /* Bytes(payload): field 0 at offset 16 is the march_string. */
    march_string *ms = *(march_string **)((char *)bytes_val + 16);
    size_t n = ms ? (size_t)ms->len : 0;
    uint8_t *buf = malloc(n > 0 ? n : 1);
    if (!buf) { *out_len = 0; return NULL; }
    if (n > 0) memcpy(buf, ms->data, n);
    *out_len = n;
    return buf;
}

/* Bytes -> NativeU8Arr.  A COPY, not a view: march_string keeps its data at
 * +24 and is malloc'd, while native arrays put data at +32 with a 16-byte
 * alignment guarantee and an elem_kind byte.  The layouts cannot be aliased;
 * see specs/plans/2026-08-10-array-backed-bytes-design.md. O(n) memcpy.
 * Not static: called directly as a March builtin (bytes_to_u8_arr), matching
 * the native_*_arr_* naming convention (llvm_builtins.ml, c_name = None). */
void *bytes_to_u8_arr(void *b) {
    march_string *s = *(march_string **)((char *)b + 16); /* Bytes payload */
    int64_t len = s ? s->len : 0;
    void *arr = native_u8_arr_alloc_raw(len);
    if (len > 0) memcpy((char *)arr + NATIVE_ARR_HDR, s->data, (size_t)len);
    return arr;
}

/* NativeU8Arr -> Bytes.  MUST wrap through bytes_wrap: the one-field boxed
 * cell shape is load-bearing for repr.ml / llvm_case.ml / drop.ml, and
 * hand-rolling it previously produced a compiled-only Bytes.concat
 * miscompile. Not static, for the same reason as bytes_to_u8_arr above. */
void *u8_arr_to_bytes(void *arr) {
    int64_t len = *(int64_t *)((char *)arr + 16);
    march_string *s = march_string_alloc(len);
    if (len > 0) memcpy(s->data, (char *)arr + NATIVE_ARR_HDR, (size_t)len);
    s->data[len] = '\0';
    return bytes_wrap(s);
}

/* bytes_from_list(List(Int)) -> Bytes: the builtin behind Bytes.from_list.
 * One pass to count, one to check and copy, straight into the String: the
 * March version built a one-character String per byte and joined them
 * (~39 ns a byte).  A value outside 0..255 panics naming Bytes.from_list,
 * with the message the interpreter (eval_builtins.ml) and the JS runtime
 * (march_runtime.mjs) give; specs/progress/2026-12-12-bytes-from-list-native.md.
 * List Int elements are decoded as native_*_arr_from_list decodes them. */
void march_panic_user(void *s);   /* march_runtime.c: a `panic(msg)` */

void *march_bytes_from_list(void *lst) {
    int64_t n = 0;
    for (void *p = lst; p && ((march_hdr *)p)->tag == 1;
         p = *(void **)((char *)p + 24)) n++;
    march_string *s = march_string_alloc(n);
    int64_t i = 0;
    for (void *p = lst; p && ((march_hdr *)p)->tag == 1;
         p = *(void **)((char *)p + 24)) {
        int64_t raw = *(int64_t *)((char *)p + 16);
        int64_t v = (raw & 1) ? (raw >> 1) : raw;
        if (v < 0 || v > 255) {
            char msg[96];
            snprintf(msg, sizeof msg, "Bytes.from_list: %lld is not a byte (0..255)", (long long)v);
            march_panic_user(march_string_lit(msg, (int64_t)strlen(msg)));
        }
        s->data[i++] = (char)(uint8_t)v;
    }
    s->data[n] = '\0';
    return bytes_wrap(s);
}

/* Extract bytes from a march_string.  Returns malloc'd buffer. */
static uint8_t *string_to_raw(void *str, size_t *out_len) {
    march_string *ms = (march_string *)str;
    uint8_t *buf = malloc(ms->len > 0 ? ms->len : 1);
    memcpy(buf, ms->data, ms->len);
    *out_len = (size_t)ms->len;
    return buf;
}

/* ── Result helpers ───────────────────────────────────────────────────── */

static void *make_ok(void *val) {
    void *r = march_alloc(16 + 8);
    /* tag stays 0 = Ok */
    *(void **)((char *)r + 16) = val;
    return r;
}

static void *make_err_str(const char *msg) {
    void *s = march_string_lit(msg, (int64_t)strlen(msg));
    void *r = march_alloc(16 + 8);
    *(int32_t *)((char *)r + 8) = 1;   /* tag = 1 = Err */
    *(void **)((char *)r + 16) = s;
    return r;
}

/* ── Option helpers — NICHE encoding (None=0, Some(v)=v).
 * All March values in ptr slots are either tagged scalars (odd-bit, nonzero)
 * or heap pointers (even, nonzero from march_alloc).  The only exceptions are
 * Float 0.0 (bitcast to 0) and Unit (inttoptr 0 = null), which are stored
 * through separate boxed Option paths and never reach make_some/make_none. */

static void *make_some(void *val) { return val; }
static void *make_none(void) { return (void *)0; }

/* ── Kind-aware Option helpers for march_record_get ─────────────────────────
 * Kind chars match shape_kind_char in llvm_emit.ml:
 *   'i' = Int/Bool/Unit/Atom (tagged (raw<<1)|1, always odd, nonzero)
 *   'p' = String/List/heap ptr (nonzero march_alloc address)
 *   'f' = Float (raw IEEE754 bits)
 *   'g' = generic/TVar
 *
 * ALL kinds use the NICHE encoding (None = 0, Some(v) = v).  record_get's
 * March type is Option(a) with an ERASED payload, and the compiled side
 * decodes erased Options with the niche convention everywhere (emit_case's
 * abstract-arg niche path, ensure_adt_eq_fn, the erased alloc paths).  The
 * previous boxed cells for 'f'/'g' were misread by those niche decoders as
 * Some(cell) — the cell then flowed on as a "record" and every downstream
 * record_get/record_entries panicked with "no record shape metadata"
 * (74 depot failures).  Niche-encoding costs the two known erased-niche edge
 * cases (Float 0.0 and raw-0 Unit read as None) — the same trade the
 * compiled convention already makes; consistency wins. */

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

/* ── Hex encoding ─────────────────────────────────────────────────────── */

static void bytes_to_hex(const uint8_t *b, size_t n, char *out) {
    static const char hex[] = "0123456789abcdef";
    for (size_t i = 0; i < n; i++) {
        out[2*i]   = hex[b[i] >> 4];
        out[2*i+1] = hex[b[i] & 0xf];
    }
    out[2*n] = '\0';
}

/* ── march_sha1_bytes ───────────────────────────────────────────────── */

/* Forward declaration from sha1.c */
void sha1(const uint8_t *msg, size_t len, uint8_t out[20]);

/* Takes a Bytes and returns a Bytes of the 20-byte SHA-1 hash.  (It used to
 * read its argument as a String; its only caller, UUID.v5, passes Bytes, so
 * compiled UUID.v5 read the Bytes box as a march_string and crashed.) */
void *march_sha1_bytes(void *b) {
    size_t len;
    uint8_t *bytes = bytes_to_raw(b, &len);
    uint8_t hash[20];
    sha1(bytes, len, hash);
    free(bytes);
    return bytes_from_raw(hash, 20);
}

/* ── march_sha256 ────────────────────────────────────────────────────── */

/* Is [v] (a String or a Bytes, statically unknown here) the Bytes cell?
 *
 * Both are boxed: a String is { rc; int64 len; data... }, a Bytes is the
 * one-field ctor { rc; int32 tag = 0; int32 pad; march_string* }.  So the
 * word at offset 8 is the String's length or the Bytes' tag+pad.  The pad
 * word is 0 for a Bytes the C runtime built (bytes_wrap) but carries the
 * boxed-ADT type id for one the compiler built (llvm_data.ml emit_store_tag,
 * since 2026-09-11), so accept either.  The type_defs name is "Bytes.Bytes"
 * normally and bare "Bytes" when bytes.march is itself the entry module.
 * A String can only match with a length whose low 32 bits are 0 and whose
 * high 32 bits are 0 (the empty string, which has no payload either way) or
 * one of those negative ids (impossible: len >= 0). */
static int is_bytes_value(void *v) {
    static int32_t id_q = 0, id_bare = 0;
    const march_hdr *h = (const march_hdr *)v;
    return h->tag == 0 && (h->pad == 0
                           || h->pad == march_type_id_memo(&id_q, "Bytes.Bytes")
                           || h->pad == march_type_id_memo(&id_bare, "Bytes"));
}

/* Raw bytes of a String or a Bytes value (malloc'd; caller frees). */
static uint8_t *string_or_bytes_to_raw(void *data, size_t *out_len) {
    if (is_bytes_value(data)) return bytes_to_raw(data, out_len);
    return string_to_raw(data, out_len);
}

/* Takes a String (or Bytes) and returns a 64-char lowercase hex String */
void *march_sha256(void *data) {
    size_t len;
    uint8_t *bytes = string_or_bytes_to_raw(data, &len);
    uint8_t hash[32];
    do_sha256(bytes, len, hash);
    free(bytes);
    char hex[65];
    bytes_to_hex(hash, 32, hex);
    return march_string_lit(hex, 64);
}

/* Takes a Bytes and returns a 64-char lowercase hex String: the C entry for
 * the bare `sha256 : Bytes -> String` builtin (llvm_builtins.ml), whose
 * argument is Bytes by its static type, so no is_bytes_value guess is needed
 * here. Same output domain as march_sha256 / the interpreter's
 * Digestif.to_hex arm; for a raw 32-byte digest see march_hmac_sha256_bytes. */
void *march_sha256_of_bytes(void *b) {
    size_t len;
    uint8_t *bytes = bytes_to_raw(b, &len);
    uint8_t hash[32];
    do_sha256(bytes, len, hash);
    free(bytes);
    char hex[65];
    bytes_to_hex(hash, 32, hex);
    return march_string_lit(hex, 64);
}

/* ── march_sha512 ────────────────────────────────────────────────────── */

/* FIPS 180-4 SHA-512.  A copy of the one in tweetnacl.c, which is static and
 * only linked into hot-reload builds; march_sha512 used to be a stub that
 * returned the SHA-256 digest, so compiled Crypto.sha512 disagreed with the
 * interpreter's (Digestif) on every input. */
static const uint64_t SHA512_K[80] = {
    0x428a2f98d728ae22ULL,0x7137449123ef65cdULL,0xb5c0fbcfec4d3b2fULL,0xe9b5dba58189dbbcULL,
    0x3956c25bf348b538ULL,0x59f111f1b605d019ULL,0x923f82a4af194f9bULL,0xab1c5ed5da6d8118ULL,
    0xd807aa98a3030242ULL,0x12835b0145706fbeULL,0x243185be4ee4b28cULL,0x550c7dc3d5ffb4e2ULL,
    0x72be5d74f27b896fULL,0x80deb1fe3b1696b1ULL,0x9bdc06a725c71235ULL,0xc19bf174cf692694ULL,
    0xe49b69c19ef14ad2ULL,0xefbe4786384f25e3ULL,0x0fc19dc68b8cd5b5ULL,0x240ca1cc77ac9c65ULL,
    0x2de92c6f592b0275ULL,0x4a7484aa6ea6e483ULL,0x5cb0a9dcbd41fbd4ULL,0x76f988da831153b5ULL,
    0x983e5152ee66dfabULL,0xa831c66d2db43210ULL,0xb00327c898fb213fULL,0xbf597fc7beef0ee4ULL,
    0xc6e00bf33da88fc2ULL,0xd5a79147930aa725ULL,0x06ca6351e003826fULL,0x142929670a0e6e70ULL,
    0x27b70a8546d22ffcULL,0x2e1b21385c26c926ULL,0x4d2c6dfc5ac42aedULL,0x53380d139d95b3dfULL,
    0x650a73548baf63deULL,0x766a0abb3c77b2a8ULL,0x81c2c92e47edaee6ULL,0x92722c851482353bULL,
    0xa2bfe8a14cf10364ULL,0xa81a664bbc423001ULL,0xc24b8b70d0f89791ULL,0xc76c51a30654be30ULL,
    0xd192e819d6ef5218ULL,0xd69906245565a910ULL,0xf40e35855771202aULL,0x106aa07032bbd1b8ULL,
    0x19a4c116b8d2d0c8ULL,0x1e376c085141ab53ULL,0x2748774cdf8eeb99ULL,0x34b0bcb5e19b48a8ULL,
    0x391c0cb3c5c95a63ULL,0x4ed8aa4ae3418acbULL,0x5b9cca4f7763e373ULL,0x682e6ff3d6b2b8a3ULL,
    0x748f82ee5defb2fcULL,0x78a5636f43172f60ULL,0x84c87814a1f0ab72ULL,0x8cc702081a6439ecULL,
    0x90befffa23631e28ULL,0xa4506cebde82bde9ULL,0xbef9a3f7b2c67915ULL,0xc67178f2e372532bULL,
    0xca273eceea26619cULL,0xd186b8c721c0c207ULL,0xeada7dd6cde0eb1eULL,0xf57d4f7fee6ed178ULL,
    0x06f067aa72176fbaULL,0x0a637dc5a2c898a6ULL,0x113f9804bef90daeULL,0x1b710b35131c471bULL,
    0x28db77f523047d84ULL,0x32caab7b40c72493ULL,0x3c9ebe0a15c9bebcULL,0x431d67c49c100d4cULL,
    0x4cc5d4becb3e42b6ULL,0x597f299cfc657e2aULL,0x5fcb6fab3ad6faecULL,0x6c44198c4a475817ULL
};

static uint64_t sha512_ror(uint64_t x, int n) { return (x >> n) | (x << (64 - n)); }

static void sha512_compress(uint64_t h[8], const uint8_t blk[128]) {
    uint64_t w[80], a, b, c, d, e, f, g, hh, t1, t2;
    for (int i = 0; i < 16; i++) {
        w[i] = 0;
        for (int j = 0; j < 8; j++) w[i] = (w[i] << 8) | blk[i * 8 + j];
    }
    for (int i = 16; i < 80; i++)
        w[i] = (sha512_ror(w[i-2],19) ^ sha512_ror(w[i-2],61) ^ (w[i-2] >> 6))
             + w[i-7]
             + (sha512_ror(w[i-15],1) ^ sha512_ror(w[i-15],8) ^ (w[i-15] >> 7))
             + w[i-16];
    a = h[0]; b = h[1]; c = h[2]; d = h[3]; e = h[4]; f = h[5]; g = h[6]; hh = h[7];
    for (int i = 0; i < 80; i++) {
        t1 = hh + (sha512_ror(e,14) ^ sha512_ror(e,18) ^ sha512_ror(e,41))
                + ((e & f) ^ (~e & g)) + SHA512_K[i] + w[i];
        t2 = (sha512_ror(a,28) ^ sha512_ror(a,34) ^ sha512_ror(a,39))
                + ((a & b) ^ (a & c) ^ (b & c));
        hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] += a; h[1] += b; h[2] += c; h[3] += d;
    h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
}

static void sha512_raw(const uint8_t *m, size_t len, uint8_t out[64]) {
    uint64_t h[8] = {
        0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL, 0x3c6ef372fe94f82bULL,
        0xa54ff53a5f1d36f1ULL, 0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL,
        0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL };
    size_t off = 0;
    for (; len - off >= 128; off += 128) sha512_compress(h, m + off);
    /* Final block(s): the tail, 0x80, zero padding, 128-bit bit length. */
    uint8_t tail[256] = {0};
    size_t rem = len - off;
    if (rem > 0) memcpy(tail, m + off, rem);
    tail[rem] = 0x80;
    size_t tlen = (rem < 112) ? 128 : 256;
    uint64_t bits = (uint64_t)len * 8;   /* high 64 bits of the length stay 0 */
    for (int i = 0; i < 8; i++) tail[tlen - 1 - i] = (uint8_t)(bits >> (8 * i));
    sha512_compress(h, tail);
    if (tlen == 256) sha512_compress(h, tail + 128);
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++)
            out[i * 8 + j] = (uint8_t)(h[i] >> (56 - 8 * j));
}

/* Takes a String (or Bytes) and returns a 128-char lowercase hex String */
void *march_sha512(void *data) {
    size_t len;
    uint8_t *bytes = string_or_bytes_to_raw(data, &len);
    uint8_t hash[64];
    sha512_raw(bytes, len, hash);
    free(bytes);
    char hex[129];
    bytes_to_hex(hash, 64, hex);
    return march_string_lit(hex, 128);
}

/* ── march_md5 ───────────────────────────────────────────────────────── */

/* RFC 1321 MD5 — portable pure-C implementation.
 * Returns the 32-character lowercase hex digest of the input string. */
static void md5_raw(const uint8_t *msg, size_t len, uint8_t out[16]) {
    uint32_t s[64] = {
        7,12,17,22, 7,12,17,22, 7,12,17,22, 7,12,17,22,
        5, 9,14,20, 5, 9,14,20, 5, 9,14,20, 5, 9,14,20,
        4,11,16,23, 4,11,16,23, 4,11,16,23, 4,11,16,23,
        6,10,15,21, 6,10,15,21, 6,10,15,21, 6,10,15,21
    };
    uint32_t K[64] = {
        0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,
        0xa8304613,0xfd469501,0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,
        0x6b901122,0xfd987193,0xa679438e,0x49b40821,0xf61e2562,0xc040b340,
        0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
        0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,
        0x676f02d9,0x8d2a4c8a,0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,
        0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,0x289b7ec6,0xeaa127fa,
        0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
        0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,
        0xffeff47d,0x85845dd1,0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,
        0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391
    };
    uint32_t a0=0x67452301,b0=0xefcdab89,c0=0x98badcfe,d0=0x10325476;
    size_t orig_len = len;
    size_t new_len = len + 1;
    while (new_len % 64 != 56) new_len++;
    new_len += 8;
    uint8_t *m = (uint8_t *)calloc(new_len, 1);
    memcpy(m, msg, len);
    m[len] = 0x80;
    uint64_t bits = (uint64_t)orig_len * 8;
    memcpy(m + new_len - 8, &bits, 8);
    for (size_t off = 0; off < new_len; off += 64) {
        uint32_t M[16];
        memcpy(M, m + off, 64);
        uint32_t A=a0,B=b0,C=c0,D=d0,F,g;
        for (uint32_t i=0;i<64;i++){
            if(i<16){F=(B&C)|(~B&D);g=i;}
            else if(i<32){F=(D&B)|(~D&C);g=(5*i+1)%16;}
            else if(i<48){F=B^C^D;g=(3*i+5)%16;}
            else{F=C^(B|(~D));g=(7*i)%16;}
            F=F+A+K[i]+M[g];
            A=D;D=C;C=B;
            B=B+((F<<s[i])|(F>>(32-s[i])));
        }
        a0+=A;b0+=B;c0+=C;d0+=D;
    }
    free(m);
    uint32_t digest[4]={a0,b0,c0,d0};
    memcpy(out,digest,16);
}

void *march_md5(void *data) {
    size_t len;
    uint8_t *bytes = string_to_raw(data, &len);
    uint8_t hash[16];
    md5_raw(bytes, len, hash);
    free(bytes);
    char hex[33];
    bytes_to_hex(hash, 16, hex);
    return march_string_lit(hex, 32);
}

/* ── march_hmac_sha256 ───────────────────────────────────────────────── */

/* Takes key:String, msg:String, returns Result(Bytes, String) */
void *march_hmac_sha256(void *key, void *msg) {
    size_t klen, mlen;
    uint8_t *kbytes = string_to_raw(key, &klen);
    uint8_t *mbytes = string_to_raw(msg, &mlen);
    uint8_t out[32];
    do_hmac_sha256(kbytes, klen, mbytes, mlen, out);
    free(kbytes); free(mbytes);
    void *bval = bytes_from_raw(out, 32);
    return make_ok(bval);
}

/* ── march_hmac_sha256_bytes ─────────────────────────────────────────── */

/* Takes key:Bytes, msg:Bytes, returns bare Bytes (raw 32-byte MAC).
 * Bytes-domain variant for HKDF-style constructions where the key is
 * raw key material that must never round-trip through a String. */
void *march_hmac_sha256_bytes(void *key, void *msg) {
    size_t klen, mlen;
    uint8_t *kbytes = bytes_to_raw(key, &klen);
    uint8_t *mbytes = bytes_to_raw(msg, &mlen);
    uint8_t out[32];
    do_hmac_sha256(kbytes, klen, mbytes, mlen, out);
    free(kbytes); free(mbytes);
    return bytes_from_raw(out, 32);
}

/* ── march_pbkdf2_sha256 ─────────────────────────────────────────────── */

/* Takes pass:String, salt:Bytes, iters:Int, dklen:Int.
 * Returns Result(Bytes, String). */
void *march_pbkdf2_sha256(void *pass, void *salt, int64_t iters, int64_t dklen) {
    if (dklen <= 0 || dklen > 1024 || iters <= 0) {
        return make_err_str("pbkdf2_sha256: invalid parameters");
    }
    size_t plen, slen;
    uint8_t *pbytes = string_to_raw(pass, &plen);
    uint8_t *sbytes = bytes_to_raw(salt, &slen);
    uint8_t *dk = malloc((size_t)dklen);
    do_pbkdf2_sha256(pbytes, plen, sbytes, slen, (uint64_t)iters, (uint32_t)dklen, dk);
    free(pbytes); free(sbytes);
    void *bval = bytes_from_raw(dk, (size_t)dklen);
    free(dk);
    return make_ok(bval);
}

/* ── march_base64_encode ─────────────────────────────────────────────── */

/* Takes Bytes or String, returns String (base64 encoded). */
void *march_base64_encode(void *input) {
    size_t len;
    uint8_t *raw = string_or_bytes_to_raw(input, &len);

    size_t out_sz = ((len + 2) / 3) * 4 + 2;
    char *out_buf = malloc(out_sz);
    int written = base64_encode(raw, len, out_buf, out_sz);
    free(raw);
    if (written < 0) { free(out_buf); return march_string_lit("", 0); }
    void *s = march_string_lit(out_buf, (int64_t)written);
    free(out_buf);
    return s;
}

/* ── march_base64_decode ─────────────────────────────────────────────── */

/* Takes String (base64), returns Result(Bytes, String) — must match the
 * `base64_decode`/`stdlib_base64_decode` builtin type in typecheck.ml and
 * llvm_emit.ml.  This previously built Option(Bytes) (make_some/make_none),
 * whose ctor tags read back inverted under Result (Some=1=Err, None=0=Ok),
 * so every compiled decode "failed" with Err of garbage. */
void *march_base64_decode(void *str) {
    pthread_once(&b64_decode_init_once, b64_decode_init);
    march_string *ms = (march_string *)str;
    const uint8_t *src = (const uint8_t *)ms->data;
    size_t slen = (size_t)ms->len;

    /* Strict RFC 4648, as the interpreter's base64_decode
     * (lib/eval/eval_net.ml): the length is a multiple of 4, and `=` is
     * only the last one or two bytes.  Any other byte outside the alphabet,
     * whitespace included, is an invalid character. */
    if (slen % 4 != 0) {
        char msg[96];
        snprintf(msg, sizeof msg,
                 "base64_decode: input length %zu is not a multiple of 4", slen);
        return make_err_str(msg);
    }
    size_t pad = 0;
    while (pad < slen && pad < 3 && src[slen - 1 - pad] == '=') pad++;
    if (pad > 2)
        return make_err_str("base64_decode: too much padding (more than 2 '=' characters)");

    uint8_t *out = malloc(slen > 0 ? slen : 1);
    size_t out_i = 0;
    uint32_t buf = 0; int bits = 0;
    for (size_t i = 0; i < slen - pad; i++) {
        int v = b64_decode_table[src[i]];
        if (v < 0) { free(out); return make_err_str("base64_decode: invalid character"); }
        buf = (buf << 6) | (uint32_t)v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            out[out_i++] = (uint8_t)(buf >> bits);
            buf &= (1u << bits) - 1;
        }
    }
    void *bval = bytes_from_raw(out, out_i);
    free(out);
    return make_ok(bval);
}

/* ── march_random_bytes ──────────────────────────────────────────────── */

void *march_random_bytes(int64_t n) {
    if (n <= 0) return bytes_from_raw(NULL, 0);
    uint8_t *buf = malloc((size_t)n);
    platform_random_bytes(buf, (size_t)n);
    void *result = bytes_from_raw(buf, (size_t)n);
    free(buf);
    return result;
}

/* ── march_random_int ────────────────────────────────────────────────── */

/* 64 random bits from the OS generator: arc4random on Darwin (userspace
 * ChaCha20, no syscall), getrandom on Linux, /dev/urandom elsewhere.  Kept
 * stateless on purpose: a per-thread generator would need TLS, which has a
 * documented Darwin hazard here (see vault_stripe_of_self). */
static uint64_t random_u64(void) {
    uint64_t r = 0;
#if defined(__APPLE__)
    arc4random_buf(&r, sizeof r);
#elif defined(__linux__)
    if (getrandom(&r, sizeof r, 0) != (ssize_t)sizeof r)
        platform_random_bytes((uint8_t *)&r, sizeof r);
#else
    platform_random_bytes((uint8_t *)&r, sizeof r);
#endif
    return r;
}

/* random_int(lo, hi): uniform in [lo, hi] (inclusive), no allocation.
 * Rejection sampling removes modulo bias: draws below 2^64 mod n are
 * retried, which happens with probability < n / 2^64.  hi < lo returns lo. */
int64_t march_random_int(int64_t lo, int64_t hi) {
    if (hi <= lo) return lo;
    uint64_t span = (uint64_t)hi - (uint64_t)lo;   /* hi - lo, no overflow */
    if (span == UINT64_MAX) return (int64_t)random_u64();
    uint64_t n = span + 1;
    uint64_t threshold = (0 - n) % n;              /* 2^64 mod n */
    uint64_t r;
    do { r = random_u64(); } while (r < threshold);
    return (int64_t)((uint64_t)lo + r % n);
}

/* ── march_uuid_v4 ───────────────────────────────────────────────────── */

void *march_uuid_v4(void) {
    uint8_t b[16];
    platform_random_bytes(b, 16);
    b[6] = (b[6] & 0x0f) | 0x40; /* version 4 */
    b[8] = (b[8] & 0x3f) | 0x80; /* variant */
    char s[37];
    snprintf(s, 37,
        "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        b[0],b[1],b[2],b[3], b[4],b[5], b[6],b[7],
        b[8],b[9], b[10],b[11],b[12],b[13],b[14],b[15]);
    return march_string_lit(s, 36);
}

/* ── Vault ─────────────────────────────────────────────────────────────── */

#define VAULT_BUCKETS 512

/* A push_capped entry's elements, oldest first from [head], in a circular
 * buffer: a push is O(1) instead of a copy of the whole list.  [buf] holds
 * one reference per element, exactly as a list cell would.  See
 * vault_push_capped_in. */
typedef struct vault_ring {
    void   **buf;
    int64_t  cap;   /* slots allocated */
    int64_t  head;  /* index of the oldest element */
    int64_t  len;   /* elements held */
} vault_ring;

typedef struct vault_node {
    char             *key;        /* C string (malloc'd copy) */
    void             *value;      /* March heap value (RC managed); a Nil
                                     placeholder while [ring] is set */
    int64_t           expires_ms; /* 0 = no expiry */
    struct vault_node *next;
    vault_ring       *ring;       /* NULL unless push_capped owns the entry */
} vault_node;

/* Reads take a SHARED lock so concurrent lookups do not serialise — Vault is
 * documented as the shared-across-actors store, and its advertised uses (rate
 * limiting, shed-decision state, the actor name registry) are read-heavy.
 *
 * Not lock-free: march_vault_drop is the one place a node is unlinked and
 * freed, so lock-free readers would need retire-in-place (which leaks a node
 * per distinct key, unacceptable for a high-cardinality cache) or epoch
 * reclamation. Striping (below) buys the concurrency with no change to
 * deletion and no reclamation scheme.
 *
 * FIX ROUND 1 — striped reader counters, not a single shared counter:
 *
 * A first version used one _Atomic int32_t reader count (or, before that,
 * pthread_rwlock_t — see below). Both plateaued at a measured 5.6x-7.0x wall
 * time for 4 concurrent readers vs. 1 (should be close to 1x): every reader
 * does an atomic RMW on the *same* cache line, so the line ping-pongs between
 * cores on every lock/unlock regardless of how the lock is coded — a single
 * counter cannot scale no matter what. Striping gives each reader its own
 * cache line (one per stripe, `_Alignas(64)`), which is how ETS's
 * read_concurrency actually scales: readers hash to a stripe and only
 * contend with other readers hashing to the *same* stripe, not with every
 * reader in the process.
 *
 * Not pthread_rwlock_t either: measured on this repo's dev/CI macOS boxes,
 * Darwin's pthread_rwlock serialises concurrent readers far worse than a
 * plain pthread_mutex_t does (4 threads doing read-only Vault.get ran
 * ~15-20x a single thread's time under pthread_rwlock, vs ~9-10x under the
 * exclusive mutex it replaced) — a documented Darwin pathology (WebKit
 * carries its own ReadWriteLock for the same reason).
 *
 * Writer preference: a pending/active writer sets `writer` before waiting for
 * readers to drain, and new readers spin on `writer` before incrementing
 * their stripe — this is what prevents writer starvation under sustained
 * read load (readers keep arriving faster than any writer could ever see all
 * stripes hit zero, without this). Writers serialise among themselves with
 * `wmutex` — a plain mutex is fine there, writes are rare.
 *
 * INVARIANT 1 (load-bearing): the unlock must use the SAME stripe index as
 * the lock. `vault_rd_lock` returns the index it used; `vault_rd_unlock`
 * takes it as a parameter. Do not recompute the index at unlock time from
 * pthread_self() again — it happens to give the same answer only because
 * nothing below reschedules the calling thread, and recomputing invites a
 * future refactor to silently break that assumption.
 *
 * INVARIANT 2 (load-bearing): a green thread must never park while holding a
 * Vault read lock. March green threads migrate across OS threads at any
 * swapcontext, which would (a) decrement a different stripe than the one
 * incremented — corrupting that stripe's count — and (b) leave the
 * originally-incremented stripe permanently nonzero, wedging every future
 * writer forever. Every Vault critical section today is pure C with no yield
 * point, so this holds — but it is exactly the TLS/thread-identity-across-
 * migration hazard class that has bitten this repo before, which is why
 * march_sched_yield and friends carry `noinline` migration-barrier comments.
 * If a future change ever adds a yieldable call inside a locked Vault
 * section, this invariant breaks. */
#define VAULT_RD_STRIPES 16 /* power of two */

typedef struct {
    _Alignas(64) _Atomic int64_t readers; /* one cache line each — the point */
} vault_rd_stripe;

typedef struct {
    vault_rd_stripe rd[VAULT_RD_STRIPES];
    _Atomic int      writer;  /* 1 = a writer holds or is waiting */
    pthread_mutex_t  wmutex;  /* serialises writers among themselves */
} vault_rwlock_t;

/* Hash the calling thread's identity into [0, VAULT_RD_STRIPES). Deliberately
 * NOT _Thread_local: this repo has a documented Darwin hazard where lazy TLS
 * materialisation calls malloc (see the scheduler's TLS comments), which is
 * unsafe to trigger from arbitrary Vault call sites. pthread_self() has no
 * such hazard. */
static inline unsigned vault_stripe_of_self(void) {
    uintptr_t self = (uintptr_t)pthread_self();
    /* fibonacci hashing: spreads adjacent pthread_t values (common on Linux,
     * where thread structs are often bump-allocated) across stripes. */
    uint64_t h = (uint64_t)self * 0x9E3779B97F4A7C15ULL;
    return (unsigned)(h >> 60) & (VAULT_RD_STRIPES - 1);
}

/* EXCLUSION MEMORY ORDERING (fix round 5, I-1): the reader's increment +
 * re-check and the writer's flag-store + drain form a Dekker / store-
 * buffering pair — reader does W(rd[i].readers) then R(writer); writer does
 * W(writer) then R(rd[i].readers) — and it needs the SAME treatment as the
 * SB pair in runtime/march_runtime.c's task_wait_done / march_thunk_trampoline
 * (search for "SEQ_CST ON THE NEXT TWO OPERATIONS IS THE WHOLE FIX"), which
 * hit exactly this hazard in production as a ~1-in-20 missed-wakeup deadlock.
 * That comment's finding applies verbatim here: release/acquire does NOT
 * order a store before a subsequent load of a DIFFERENT location, so "the
 * writer's drain misses this increment AND this reader's re-check misses the
 * writer flag" is an ALLOWED execution under acq_rel/acquire — putting a
 * reader and a writer inside the table at the same time, and
 * march_vault_drop frees nodes out from under a live reader in exactly that
 * window. It is unreachable in practice only because x86's `lock xadd` is a
 * full fence and Apple Silicon's acq_rel RMW mapping happens to give RCsc —
 * an accident of codegen, not something the C11 abstract machine promises.
 * All four operations of the pair (this increment, this re-check, the
 * writer's flag store, and the writer's drain load below) are seq_cst,
 * matching the cited precedent exactly. Cost is nil: the re-check runs once
 * per acquisition and the drain only while a writer is pending. */

/* Returns the stripe index used — pass it unchanged to vault_rd_unlock. */
static inline unsigned vault_rd_lock(vault_rwlock_t *l) {
    unsigned i = vault_stripe_of_self();
    for (;;) {
        /* Writer preference: don't even try to acquire while one is
         * pending/active, so writers aren't starved by a steady stream of
         * new readers. This first check is a fast-path hint only — it is
         * the re-check below (after the increment) that is exclusion-
         * critical, so plain acquire is fine here. */
        while (atomic_load_explicit(&l->writer, memory_order_acquire))
            sched_yield();
        /* seq_cst: see the EXCLUSION MEMORY ORDERING comment above this
         * function. */
        atomic_fetch_add_explicit(&l->rd[i].readers, 1, memory_order_seq_cst);
        /* Re-check: a writer may have set the flag between our load above
         * and our increment. If so, back off and retry rather than let the
         * writer wait on a reader that arrived after it announced intent.
         * seq_cst: see the EXCLUSION MEMORY ORDERING comment above. */
        if (!atomic_load_explicit(&l->writer, memory_order_seq_cst))
            return i;
        atomic_fetch_sub_explicit(&l->rd[i].readers, 1, memory_order_release);
    }
}

/* `i` MUST be the value vault_rd_lock returned for this critical section —
 * see INVARIANT 1 above. Plain release: unlike the increment/re-check pair
 * above, this decrement is not part of the Dekker exclusion argument — the
 * writer's drain loop observes it via an ordinary release/acquire edge on
 * the SAME atomic object (rd[i].readers), which release/acquire always
 * orders correctly; the SB hazard only arises across two DIFFERENT objects
 * (rd[i].readers vs. writer), which is what the lock/re-check pair above
 * exists to close. */
static inline void vault_rd_unlock(vault_rwlock_t *l, unsigned i) {
    atomic_fetch_sub_explicit(&l->rd[i].readers, 1, memory_order_release);
}

static inline void vault_wr_lock(vault_rwlock_t *l) {
    pthread_mutex_lock(&l->wmutex);
    /* seq_cst: see the EXCLUSION MEMORY ORDERING comment above
     * vault_rd_lock. */
    atomic_store_explicit(&l->writer, 1, memory_order_seq_cst);
    for (int i = 0; i < VAULT_RD_STRIPES; i++) {
        /* seq_cst: see the EXCLUSION MEMORY ORDERING comment above
         * vault_rd_lock — this drain load is the writer's half of the same
         * Dekker pair as the reader's re-check. */
        while (atomic_load_explicit(&l->rd[i].readers, memory_order_seq_cst) != 0)
            sched_yield();
    }
}

static inline void vault_wr_unlock(vault_rwlock_t *l) {
    atomic_store_explicit(&l->writer, 0, memory_order_release);
    pthread_mutex_unlock(&l->wmutex);
}

/* WRITE PARTITIONING (item 2 of
 * specs/todos/2026-08-12-vault-toward-ets-semantics.md, done 2026-09-20).
 *
 * One [vault_rwlock_t] per table meant two writers to UNRELATED keys
 * serialised -- and worse than serialised: every [vault_wr_lock] also stores
 * the writer flag and drains all VAULT_RD_STRIPES reader counters, so N
 * writers bounced those cache lines against each other on top of queueing on
 * the one mutex. Measured by test/test_vault_write_scale.c on a 14-core box,
 * 4 threads each rewriting their OWN key: 148ms against a 13ms solo run, a
 * ratio of 11.4x where plain serialisation would be 4x.
 *
 * Fix: shard the lock by BUCKET index, the way Elixir's ETS partitions by
 * key hash. Every keyed operation touches exactly one bucket, so it needs
 * only that bucket's shard: [vault_hash] already returns the bucket index,
 * and the shard is its low bits. Buckets divide evenly among shards, so each
 * shard owns VAULT_BUCKETS / VAULT_WR_SHARDS of them.
 *
 * What this does NOT change: the reader side. A reader takes its bucket's
 * shard lock and hashes to a stripe within it exactly as before, so the
 * striped read scaling item 1 shipped is untouched (its own harness,
 * test_vault_distinct_keys_scale.c, still measures it).
 *
 * The cost is one snapshot property: [march_vault_size] and
 * [march_vault_keys] walk shard by shard, taking one shard's read lock at a
 * time, so their result is no longer a single instant's view of the whole
 * table -- a key inserted into an already-visited shard while a later shard
 * is being walked is missed. ETS makes the same trade for a partitioned
 * table, and neither operation promised atomicity before: both recount live
 * entries as they walk and skip expired ones, so a concurrent writer could
 * always change the answer. Holding all VAULT_WR_SHARDS read locks at once
 * would restore it, at the price of blocking every writer in the table for
 * the length of an O(n) walk. */
#define VAULT_WR_SHARDS 16 /* power of two */
_Static_assert((VAULT_WR_SHARDS & (VAULT_WR_SHARDS - 1)) == 0,
               "VAULT_WR_SHARDS must be a power of two (shard = bucket & mask)");
_Static_assert(VAULT_BUCKETS % VAULT_WR_SHARDS == 0,
               "buckets must divide evenly among write shards");

typedef struct {
    vault_rwlock_t lock;
    /* Entries in this shard's buckets, maintained under [lock]'s write side.
     * Its own cache line: a shard's count must not share one with another
     * shard's lock state, or the false sharing would undo the partitioning.
     * Write-only bookkeeping today -- [march_vault_size] recounts live
     * entries instead, since this counter cannot know what has expired. */
    _Alignas(64) int64_t count;
    /* The GRAVEYARD: values this shard's entries stopped holding (an
     * overwrite, a drop, an expired claim, a replaced bounded list), kept
     * here, still holding the table's reference, until a typed caller
     * collects them with [march_vault_reap].  The C runtime cannot release
     * them itself: [march_decrc] frees ONE cell and never its children (a
     * record's fields, a list's spine), because only the compiler knows a
     * value's layout.  Releasing a displaced record here leaked everything
     * it pointed to -- 100k overwrites of a record holding 50 strings took
     * 576 MB (specs/progress/2026-10-01-session-node-vault-tables-leak.md).
     * The stdlib wrappers (stdlib/vault.march) reap after every write, so
     * the typed drop Perceus emits for a List(v) releases each value deeply.
     * Written under [lock]'s write side; [ndead] is also read without the
     * lock as a hint, so reaping an empty graveyard takes no lock. */
    void          **dead;
    int64_t         dead_cap;
    _Atomic int64_t ndead;
    /* When this shard's buckets are next swept for expired entries (see
     * [vault_unlock_after_write]); written under [lock]'s write side. */
    int64_t         next_sweep_ms;
} vault_shard;

typedef struct {
    vault_shard  shards[VAULT_WR_SHARDS];
    vault_node  *buckets[VAULT_BUCKETS];
    /* Set (never cleared) once any entry is given an expiry.  Until then no
     * entry can expire, so reads and writes skip the clock and the sweep:
     * tables used as plain maps (Depot's pool slots, say) are touched on
     * every request and never use a TTL. */
    _Atomic int  ttl_used;
} vault_data;

/* Bury [v] in [sh]'s graveyard: the table's reference moves there instead of
 * being released (see [vault_shard.dead]).  Caller holds [sh]'s write lock.
 * Immediates (tagged Int/Bool/Unit, a niche None) own nothing and are
 * dropped on the floor.  A LEAF cell -- a String, a boxed Float, a boxed
 * SIMD vector -- has no children, so [march_decrc] releases it completely
 * and it is released here.  That is not only cheaper: a Vault(Float) holds
 * boxes, but a compiled List(Float) holds raw doubles in its cells, so a
 * box handed back in a reaped List(Float) would be read as a double and
 * never released. */
static void vault_bury(vault_shard *sh, void *v) {
    if (!IS_HEAP_PTR(v)) return;
    int32_t tag = ((march_hdr *)v)->tag;
    if (tag == MARCH_STRING_TAG || tag == MARCH_FLOAT_TAG || tag == MARCH_SIMD_TAG) {
        march_decrc(v);
        return;
    }
    int64_t n = atomic_load_explicit(&sh->ndead, memory_order_relaxed);
    if (n == sh->dead_cap) {
        int64_t cap = sh->dead_cap ? sh->dead_cap * 2 : 8;
        void **d = realloc(sh->dead, (size_t)cap * sizeof(void *));
        if (!d) abort();
        sh->dead = d;
        sh->dead_cap = cap;
    }
    sh->dead[n] = v;
    atomic_store_explicit(&sh->ndead, n + 1, memory_order_relaxed);
}

/* ── push_capped rings ───────────────────────────────────────────────────
 * Vault.push_capped keeps a bounded log (a request ring, a buffer of log
 * lines).  It used to rebuild the whole list on every push: count it, copy
 * every head into an array, allocate a fresh spine and drop the old one,
 * all under the shard's write lock -- O(n) per push, so a buffer that
 * grows with traffic made pushing quadratic.  Now the entry's elements live
 * in a [vault_ring] on the node and a push is O(1).
 *
 * The list is still what every other operation sees:
 *  - get builds a fresh list from the ring (O(n), under the read lock;
 *    each element incrc'd, as a read of a stored list would share it);
 *  - anything else that reads, replaces or drops the value first calls
 *    [vault_node_settle], which turns the ring back into an ordinary list
 *    in [value] (the references move, nothing is copied twice).
 * An element a push evicts is buried as a one-element list, so the typed
 * reap drops it with List(v)'s drop -- the same drop the old spine got. */

static void *vault_cons(void *head, void *tail) {
    void *cons = march_alloc(16 + 16);
    *(int32_t *)((char *)cons + 8) = 1; /* Cons */
    *(void **)((char *)cons + 16)  = head;
    *(void **)((char *)cons + 24)  = tail;
    return cons;
}

/* The ring's elements as a List, oldest first.  [share]: incrc each element
 * (a read); otherwise the ring's references move into the list. */
static void *vault_ring_list(const vault_ring *r, int share) {
    void *list = march_alloc(16); /* Nil */
    for (int64_t i = r->len - 1; i >= 0; i--) {
        void *e = r->buf[(r->head + i) % r->cap];
        if (share) march_incrc(e);
        list = vault_cons(e, list);
    }
    return list;
}

static void vault_ring_free(vault_ring *r) {
    free(r->buf);
    free(r);
}

/* Turn [n]'s ring (if any) back into a list in [n]->value.  Caller holds the
 * write lock of [n]'s shard [sh]. */
static void vault_node_settle(vault_shard *sh, vault_node *n) {
    if (!n->ring) return;
    void *list = vault_ring_list(n->ring, 0);
    vault_ring_free(n->ring);
    n->ring = NULL;
    vault_bury(sh, n->value); /* the Nil placeholder */
    n->value = list;
}

/* Live vault_data blocks: tables created and not yet freed by their handle's
 * destructor.  A leak gauge for tests (march_vault_live_tables). */
static _Atomic int64_t vault_live_tables = 0;

/* The shard owning [bucket] (a [vault_hash] result). */
static inline vault_shard *vault_shard_for(vault_data *vd, uint32_t bucket) {
    return &vd->shards[bucket & (VAULT_WR_SHARDS - 1)];
}

/* Named vault registry */
typedef struct vault_reg_entry {
    char                  *name;
    char                  *element_type; /* NULL for runtime-owned tables */
    void                  *handle; /* March heap object */
    struct vault_reg_entry *next;
} vault_reg_entry;

static vault_reg_entry  *vault_registry       = NULL;
static pthread_mutex_t   vault_registry_mutex = PTHREAD_MUTEX_INITIALIZER;

static uint32_t vault_hash(const char *s) {
    uint32_t h = 2166136261u;
    while (*s) { h ^= (uint8_t)*s++; h *= 16777619u; }
    return h % VAULT_BUCKETS;
}

static int64_t vault_now_ms(void);

/* The time for expiry checks on [vd]: 0 while no entry has ever had an
 * expiry, since every check is then [expires_ms == 0 || ...] and never looks
 * at it.  A TTL set racing with this read can make one check treat a
 * just-expired entry as live, the same as reading the clock a moment early. */
static inline int64_t vault_ttl_now(vault_data *vd) {
    return atomic_load_explicit(&vd->ttl_used, memory_order_relaxed) ? vault_now_ms() : 0;
}
static inline void vault_note_ttl(vault_data *vd) {
    if (!atomic_load_explicit(&vd->ttl_used, memory_order_relaxed))
        atomic_store_explicit(&vd->ttl_used, 1, memory_order_relaxed);
}

static int64_t vault_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000);
}

void march_panic(void *s);   /* march_runtime.c — also declared below for the record helpers */
void march_panic_owned(void *s);   /* march_runtime.c: a fresh message the panic owns */

static void vault_panic(const char *msg) {
    march_panic_owned(march_string_lit(msg, (int64_t)strlen(msg)));
}

/* Same test as REC_PLAUSIBLE_HEAP (defined further down for the record
   helpers): even, above the first page, positive.  Duplicated as a function
   here because this vault code sits earlier in the file than that macro. */
static int vault_plausible_heap(void *p) {
    uint64_t b = (uint64_t)(uintptr_t)p;
    return (b & 1u) == 0 && b >= 4096u && (int64_t)b > 0;
}

/* Convert a March vault key to a C string.
 *
 * stdlib/vault.march documents that a key may be any plain value (Int,
 * String, Bool, Atom, Tuple, Ctor) and is STRINGIFIED on the way in.  The
 * key reaches here in UNIFORM representation, with no static type: scalars
 * (Int/Bool/Unit/Atom) are low-bit tagged ((n<<1)|1, always odd), heap
 * values are raw pointers.  This function used to assume "always a
 * march_string*" and dereference unconditionally, so every non-String key
 * read the tag word as a length and the payload as a data pointer —
 * SIGSEGV/SIGBUS on the first Int key
 * (specs/progress/2026-08-20-vault-non-string-key-native-crash.md).
 *
 * Encoding, by representation:
 *   tagged scalar  -> "i:<decimal>"   (matches the interpreter's Int form in
 *                     eval.ml's vault_key_of_value, so an Int key hashes the
 *                     same string on both backends)
 *   march_string   -> the raw bytes, UNCHANGED.  Deliberately not the
 *                     interpreter's length-prefixed "s:<len>:<bytes>": the
 *                     stored key is what march_vault_keys hands back to
 *                     March as a String, so prefixing here would change the
 *                     observable result of Vault.keys() for every existing
 *                     caller (depot/conduit/bastion all round-trip
 *                     keys() -> get()/drop()).  Compiled keys() therefore
 *                     keeps returning genuine, unencoded Strings.
 *   boxed Float    -> "f:<bits>" via the raw IEEE-754 bits, so two distinct
 *                     floats never collide and NaN keys stay stable.
 *
 * KNOWN LIMITS, both inherent to the erased uniform representation (the
 * interpreter carries full values and so does not share them):
 *   - Int/Bool/Unit/Atom are all tagged i64 and indistinguishable here, so
 *     Bool true and Int 1 hash to the same key.  The interpreter separates
 *     them ("b:true" vs "i:1").
 *   - A String key spelled exactly "i:5" collides with the Int key 5.
 *     Storing strings raw (see above) is what makes that possible.
 * Tuple/Ctor keys cannot be encoded at all: a heap cell carries no arity in
 * its header, so there is nothing to walk.  Rather than fold every value of
 * one ctor onto a single "#<tag:N>" bucket (a silent wrong-answer, which is
 * how this function's own history began), that case panics with an
 * actionable message. */
static char *vault_key_cstr(void *key);

/* Big enough for every Int/Float key and most String keys, which then cost
 * no allocation: a lookup only needs the key for the length of the call. */
#define VAULT_KEYBUF 128

/* [vault_key_cstr] rendering into [sbuf] (VAULT_KEYBUF bytes) when it fits,
 * else into malloc'd memory.  Release with [vault_key_free]; a key stored in
 * a node must come from [vault_key_own]. */
static char *vault_key_render(void *key, char *sbuf) {
    if (((uintptr_t)key & 1u) != 0) {
        snprintf(sbuf, VAULT_KEYBUF, "i:%lld", (long long)((intptr_t)key >> 1));
        return sbuf;
    }
    if (vault_plausible_heap(key) && ((march_hdr *)key)->tag == MARCH_STRING_TAG) {
        march_string *ms = (march_string *)key;
        if ((size_t)ms->len < VAULT_KEYBUF) {
            memcpy(sbuf, ms->data, (size_t)ms->len);
            sbuf[ms->len] = '\0';
            return sbuf;
        }
    }
    if (vault_plausible_heap(key) && ((march_hdr *)key)->tag == MARCH_FLOAT_TAG) {
        union { double d; uint64_t u; } bits;
        bits.d = march_unbox_float(key);
        snprintf(sbuf, VAULT_KEYBUF, "f:%llx", (unsigned long long)bits.u);
        return sbuf;
    }
    return vault_key_cstr(key); /* long String, or the panics for bad keys */
}
static inline void vault_key_free(char *key, char *sbuf) {
    if (key != sbuf) free(key);
}
static inline char *vault_key_own(char *key, char *sbuf) {
    return key == sbuf ? strdup(key) : key;
}

static char *vault_key_cstr(void *key) {
    /* Tagged scalar: untag arithmetically (sign-preserving), render decimal. */
    if (((uintptr_t)key & 1u) != 0) {
        int64_t n = (intptr_t)key >> 1;
        char *buf = malloc(32);
        snprintf(buf, 32, "i:%lld", (long long)n);
        return buf;
    }
    if (!vault_plausible_heap(key))
        vault_panic("Vault: key is not a plain value (got a null/unit key). "
                    "Keys must be Int, String, Bool or Atom.");
    int32_t tag = ((march_hdr *)key)->tag;
    if (tag == MARCH_STRING_TAG) {
        march_string *ms = (march_string *)key;
        char *buf = malloc((size_t)ms->len + 1);
        memcpy(buf, ms->data, (size_t)ms->len);
        buf[ms->len] = '\0';
        return buf;
    }
    if (tag == MARCH_FLOAT_TAG) {
        union { double d; uint64_t u; } bits;
        bits.d = march_unbox_float(key);
        char *buf = malloc(32);
        snprintf(buf, 32, "f:%llx", (unsigned long long)bits.u);
        return buf;
    }
    vault_panic("Vault: unsupported key kind (a constructor/tuple value). "
                "A heap value carries no arity at runtime, so it cannot be "
                "stringified into a key. Use an Int, String, Bool or Atom "
                "key — e.g. build one with to_string.");
    return NULL; /* unreachable — vault_panic does not return */
}

/* Free a table: from march_vault_close (after the in-flight drain), or as
 * the handle's destructor once its last reference is gone (the registry's
 * included -- a registered table is only freed by a close).  No thread can
 * reach [vd] any more.  Whatever is still in it raced the close's emptying,
 * or belongs to a table that was never closed: released with [march_decrc],
 * which frees each value's own cell but not its children -- the shallow
 * release the graveyard exists to avoid, accepted here because a typed
 * caller can no longer collect them. */
static char vault_closed_mark;
#define VAULT_CLOSED ((vault_data *)&vault_closed_mark)

static void vault_data_free(void *p) {
    vault_data *vd = (vault_data *)p;
    if (!vd || vd == VAULT_CLOSED) return;
    for (int i = 0; i < VAULT_BUCKETS; i++) {
        vault_node *n = vd->buckets[i];
        while (n) {
            vault_node *next = n->next;
            if (n->ring) {
                march_decrc(vault_ring_list(n->ring, 0));
                vault_ring_free(n->ring);
            }
            march_decrc(n->value);
            free(n->key);
            free(n);
            n = next;
        }
    }
    for (int i = 0; i < VAULT_WR_SHARDS; i++) {
        vault_shard *sh = &vd->shards[i];
        int64_t nd = atomic_load_explicit(&sh->ndead, memory_order_relaxed);
        for (int64_t j = 0; j < nd; j++) march_decrc(sh->dead[j]);
        free(sh->dead);
        pthread_mutex_destroy(&sh->lock.wmutex);
    }
    free(vd);
    atomic_fetch_sub_explicit(&vault_live_tables, 1, memory_order_relaxed);
}

/* The handle's in-flight stripes start here; see vault_enter. */
#define VAULT_INFLIGHT_OFF 64
#define VAULT_HANDLE_SIZE  (VAULT_INFLIGHT_OFF + 64 * VAULT_RD_STRIPES)

/* Create a new vault_data wrapped in a March heap handle. */
static void *vault_new_handle(void) {
    vault_data *vd = aligned_alloc(_Alignof(vault_data), sizeof(vault_data));
    if (!vd) abort();
    memset(vd, 0, sizeof(vault_data));
    /* calloc already zeroed rd[*].readers and writer; wmutex still needs a
     * real pthread_mutex_init (a zeroed pthread_mutex_t is not portably
     * equivalent to PTHREAD_MUTEX_INITIALIZER). */
    for (int i = 0; i < VAULT_WR_SHARDS; i++)
        pthread_mutex_init(&vd->shards[i].lock.wmutex, NULL);
    atomic_fetch_add_explicit(&vault_live_tables, 1, memory_order_relaxed);
    /* A resource cell, as RingBuf's (march_runtime.c), plus striped
     * in-flight counters:
     *   [rc@0][tag=MARCH_RESOURCE_TAG@8][pad@12][vd@16][dtor@24][type_id@32]
     *   [unused@40..64][inflight stripe i @ 64 + 64*i, i < VAULT_RD_STRIPES]
     * so an unclosed table is freed with its last handle (a closed one at
     * the close; see vault_enter).  Every Vault builtin
     * BORROWS the handle (lib/tir/borrow.ml), so its count is the program's
     * references plus the registry's one while the name is registered. */
    void *handle = march_alloc(VAULT_HANDLE_SIZE);
    memset((char *)handle + 16, 0, VAULT_HANDLE_SIZE - 16);
    ((march_hdr *)handle)->tag = MARCH_RESOURCE_TAG;
    *(void **)((char *)handle + 16) = vd;
    *(void (**)(void *))((char *)handle + 24) = vault_data_free;
    return handle;
}

/* Tables created and not yet freed (test leak gauge). */
int64_t march_vault_live_tables(void) {
    return atomic_load_explicit(&vault_live_tables, memory_order_relaxed);
}

/* The handle's table slot (+16) and in-flight counts (one per stripe, from
 * +64).  Every public operation brackets its use of the table with
 * vault_enter / vault_leave, so march_vault_close can free a table under a
 * live handle: it swaps the slot to VAULT_CLOSED, then waits out the
 * operations already inside.  Both sides are seq_cst (an entering op
 * increments, then loads the slot; close swaps the slot, then loads every
 * count), so an op either sees VAULT_CLOSED or is counted.  The counts live
 * on the HANDLE, which the caller keeps alive for the whole call, never on
 * the table being freed.
 *
 * STRIPED, as the shard read locks are (vault_rwlock_t): one counter per
 * VAULT_RD_STRIPES stripe, each on its own cache line, chosen by
 * vault_stripe_of_self.  A single shared counter put an RMW on ONE cache
 * line into every Vault operation, which undid the striped read lock:
 * four threads reading distinct keys went from ~2x a solo run to ~6x
 * (test/test_vault_distinct_keys_scale.c).  vault_leave takes the stripe
 * vault_enter returned (INVARIANT 1 above), so the decrement lands where the
 * increment did even if the caller migrated. */
static inline _Atomic(vault_data *) *vault_slot(void *handle) {
    return (_Atomic(vault_data *) *)((char *)handle + 16);
}
static inline _Atomic int64_t *vault_inflight(void *handle, unsigned i) {
    return (_Atomic int64_t *)((char *)handle + VAULT_INFLIGHT_OFF + 64 * i);
}
static inline vault_data *vault_enter(void *handle, unsigned *stripe) {
    unsigned i = vault_stripe_of_self();
    *stripe = i;
    atomic_fetch_add_explicit(vault_inflight(handle, i), 1, memory_order_seq_cst);
    return atomic_load_explicit(vault_slot(handle), memory_order_seq_cst);
}
static inline void vault_leave(void *handle, unsigned stripe) {
    atomic_fetch_sub_explicit(vault_inflight(handle, stripe), 1, memory_order_release);
}

/* Find a live entry in vd for the given C string key. */
static vault_node *vault_find(vault_data *vd, const char *key, int64_t now_ms) {
    uint32_t h = vault_hash(key);
    vault_node *n = vd->buckets[h];
    while (n) {
        if (strcmp(n->key, key) == 0) {
            if (n->expires_ms != 0 && now_ms > n->expires_ms) return NULL;
            return n;
        }
        n = n->next;
    }
    return NULL;
}

/* ── march_vault_new ──────────────────────────────────────────────────── */

static void *vault_acquire(void *name_val, const char *element_type, bool create,
                           bool *type_mismatch) {
    char *name = vault_key_cstr(name_val);
    pthread_mutex_lock(&vault_registry_mutex);
    for (vault_reg_entry *e = vault_registry; e; e = e->next) {
        if (strcmp(e->name, name) == 0) {
            if ((element_type == NULL) != (e->element_type == NULL)) continue;
            if (element_type && strcmp(e->element_type, element_type) != 0) {
                *type_mismatch = true;
                pthread_mutex_unlock(&vault_registry_mutex);
                free(name);
                return NULL;
            }
            void *h = e->handle;
            march_incrc(h);
            pthread_mutex_unlock(&vault_registry_mutex);
            free(name);
            return h;
        }
    }
    if (!create) {
        pthread_mutex_unlock(&vault_registry_mutex);
        free(name);
        return NULL;
    }
    void *handle = vault_new_handle();
    vault_reg_entry *ne = malloc(sizeof(vault_reg_entry));
    ne->name   = name;
    ne->element_type = element_type ? strdup(element_type) : NULL;
    if (element_type && !ne->element_type) abort();
    ne->handle = handle;
    march_incrc(handle); /* registry holds a ref */
    ne->next   = vault_registry;
    vault_registry = ne;
    pthread_mutex_unlock(&vault_registry_mutex);
    return handle;
}

void *march_vault_new(void *name_val) {
    bool mismatch = false;
    return vault_acquire(name_val, NULL, true, &mismatch);
}

/* ── march_vault_whereis ──────────────────────────────────────────────── */

void *march_vault_whereis(void *name_val) {
    bool mismatch = false;
    return vault_acquire(name_val, NULL, false, &mismatch);
}

void *march_vault_acquire_typed(void *name, void *type, int64_t mode) {
    /* Mode 2 constructs a handle with no registry entry. Only the calling
     * code can reach a generic table created this way. */
    if (mode == 2) return make_ok(vault_new_handle());
    char *element_type = vault_key_cstr(type);
    bool mismatch = false;
    void *handle = vault_acquire(name, element_type, mode == 1, &mismatch);
    free(element_type);
    if (mismatch) return make_err_str("the named Vault has a different element type");
    return make_ok(handle); /* Option(Vault(v)): None is NULL. */
}

/* ── march_vault_set ──────────────────────────────────────────────────── */

/* The Unit-returning vault builtins (set, set_ttl, push_capped, drop, update,
 * ns_drop) return NULL, the non-heap unit word mk_ok_unit uses too.  They used
 * to march_alloc(16) a cell per call that nothing ever released (the result is
 * typed Unit, so no drop path touches it): conduit's leader loop leaked two per
 * tick.  And none of them releases a caller's argument -- keys are copied into
 * C strings, stored values get their own march_incrc -- so they are BORROWED
 * builtins (lib/tir/borrow.ml), all but vault_update's closure, which the
 * apply call consumes. */
/* ── Freeing expired entries ──────────────────────────────────────────── */
/* An expired entry used to stay linked until something wrote or dropped the
 * same key: a read only skipped it (it holds the shard's read lock, so it
 * cannot unlink), and nothing swept.  A cache whose keys come and go -- one
 * per request path, say -- kept every entry it ever stored.  Two things now
 * unlink them, both under a shard's write lock, burying the values so the
 * stdlib's reap releases them with their typed drop:
 *   - every write sweeps its own shard, at most once per
 *     VAULT_SWEEP_INTERVAL_MS, so a table that keeps being written keeps
 *     its expired entries collected;
 *   - a get that finds its key expired takes the write lock and unlinks it
 *     ([vault_evict_expired]); stdlib Vault.get reaps after such a miss.
 * A table that is never written again keeps its expired entries until it is
 * closed, as before. */
#define VAULT_SWEEP_INTERVAL_MS 1000

/* Unlink and bury every expired entry in shard [si].  Caller holds that
 * shard's write lock. */
static void vault_sweep_shard_locked(vault_data *vd, unsigned si, int64_t now) {
    vault_shard *sh = &vd->shards[si];
    for (unsigned i = si; i < VAULT_BUCKETS; i += VAULT_WR_SHARDS) {
        vault_node **pp = &vd->buckets[i];
        while (*pp) {
            vault_node *n = *pp;
            if (n->expires_ms != 0 && now > n->expires_ms) {
                *pp = n->next;
                vault_node_settle(sh, n);
                vault_bury(sh, n->value);
                free(n->key);
                free(n);
                sh->count--;
            } else {
                pp = &n->next;
            }
        }
    }
}

/* Release a write lock taken on bucket [h]'s shard, first sweeping that shard
 * if its interval has passed.  Every write path ends here instead of in a
 * bare vault_wr_unlock, so the stdlib's reap after the write collects what
 * the sweep buried (the reap targets the same shard). */
static void vault_unlock_after_write(vault_data *vd, uint32_t h) {
    vault_shard *sh = vault_shard_for(vd, h);
    if (!atomic_load_explicit(&vd->ttl_used, memory_order_relaxed)) {
        vault_wr_unlock(&sh->lock);
        return;
    }
    int64_t now = vault_now_ms();
    if (now >= sh->next_sweep_ms) {
        sh->next_sweep_ms = now + VAULT_SWEEP_INTERVAL_MS;
        vault_sweep_shard_locked(vd, (unsigned)(h & (VAULT_WR_SHARDS - 1)), now);
    }
    vault_wr_unlock(&sh->lock);
}

/* Whether bucket [h] holds [key] as an expired entry.  Caller holds the
 * shard's lock, either side. */
static int vault_has_expired(vault_data *vd, uint32_t h, const char *key, int64_t now) {
    for (vault_node *n = vd->buckets[h]; n; n = n->next)
        if (strcmp(n->key, key) == 0)
            return n->expires_ms != 0 && now > n->expires_ms;
    return 0;
}

/* Unlink and bury [key] if it is (still) expired.  Takes the write lock. */
static void vault_evict_expired(vault_data *vd, uint32_t h, const char *key, int64_t now) {
    vault_shard *sh = vault_shard_for(vd, h);
    vault_wr_lock(&sh->lock);
    vault_node **pp = &vd->buckets[h];
    while (*pp) {
        vault_node *n = *pp;
        if (strcmp(n->key, key) == 0) {
            if (n->expires_ms != 0 && now > n->expires_ms) {
                *pp = n->next;
                vault_node_settle(sh, n);
                vault_bury(sh, n->value);
                free(n->key);
                free(n);
                sh->count--;
            }
            break;
        }
        pp = &n->next;
    }
    vault_wr_unlock(&sh->lock);
}

static void * vault_set_in(vault_data *vd, void *key_val, void *value) {
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    int64_t now = vault_ttl_now(vd);
    vault_wr_lock(&vault_shard_for(vd, h)->lock);
    vault_node *n = vd->buckets[h];
    while (n) {
        if (strcmp(n->key, key) == 0) {
            /* Overwrite */
            vault_node_settle(vault_shard_for(vd, h), n);
            vault_bury(vault_shard_for(vd, h), n->value);
            march_incrc(value);
            n->value      = value;
            n->expires_ms = 0;
            (void)now;
            vault_unlock_after_write(vd, h);
            vault_key_free(key, kbuf);
            return NULL; /* Unit */
        }
        n = n->next;
    }
    /* Insert new */
    vault_node *nn = malloc(sizeof(vault_node));
    nn->ring = NULL;
    nn->key        = vault_key_own(key, kbuf);
    nn->expires_ms = 0;
    march_incrc(value);
    nn->value      = value;
    nn->next       = vd->buckets[h];
    vd->buckets[h] = nn;
    vault_shard_for(vd, h)->count++;
    vault_unlock_after_write(vd, h);
    return NULL; /* Unit */
}

/* ── march_vault_set_ttl ─────────────────────────────────────────────── */

static void * vault_set_ttl_in(vault_data *vd, void *key_val, void *value, int64_t ttl_secs) {
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    vault_note_ttl(vd);
    int64_t expires = vault_now_ms() + ttl_secs * 1000LL;
    vault_wr_lock(&vault_shard_for(vd, h)->lock);
    vault_node *n = vd->buckets[h];
    while (n) {
        if (strcmp(n->key, key) == 0) {
            vault_node_settle(vault_shard_for(vd, h), n);
            vault_bury(vault_shard_for(vd, h), n->value);
            march_incrc(value);
            n->value      = value;
            n->expires_ms = expires;
            vault_unlock_after_write(vd, h);
            vault_key_free(key, kbuf);
            return NULL;
        }
        n = n->next;
    }
    vault_node *nn = malloc(sizeof(vault_node));
    nn->ring = NULL;
    nn->key        = vault_key_own(key, kbuf);
    nn->expires_ms = expires;
    march_incrc(value);
    nn->value      = value;
    nn->next       = vd->buckets[h];
    vd->buckets[h] = nn;
    vault_shard_for(vd, h)->count++;
    vault_unlock_after_write(vd, h);
    return NULL;
}

/* ── march_vault_put_new ──────────────────────────────────────────────── */
/* Atomic insert-if-absent. Returns 1 if this call inserted `value`, 0 if a
 * live entry already existed for `key`. ttl_secs <= 0 means no expiry. The
 * check-and-insert happens under one lock, so concurrent callers racing on the
 * same key cannot both win. Returned as i64 (March Bool ABI). */
static int64_t vault_put_new_in(vault_data *vd, void *key_val, void *value, int64_t ttl_secs) {
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    int64_t now = vault_ttl_now(vd);
    if (ttl_secs > 0) { vault_note_ttl(vd); now = vault_now_ms(); }
    int64_t expires = (ttl_secs > 0) ? (now + ttl_secs * 1000LL) : 0;
    vault_wr_lock(&vault_shard_for(vd, h)->lock);
    vault_node *n = vd->buckets[h];
    while (n) {
        if (strcmp(n->key, key) == 0) {
            if (n->expires_ms == 0 || now <= n->expires_ms) {
                /* live entry already present — do not overwrite */
                vault_unlock_after_write(vd, h);
                vault_key_free(key, kbuf);
                return 0;
            }
            /* expired entry — claim it in place */
            vault_node_settle(vault_shard_for(vd, h), n);
            vault_bury(vault_shard_for(vd, h), n->value);
            march_incrc(value);
            n->value      = value;
            n->expires_ms = expires;
            vault_unlock_after_write(vd, h);
            vault_key_free(key, kbuf);
            return 1;
        }
        n = n->next;
    }
    /* absent — insert */
    vault_node *nn = malloc(sizeof(vault_node));
    nn->ring = NULL;
    nn->key        = vault_key_own(key, kbuf);
    nn->expires_ms = expires;
    march_incrc(value);
    nn->value      = value;
    nn->next       = vd->buckets[h];
    vd->buckets[h] = nn;
    vault_shard_for(vd, h)->count++;
    vault_unlock_after_write(vd, h);
    return 1;
}

/* ── march_vault_incr ─────────────────────────────────────────────────── */
/* Atomic integer add: read-add-write under one lock, returning the new value.
 * A missing, expired, or non-integer entry is treated as 0. March ints are
 * immediate, low-bit tagged ((n<<1)|1), so no refcounting is needed for the
 * stored int; a previously-stored heap value is released if overwritten. Any
 * existing TTL is preserved. Returned as i64 (March Int ABI). */
static int64_t vault_incr_in(vault_data *vd, void *key_val, int64_t delta) {
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    int64_t now = vault_ttl_now(vd);
    vault_wr_lock(&vault_shard_for(vd, h)->lock);
    vault_node *n = vd->buckets[h];
    while (n) {
        if (strcmp(n->key, key) == 0) {
            int live   = (n->expires_ms == 0 || now <= n->expires_ms);
            vault_node_settle(vault_shard_for(vd, h), n);
            int is_int = (((int64_t)n->value) & 1) != 0;
            int64_t cur = (live && is_int) ? (((int64_t)n->value) >> 1) : 0;
            if (!is_int) vault_bury(vault_shard_for(vd, h), n->value); /* replacing a heap value (live or stale) */
            int64_t nv = cur + delta;
            n->value = (void *)(((uint64_t)nv << 1) | 1u);
            if (!live) n->expires_ms = 0;
            vault_unlock_after_write(vd, h);
            vault_key_free(key, kbuf);
            return nv;
        }
        n = n->next;
    }
    /* absent — insert delta */
    int64_t nv = delta;
    vault_node *nn = malloc(sizeof(vault_node));
    nn->ring = NULL;
    nn->key        = vault_key_own(key, kbuf);
    nn->expires_ms = 0;
    nn->value      = (void *)(((uint64_t)nv << 1) | 1u);
    nn->next       = vd->buckets[h];
    vd->buckets[h] = nn;
    vault_shard_for(vd, h)->count++;
    vault_unlock_after_write(vd, h);
    return nv;
}

/* ── march_vault_push_capped ──────────────────────────────────────────── */
/* Atomic bounded list push: append `value` to the March list at `key` (newest
 * at the tail) and keep only the last `max_n` elements, all under one lock.
 * A missing/expired/non-list entry starts from the empty list; max_n <= 0 keeps
 * everything.  O(1) per push: the entry's elements live in a [vault_ring]
 * (see "push_capped rings" above), and readers still get the List.  March
 * list layout: Nil = [hdr], Cons = [hdr][head@16][tail@24], tag@8 (0 = Nil,
 * 1 = Cons).  Returns Unit. */

/* Append [e] (a reference the ring now owns) to [r], first evicting the
 * oldest elements so at most [max_n] remain (max_n <= 0: no cap).  An
 * evicted element is buried in [sh] as a one-element list. */
static void vault_ring_push(vault_shard *sh, vault_ring *r, void *e, int64_t max_n) {
    while (max_n > 0 && r->len >= max_n) {
        void *old = r->buf[r->head];
        r->head = (r->head + 1) % r->cap;
        r->len--;
        vault_bury(sh, vault_cons(old, march_alloc(16)));
    }
    if (r->len == r->cap) {
        int64_t cap = r->cap ? r->cap * 2 : 8;
        if (max_n > 0 && cap > max_n) cap = max_n;
        if (cap <= r->len) cap = r->len + 1;
        void **buf = malloc((size_t)cap * sizeof(void *));
        if (!buf) abort();
        for (int64_t i = 0; i < r->len; i++)
            buf[i] = r->buf[(r->head + i) % r->cap];
        free(r->buf);
        r->buf  = buf;
        r->cap  = cap;
        r->head = 0;
    }
    r->buf[(r->head + r->len) % r->cap] = e;
    r->len++;
}

static vault_ring *vault_ring_new(void) {
    vault_ring *r = calloc(1, sizeof(vault_ring));
    if (!r) abort();
    return r;
}

static void * vault_push_capped_in(vault_data *vd, void *key_val, void *value, int64_t max_n) {
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    int64_t now = vault_ttl_now(vd);
    vault_shard *sh = vault_shard_for(vd, h);
    vault_wr_lock(&sh->lock);

    vault_node *match = NULL;
    for (vault_node *p = vd->buckets[h]; p; p = p->next) {
        if (strcmp(p->key, key) == 0) { match = p; break; }
    }
    int live = match && (match->expires_ms == 0 || now <= match->expires_ms);

    if (match && !match->ring) {
        /* An ordinary value: a list stored by set (or an expired entry).
         * A live list's elements move into a new ring (each incrc'd, then
         * the old list is buried: net zero for every element); anything
         * else is dropped and the ring starts empty, as before. */
        vault_ring *r = vault_ring_new();
        void *old = match->value;
        if (live && IS_HEAP_PTR(old)) {
            for (void *c = old; c && *(int32_t *)((char *)c + 8) == 1;
                 c = *(void **)((char *)c + 24)) {
                void *e = *(void **)((char *)c + 16);
                march_incrc(e);
                vault_ring_push(sh, r, e, 0);
            }
        }
        vault_bury(sh, old);
        match->value = march_alloc(16); /* Nil placeholder */
        match->ring  = r;
    } else if (match && !live) {
        /* An expired ring: bury what it held and start again. */
        vault_node_settle(sh, match);
        vault_bury(sh, match->value);
        match->value = march_alloc(16);
        match->ring  = vault_ring_new();
    }
    if (match && !live) match->expires_ms = 0;

    march_incrc(value); /* the caller's reference is borrowed */
    if (match) {
        vault_ring_push(sh, match->ring, value, max_n);
        vault_unlock_after_write(vd, h);
        vault_key_free(key, kbuf);
    } else {
        vault_node *nn = malloc(sizeof(vault_node));
        nn->key        = vault_key_own(key, kbuf); /* ownership transferred */
        nn->expires_ms = 0;
        nn->value      = march_alloc(16); /* Nil placeholder */
        nn->ring       = vault_ring_new();
        vault_ring_push(sh, nn->ring, value, max_n);
        nn->next       = vd->buckets[h];
        vd->buckets[h] = nn;
        sh->count++;
        vault_unlock_after_write(vd, h);
    }
    return NULL; /* Unit */
}

/* ── march_vault_get ──────────────────────────────────────────────────── */

/* [*found] (when [found] is non-null) is set to 1 when the key holds a live
 * value and 0 when it does not.  The answer itself cannot say which: a stored
 * value whose word is null (None, a nullary constructor such as `Dot`) is the
 * same niche word as an absent key's None.  Asked under the same lock as the
 * read, so the two always agree. */
static void * vault_get_in(vault_data *vd, void *key_val, int64_t *found) {
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    int64_t now = vault_ttl_now(vd);
    /* Only this key's bucket is read, so only its shard needs locking. */
    unsigned stripe = vault_rd_lock(&vault_shard_for(vd, h)->lock);
    vault_node *n = vault_find(vd, key, now);
    void *result;
    int expired = 0;
    if (n) {
        /* march_incrc must stay inside the lock: a concurrent drop could free
         * n->value between the read and the incrc otherwise. Safe under a
         * shared/read lock because march_incrc is an atomic RMW on the
         * value's own rc field, not a mutation of the table. */
        if (n->ring) {
            /* A push_capped ring: a fresh list sharing its elements. */
            result = make_some(vault_ring_list(n->ring, 1));
        } else {
            march_incrc(n->value);
            result = make_some(n->value);
        }
    } else {
        result = make_none();
        expired = vault_has_expired(vd, h, key, now);
    }
    if (found) *found = n ? 1 : 0;
    vault_rd_unlock(&vault_shard_for(vd, h)->lock, stripe);
    /* A read lock can't unlink: retake the shard for writing to free an
     * expired entry this read found (the stdlib's get reaps after a miss). */
    if (expired) vault_evict_expired(vd, h, key, now);
    vault_key_free(key, kbuf);
    return result;
}

/* ── march_vault_drop ─────────────────────────────────────────────────── */

static void * vault_drop_in(vault_data *vd, void *key_val) {
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    vault_wr_lock(&vault_shard_for(vd, h)->lock);
    vault_node **pp = &vd->buckets[h];
    while (*pp) {
        if (strcmp((*pp)->key, key) == 0) {
            vault_node *dead = *pp;
            *pp = dead->next;
            vault_node_settle(vault_shard_for(vd, h), dead);
            vault_bury(vault_shard_for(vd, h), dead->value);
            free(dead->key);
            free(dead);
            vault_shard_for(vd, h)->count--;
            break;
        }
        pp = &(*pp)->next;
    }
    vault_unlock_after_write(vd, h);
    vault_key_free(key, kbuf);
    return NULL;
}

/* ── march_vault_update ───────────────────────────────────────────────── */

/* Applies function f to the current value and stores the result.
 *
 * NOT ATOMIC, despite calling into the exclusively-locked march_vault_set:
 * this is read (lock, unlock) — apply f UNLOCKED — write (lock, unlock), so
 * a concurrent writer can interleave between the read and the write, and
 * the read-modify-write as a whole can race and lose an update. The lock is
 * never held across the closure call `f` on purpose — holding the write
 * lock across arbitrary user code would mean this thread could park
 * (allocate, block, panic, call back into March) while holding a Vault
 * lock, which is exactly INVARIANT 2 on vault_rwlock_t above (a green
 * thread must never park while holding a lock) forbidding it. If you need
 * an atomic read-modify-write, use march_vault_incr (integer add),
 * march_vault_put_new (insert-if-absent), or march_vault_push_capped
 * (bounded list push) — each does its read-modify-write under ONE lock
 * acquisition with no user code in between. */
void *march_vault_update(void *handle, void *key_val, void *f) {
    /* march_vault_get returns a niche-encoded Option(ptr) — see make_some/
     * make_none above: None = NULL, Some(v) = v itself.  There is no boxed
     * Option wrapper to unpack (no tag word, no separate payload field).
     *
     * `cur` is in Vault's *uniform* slot representation: a heap pointer
     * passes straight through, but a scalar (Int/Bool) is tagged as
     * (n << 1) | 1 the same way any concrete value is boxed when it
     * crosses into a type-erased ptr slot (mirrors rec_field_norm_uniform
     * above for record fields).
     *
     * A closure apply fn's params (and return) use the uniform ptr ABI too
     * (`lib/tir/llvm_toplevel.ml`'s emit_fn: "Apply wrappers use the uniform
     * ptr ABI for params too... The entry prologue below unboxes such params
     * back to double/i64 for the body" — the erased-i64 conditional-untag
     * convention), so `cur` is passed straight through unchanged: the
     * closure conditionally untags a tagged scalar itself at entry (a bare
     * heap pointer is unaffected) and re-tags its result the same way on
     * return, so the value handed back is already in the exact uniform form
     * march_vault_set expects — no conversion needed on either side here. */
    /* Presence is asked separately: a stored value whose word is null (None,
     * a nullary constructor such as `Dot`) is present, and f must run on it,
     * though its answer word is the same as an absent key's. */
    int64_t found = 0;
    void *cur = march_vault_get_found(handle, key_val, &found);
    if (found) { /* Some(cur) */
        /* f is a closure: heap object [rc(8)][tag(4)][pad(4)][fn_ptr@16][captures@24...].
         * The apply fn's first parameter is the closure pointer itself (not a
         * separate "env" field) — it loads its own captures from that pointer.
         * Calling convention: fn_ptr(closure, arg). See call_closure_1 and
         * march_http_internal.h's closure_fn_t for the same convention. */
        typedef void *(*fn1_t)(void *, void *);
        fn1_t fn  = *(fn1_t *)((char *)f + 16);
        /* The call consumes [cur] unless it is a boxed Float
         * (march_clo_arg_retain, march_runtime.h), so the reference
         * march_vault_get handed us is released here only in that case. */
        int cur_is_float = IS_HEAP_PTR(cur)
            && ((march_hdr *)cur)->tag == MARCH_FLOAT_TAG;
        void *new_val = fn(f, cur);
        march_vault_set(handle, key_val, new_val);
        march_decrc(new_val);
        if (cur_is_float) march_decrc(cur);
    }
    return NULL; /* Unit */
}

/* ── march_vault_reap / march_vault_close ─────────────────────────────── */

/* Cons [vals[0..n)] onto [tail], each element's reference moving into the
 * list.  C-built cells, as march_vault_keys's: Nil = [hdr tag 0],
 * Cons = [hdr tag 1][head@16][tail@24]. */
static void *vault_list_of(void **vals, int64_t n, void *tail) {
    for (int64_t i = n - 1; i >= 0; i--) {
        void *cons = march_alloc(16 + 16);
        *(int32_t *)((char *)cons + 8) = 1; /* Cons */
        *(void **)((char *)cons + 16)  = vals[i];
        *(void **)((char *)cons + 24)  = tail;
        tail = cons;
    }
    return tail;
}

/* Detach [sh]'s graveyard.  Caller holds [sh]'s write lock; the caller owns
 * the returned array (and each reference in it) and frees it. */
static void **vault_take_dead(vault_shard *sh, int64_t *n_out) {
    void **d = sh->dead;
    *n_out = atomic_load_explicit(&sh->ndead, memory_order_relaxed);
    sh->dead = NULL;
    sh->dead_cap = 0;
    atomic_store_explicit(&sh->ndead, 0, memory_order_relaxed);
    return d;
}

/* The values [key]'s shard has stopped holding (see [vault_shard.dead]), as
 * a List(v) the caller owns: Vault's typed wrappers drop it, which releases
 * each value with the drop its static type calls for.  The shard is the
 * one a write to [key] just buried into, so a set/drop followed by a reap of
 * the same key collects its own displaced value (and any other writer's to
 * that shard).  An empty graveyard costs one relaxed load and no lock. */
static void * vault_reap_in(vault_data *vd, void *key_val) {
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    vault_key_free(key, kbuf);
    vault_shard *sh = vault_shard_for(vd, h);
    if (atomic_load_explicit(&sh->ndead, memory_order_relaxed) == 0)
        return march_alloc(16); /* Nil */
    int64_t n;
    vault_wr_lock(&sh->lock);
    void **d = vault_take_dead(sh, &n);
    vault_wr_unlock(&sh->lock);
    void *list = vault_list_of(d, n, march_alloc(16));
    free(d);
    return list;
}

/* Retire a table: unregister its name (if it has one), so `Vault.whereis`
 * no longer finds it and the registry's reference is released, and empty
 * it, returning every value it held -- live, expired, and buried -- as a
 * List(v) the caller owns (and drops, typed).  march_vault_close then frees
 * the table itself; the handle stays valid and from then on behaves as an
 * empty table that keeps nothing (VAULT_CLOSED).
 *
 * For a table that belongs to one owner (a session's state): close it when
 * the owner is done, or every table ever made stays registered for the life
 * of the process (specs/progress/2026-10-01-session-node-vault-tables-leak.md). */
static void *vault_close_in(vault_data *vd, void *handle) {
    /* Unregister.  The caller holds a reference, so dropping the
     * registry's cannot free the handle under us. */
    pthread_mutex_lock(&vault_registry_mutex);
    vault_reg_entry **pp = &vault_registry;
    vault_reg_entry *gone = NULL;
    while (*pp) {
        if ((*pp)->handle == handle) {
            vault_reg_entry *e = *pp;
            *pp = e->next;
            e->next = gone;
            gone = e;
        } else {
            pp = &(*pp)->next;
        }
    }
    pthread_mutex_unlock(&vault_registry_mutex);
    while (gone) {
        vault_reg_entry *next = gone->next;
        march_decrc(gone->handle);
        free(gone->name);
        free(gone->element_type);
        free(gone);
        gone = next;
    }
    /* Empty it, one shard at a time. */
    void *list = march_alloc(16); /* Nil */
    for (unsigned si = 0; si < VAULT_WR_SHARDS; si++) {
        vault_shard *sh = &vd->shards[si];
        vault_node *taken = NULL;
        int64_t n;
        vault_wr_lock(&sh->lock);
        for (unsigned i = si; i < VAULT_BUCKETS; i += VAULT_WR_SHARDS) {
            vault_node *b = vd->buckets[i];
            vd->buckets[i] = NULL;
            while (b) {
                vault_node *next = b->next;
                vault_node_settle(sh, b);
                b->next = taken;
                taken = b;
                b = next;
            }
        }
        sh->count = 0;
        void **d = vault_take_dead(sh, &n);
        vault_wr_unlock(&sh->lock);
        list = vault_list_of(d, n, list);
        free(d);
        while (taken) {
            vault_node *next = taken->next;
            if (IS_HEAP_PTR(taken->value)) list = vault_list_of(&taken->value, 1, list);
            free(taken->key);
            free(taken);
            taken = next;
        }
    }
    return list;
}

/* ── march_vault_size ─────────────────────────────────────────────────── */

static int64_t vault_size_in(vault_data *vd) {
    int64_t now = vault_now_ms();
    /* Count live entries, one shard at a time: a shard's buckets are those
       whose index carries its number in the low bits. Not a whole-table
       snapshot -- see the write-partitioning comment on [vault_data]. */
    int64_t count = 0;
    for (unsigned sh = 0; sh < VAULT_WR_SHARDS; sh++) {
        unsigned stripe = vault_rd_lock(&vd->shards[sh].lock);
        for (unsigned i = sh; i < VAULT_BUCKETS; i += VAULT_WR_SHARDS) {
            vault_node *n = vd->buckets[i];
            while (n) {
                if (n->expires_ms == 0 || now <= n->expires_ms) count++;
                n = n->next;
            }
        }
        vault_rd_unlock(&vd->shards[sh].lock, stripe);
    }
    return count;
}

/* ── march_vault_keys ─────────────────────────────────────────────────── */

static void * vault_keys_in(vault_data *vd) {
    int64_t now = vault_now_ms();
    /* Build a March List of key strings, one shard at a time (same
       non-snapshot caveat as [march_vault_size]). The bucket walk stays
       descending so a single-shard build keeps its previous order; across
       shards the order is unspecified, as it always was -- Vault is a hash
       table and no caller may rely on key order. */
    void *list = march_alloc(16); /* Nil */
    for (unsigned sh = 0; sh < VAULT_WR_SHARDS; sh++) {
      unsigned stripe = vault_rd_lock(&vd->shards[sh].lock);
      for (int i = (int)(VAULT_BUCKETS - VAULT_WR_SHARDS + sh); i >= 0;
           i -= VAULT_WR_SHARDS) {
        vault_node *n = vd->buckets[i];
        while (n) {
            if (n->expires_ms == 0 || now <= n->expires_ms) {
                void *ks = march_string_lit(n->key, (int64_t)strlen(n->key));
                /* Cons(ks, list): [rc=1][tag=1][pad=0][ks][list] */
                void *cons = march_alloc(16 + 16);
                *(int32_t *)((char *)cons + 8)  = 1; /* Cons */
                *(void **)((char *)cons + 16)   = ks;
                *(void **)((char *)cons + 24)   = list;
                list = cons;
            }
            n = n->next;
        }
      }
      vault_rd_unlock(&vd->shards[sh].lock, stripe);
    }
    return list;
}

/* ── Public Vault entry points: the in-flight bracket ───────────────── */

void * march_vault_set(void *handle, void *key_val, void *value) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return NULL; }
    void * r = vault_set_in(vd, key_val, value);
    vault_leave(handle, st);
    return r;
}

void * march_vault_set_ttl(void *handle, void *key_val, void *value, int64_t ttl_secs) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return NULL; }
    void * r = vault_set_ttl_in(vd, key_val, value, ttl_secs);
    vault_leave(handle, st);
    return r;
}

int64_t march_vault_put_new(void *handle, void *key_val, void *value, int64_t ttl_secs) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return 0; }
    int64_t r = vault_put_new_in(vd, key_val, value, ttl_secs);
    vault_leave(handle, st);
    return r;
}

int64_t march_vault_incr(void *handle, void *key_val, int64_t delta) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return delta; }
    int64_t r = vault_incr_in(vd, key_val, delta);
    vault_leave(handle, st);
    return r;
}

void * march_vault_push_capped(void *handle, void *key_val, void *value, int64_t max_n) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return NULL; }
    void * r = vault_push_capped_in(vd, key_val, value, max_n);
    vault_leave(handle, st);
    return r;
}

/* march_vault_get plus presence: [*found] is 1 when the key holds a live
 * value, 0 when it does not (see vault_get_in).  The compiled call site of
 * vault_get uses it where it builds a boxed Option, since a stored null word
 * and an absent key give the same answer word (lib/tir/llvm_emit.ml). */
void * march_vault_get_found(void *handle, void *key_val, int64_t *found) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) {
        vault_leave(handle, st);
        if (found) *found = 0;
        return make_none();
    }
    void * r = vault_get_in(vd, key_val, found);
    vault_leave(handle, st);
    return r;
}

void * march_vault_get(void *handle, void *key_val) {
    return march_vault_get_found(handle, key_val, NULL);
}

void * march_vault_drop(void *handle, void *key_val) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return NULL; }
    void * r = vault_drop_in(vd, key_val);
    vault_leave(handle, st);
    return r;
}

void * march_vault_reap(void *handle, void *key_val) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return march_alloc(16); /* Nil */ }
    void * r = vault_reap_in(vd, key_val);
    vault_leave(handle, st);
    return r;
}

/* Release the values [key]'s shard has stopped holding with a plain
 * [march_decrc] each.  Only for a table the RUNTIME owns whose values need
 * no typed drop: the actor registry, whose values are actor records (the
 * actor's own death releases its state, so one decrc is the whole release).
 * Nothing reaps such a table from March, so every buried value used to stay
 * in the graveyard for the life of the process: one actor record per
 * registration that was dropped, unregistered or overwritten. */
void march_vault_release_dead(void *handle, void *key_val) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return; }
    char kbuf[VAULT_KEYBUF];
    char *key = vault_key_render(key_val, kbuf);
    uint32_t h = vault_hash(key);
    vault_key_free(key, kbuf);
    vault_shard *sh = vault_shard_for(vd, h);
    if (atomic_load_explicit(&sh->ndead, memory_order_relaxed) != 0) {
        int64_t n;
        vault_wr_lock(&sh->lock);
        void **d = vault_take_dead(sh, &n);
        vault_wr_unlock(&sh->lock);
        for (int64_t i = 0; i < n; i++) march_decrc(d[i]);
        free(d);
    }
    vault_leave(handle, st);
}

int64_t march_vault_size(void *handle) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return 0; }
    int64_t r = vault_size_in(vd);
    vault_leave(handle, st);
    return r;
}

void * march_vault_keys(void *handle) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return march_alloc(16); /* Nil */ }
    void * r = vault_keys_in(vd);
    vault_leave(handle, st);
    return r;
}

void *march_vault_close(void *handle) {
    unsigned st; vault_data *vd = vault_enter(handle, &st);
    if (vd == VAULT_CLOSED) { vault_leave(handle, st); return march_alloc(16); /* Nil */ }
    void *list = vault_close_in(vd, handle);
    vault_leave(handle, st);
    /* Free the table now, not with its last handle: a handle can outlive its
     * owner (a session's Party is still held by closures nobody can release
     * yet -- specs/todos/2026-10-04-dropped-closure-leaks-its-captures.md),
     * and the table is ~24 KB of shard locks.  The handle is pointed at the
     * closed sentinel first; an operation that had already entered holds the
     * handle's in-flight count, so this waits for those (each is a short C
     * critical section that never parks) before freeing. */
    vault_data *old = atomic_exchange_explicit(vault_slot(handle), VAULT_CLOSED,
                                               memory_order_seq_cst);
    if (old != VAULT_CLOSED) {
        for (unsigned i = 0; i < VAULT_RD_STRIPES; i++)
            while (atomic_load_explicit(vault_inflight(handle, i), memory_order_seq_cst) != 0)
                sched_yield();
        vault_data_free(old);
    }
    return list;
}

/* ── Vault string-namespace helpers ──────────────────────────────────────
 * These accept a String namespace name instead of a vault table handle.
 * The vault is auto-created (or found) by name via march_vault_new, which is
 * idempotent — safe to call on every operation.  This supports the pattern:
 *   ptype VaultStorage = { ns : String }
 *   Vault.ns_set(self.ns, key, value)
 *   Vault.ns_get(self.ns, key)
 * without requiring the caller to explicitly hold a table handle. */

void *march_vault_ns_set(void *ns_val, void *key_val, void *value) {
    void *handle = march_vault_new(ns_val);
    void *result = march_vault_set(handle, key_val, value);
    march_decrc(handle);
    return result;
}

/* march_vault_ns_get plus presence, as march_vault_get_found. */
void *march_vault_ns_get_found(void *ns_val, void *key_val, int64_t *found) {
    /* Use whereis to avoid creating a vault on every read — return None if
     * the namespace doesn't exist yet. */
    char *name = vault_key_cstr(ns_val);
    pthread_mutex_lock(&vault_registry_mutex);
    vault_reg_entry *e = vault_registry;
    while (e) {
        if (!e->element_type && strcmp(e->name, name) == 0) {
            void *h = e->handle;
            march_incrc(h);
            pthread_mutex_unlock(&vault_registry_mutex);
            free(name);
            void *result = march_vault_get_found(h, key_val, found);
            march_decrc(h);
            return result;
        }
        e = e->next;
    }
    pthread_mutex_unlock(&vault_registry_mutex);
    free(name);
    /* Namespace doesn't exist — return None.  Option is niche-encoded
     * (see make_some/make_none above): None = NULL, Some(v) = v itself.
     * A boxed tag=0 allocation here is a non-NULL pointer, which the niche
     * encoding decodes as Some(<garbage>) instead of None. */
    if (found) *found = 0;
    return make_none();
}

void *march_vault_ns_get(void *ns_val, void *key_val) {
    return march_vault_ns_get_found(ns_val, key_val, NULL);
}

void *march_vault_ns_drop(void *ns_val, void *key_val) {
    char *name = vault_key_cstr(ns_val);
    pthread_mutex_lock(&vault_registry_mutex);
    vault_reg_entry *e = vault_registry;
    void *found = NULL;
    while (e) {
        if (e->element_type && strcmp(e->name, name) == 0) {
            found = e->handle;
            march_incrc(found);
            break;
        }
        e = e->next;
    }
    pthread_mutex_unlock(&vault_registry_mutex);
    free(name);
    if (!found) return NULL; /* Unit */
    void *result = march_vault_drop(found, key_val);
    march_decrc(found);
    return result;
}

/* ── System builtins ──────────────────────────────────────────────────── */

static int64_t march_start_ms = 0;
static pthread_once_t march_start_once = PTHREAD_ONCE_INIT;

static void init_start_time(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    march_start_ms = (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000);
}

int64_t march_sys_uptime_ms(void) {
    pthread_once(&march_start_once, init_start_time);
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    int64_t now = (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000);
    return now - march_start_ms;
}

int64_t march_sys_cpu_count(void) {
#ifdef __APPLE__
    int n = 0;
    size_t sz = sizeof(n);
    sysctlbyname("hw.logicalcpu", &n, &sz, NULL, 0);
    return n > 0 ? (int64_t)n : 1;
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (int64_t)n : 1;
#endif
}

/* 1-minute load average × 1000 (integer millis); 0 if unavailable.
 * getloadavg() is available on both macOS and Linux (declared in <stdlib.h>). */
int64_t march_sys_cpu_load_milli(void) {
    double avg[3];
    if (getloadavg(avg, 1) < 1) return 0;
    if (avg[0] < 0.0) return 0;
    return (int64_t)(avg[0] * 1000.0);
}

/* Total physical memory in bytes; 0 if unavailable. */
int64_t march_sys_mem_total_bytes(void) {
#ifdef __APPLE__
    int64_t mem = 0;
    size_t sz = sizeof(mem);
    if (sysctlbyname("hw.memsize", &mem, &sz, NULL, 0) != 0) return 0;
    return mem;
#else
    struct sysinfo info;
    if (sysinfo(&info) != 0) return 0;
    return (int64_t)info.totalram * (int64_t)info.mem_unit;
#endif
}

/* Available (free + reclaimable) memory in bytes; 0 if unavailable. */
int64_t march_sys_mem_available_bytes(void) {
#ifdef __APPLE__
    mach_port_t host = mach_host_self();
    vm_size_t page_size = 0;
    if (host_page_size(host, &page_size) != KERN_SUCCESS) return 0;
    vm_statistics64_data_t vmstat;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vmstat, &count) != KERN_SUCCESS)
        return 0;
    uint64_t avail_pages = (uint64_t)vmstat.free_count
                         + (uint64_t)vmstat.inactive_count
                         + (uint64_t)vmstat.purgeable_count;
    return (int64_t)(avail_pages * (uint64_t)page_size);
#else
    /* Prefer MemAvailable from /proc/meminfo; fall back to sysinfo freeram. */
    FILE *f = fopen("/proc/meminfo", "r");
    if (f) {
        char line[256];
        while (fgets(line, sizeof(line), f)) {
            unsigned long kb;
            if (sscanf(line, "MemAvailable: %lu kB", &kb) == 1) {
                fclose(f);
                return (int64_t)kb * 1024;
            }
        }
        fclose(f);
    }
    struct sysinfo info;
    if (sysinfo(&info) != 0) return 0;
    return (int64_t)info.freeram * (int64_t)info.mem_unit;
#endif
}

int64_t march_sys_heap_bytes(void) {
    /* No heap introspection; return 0 */
    return 0;
}

int64_t march_sys_word_size(void) {
    return (int64_t)sizeof(void *);
}

int64_t march_sys_minor_gcs(void) { return 0; }
int64_t march_sys_major_gcs(void) { return 0; }

/* Actor count is maintained by the scheduler; stub returns 0 */
int64_t march_sys_actor_count(void) { return 0; }

/* ── march_sys_os / march_sys_arch ──────────────────────────────────────
 *
 * Lowercase Strings, the same values the interpreter's sys_os / sys_arch
 * return (lib/eval/eval_builtins.ml): "macos" | "linux" | "windows" | the
 * lowercased uname sysname, and "x86_64" | "aarch64" | "x86" | the lowercased
 * uname machine.  Both used to be declared by codegen with no C definition,
 * so any compiled program that called System.os() failed to link. */

static void *sys_lower_string(const char *s) {
    char buf[128];
    size_t n = strlen(s);
    if (n >= sizeof(buf)) n = sizeof(buf) - 1;
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        buf[i] = (c >= 'A' && c <= 'Z') ? (char)(c - 'A' + 'a') : c;
    }
    return march_string_lit(buf, (int64_t)n);
}

void *march_sys_os(void) {
#if defined(_WIN32)
    return sys_lower_string("windows");
#else
    struct utsname u;
    if (uname(&u) != 0 || u.sysname[0] == '\0') return sys_lower_string("unknown");
    if (strcmp(u.sysname, "Darwin") == 0) return sys_lower_string("macos");
    if (strcmp(u.sysname, "Linux") == 0)  return sys_lower_string("linux");
    return sys_lower_string(u.sysname);
#endif
}

void *march_sys_arch(void) {
#if defined(_WIN32)
    return sys_lower_string("unknown");
#else
    struct utsname u;
    if (uname(&u) != 0 || u.machine[0] == '\0') return sys_lower_string("unknown");
    const char *m = u.machine;
    if (strcmp(m, "x86_64") == 0) return sys_lower_string("x86_64");
    if (strcmp(m, "aarch64") == 0 || strcmp(m, "arm64") == 0)
        return sys_lower_string("aarch64");
    if (strcmp(m, "i386") == 0 || strcmp(m, "i686") == 0)
        return sys_lower_string("x86");
    return sys_lower_string(m);
#endif
}

/* ── Session-typed channel runtime ──────────────────────────────────────── *
 *
 * Binary channels: two endpoints share a pair of queues.  Endpoint A sends
 * into queue_ab and receives from queue_ba; endpoint B is the mirror.
 *
 * Each queue is a simple singly-linked list protected by a mutex (channels
 * are also used across actor green threads).
 *
 * Endpoint layout (March heap object, tag = 0, 3 fields):
 *   field 0 (i64): pair pointer (cast to intptr_t — opaque to March GC)
 *   field 1 (i64): role index (0 = A, 1 = B)
 *   field 2 (i64): closed flag (0 = open, 1 = closed)
 *
 * Chan.new returns a 2-tuple of endpoints.
 * Chan.send / Chan.recv / Chan.close return new endpoint objects (linear
 * consumption: old endpoint is freed by Perceus, new one is allocated).
 */

/* ── Queue node ────────────────────────────────────────────────── */

typedef struct march_chan_qnode {
    struct march_chan_qnode *next;
    void *value;   /* RC-owned March value */
} march_chan_qnode;

/* ── Shared channel pair ───────────────────────────────────────── */

typedef struct {
    pthread_mutex_t lock;
    /* queue A→B (A sends, B receives) */
    march_chan_qnode *ab_head;
    march_chan_qnode *ab_tail;
    /* queue B→A */
    march_chan_qnode *ba_head;
    march_chan_qnode *ba_tail;
    int64_t refcount;  /* 2 when both endpoints alive; freed at 0 */
} march_chan_pair;

static march_chan_pair *chan_pair_new(void) {
    march_chan_pair *p = (march_chan_pair *)calloc(1, sizeof(march_chan_pair));
    pthread_mutex_init(&p->lock, NULL);
    p->refcount = 2;
    return p;
}

static void chan_pair_release(march_chan_pair *p) {
    int64_t rc = __sync_sub_and_fetch(&p->refcount, 1);
    if (rc <= 0) {
        /* Free any remaining queued values. */
        for (march_chan_qnode *n = p->ab_head; n; ) {
            march_chan_qnode *next = n->next;
            march_decrc(n->value);
            free(n);
            n = next;
        }
        for (march_chan_qnode *n = p->ba_head; n; ) {
            march_chan_qnode *next = n->next;
            march_decrc(n->value);
            free(n);
            n = next;
        }
        pthread_mutex_destroy(&p->lock);
        free(p);
    }
}

static void chan_enqueue(march_chan_pair *p, int64_t role, void *val) {
    march_chan_qnode *node = (march_chan_qnode *)malloc(sizeof(march_chan_qnode));
    node->next = NULL;
    node->value = val;
    pthread_mutex_lock(&p->lock);
    if (role == 0) {
        /* A sends into ab queue */
        if (p->ab_tail) { p->ab_tail->next = node; p->ab_tail = node; }
        else            { p->ab_head = p->ab_tail = node; }
    } else {
        /* B sends into ba queue */
        if (p->ba_tail) { p->ba_tail->next = node; p->ba_tail = node; }
        else            { p->ba_head = p->ba_tail = node; }
    }
    pthread_mutex_unlock(&p->lock);
}

static void *chan_dequeue(march_chan_pair *p, int64_t role) {
    march_chan_qnode *node = NULL;
    pthread_mutex_lock(&p->lock);
    if (role == 0) {
        /* A receives from ba queue */
        node = p->ba_head;
        if (node) {
            p->ba_head = node->next;
            if (!p->ba_head) p->ba_tail = NULL;
        }
    } else {
        /* B receives from ab queue */
        node = p->ab_head;
        if (node) {
            p->ab_head = node->next;
            if (!p->ab_head) p->ab_tail = NULL;
        }
    }
    pthread_mutex_unlock(&p->lock);
    if (!node) {
        /* Protocol violation at runtime: recv on empty queue.
         * The type checker should have prevented this; crash hard. */
        fprintf(stderr, "march: Chan.recv on empty channel queue (role %lld)\n",
                (long long)role);
        abort();
    }
    void *val = node->value;
    free(node);
    return val;
}

/* ── Helpers to build / read endpoint heap objects ─────────────── */

static void *chan_make_endpoint(march_chan_pair *pair, int64_t role, int64_t closed) {
    /* 3-field heap object: (pair_ptr, role, closed) */
    void *ep = march_alloc(16 + 3 * 8);  /* hdr(16) + 3 fields */
    int64_t *fields = (int64_t *)((char *)ep + 16);
    fields[0] = (int64_t)(intptr_t)pair;
    fields[1] = role;
    fields[2] = closed;
    return ep;
}

#define EP_PAIR(ep)   ((march_chan_pair *)(intptr_t)(((int64_t *)((char *)(ep) + 16))[0]))
#define EP_ROLE(ep)   (((int64_t *)((char *)(ep) + 16))[1])
#define EP_CLOSED(ep) (((int64_t *)((char *)(ep) + 16))[2])

/* ── Public API ────────────────────────────────────────────────── */

/* Chan.new(proto_name_string) → (endpoint_a, endpoint_b) as 2-tuple */
void *march_chan_new(void *proto_name) {
    (void)proto_name;  /* protocol name is for diagnostics; unused at native runtime */
    march_chan_pair *pair = chan_pair_new();
    void *ep_a = chan_make_endpoint(pair, 0, 0);
    void *ep_b = chan_make_endpoint(pair, 1, 0);
    /* Build a 2-tuple: hdr(16) + 2 fields */
    void *tup = march_alloc(16 + 2 * 8);
    int64_t *tfields = (int64_t *)((char *)tup + 16);
    tfields[0] = (int64_t)(intptr_t)ep_a;
    tfields[1] = (int64_t)(intptr_t)ep_b;
    return tup;
}

/* Chan.send(endpoint, value) → new_endpoint
 * Enqueues value into the send queue; returns a fresh endpoint (linear). */
void *march_chan_send(void *ep, void *val) {
    march_chan_pair *pair = EP_PAIR(ep);
    int64_t role = EP_ROLE(ep);
    chan_enqueue(pair, role, val);
    /* Return a new endpoint that continues the session.
     * The pair refcount stays the same — old endpoint will be freed by Perceus,
     * but we bump the pair refcount to account for the new endpoint. */
    __sync_add_and_fetch(&pair->refcount, 1);
    void *new_ep = chan_make_endpoint(pair, role, 0);
    /* Release the old endpoint's share */
    chan_pair_release(pair);
    return new_ep;
}

/* Chan.recv(endpoint) → (value, new_endpoint) as 2-tuple */
void *march_chan_recv(void *ep) {
    march_chan_pair *pair = EP_PAIR(ep);
    int64_t role = EP_ROLE(ep);
    void *val = chan_dequeue(pair, role);
    __sync_add_and_fetch(&pair->refcount, 1);
    void *new_ep = chan_make_endpoint(pair, role, 0);
    chan_pair_release(pair);
    /* Build (value, new_endpoint) tuple */
    void *tup = march_alloc(16 + 2 * 8);
    int64_t *tfields = (int64_t *)((char *)tup + 16);
    tfields[0] = (int64_t)(intptr_t)val;
    tfields[1] = (int64_t)(intptr_t)new_ep;
    return tup;
}

/* Chan.close(endpoint) → Unit (i64 0) */
int64_t march_chan_close(void *ep) {
    march_chan_pair *pair = EP_PAIR(ep);
    chan_pair_release(pair);
    return 0;  /* Unit */
}

/* Chan.choose(endpoint, label_atom) → new_endpoint
 * Sends the label to the other side (same as send). */
void *march_chan_choose(void *ep, void *label) {
    return march_chan_send(ep, label);
}

/* Chan.offer(endpoint) → (label_atom, new_endpoint) as 2-tuple
 * Receives the label from the other side (same as recv). */
void *march_chan_offer(void *ep) {
    return march_chan_recv(ep);
}

/* ── Multi-party session types (MPST) ──────────────────────────────────── *
 *
 * MPST extends binary channels to N roles.  Each role has a directed queue
 * to every other role: role_i→role_j uses queue[i*N + j].
 *
 * Shared session structure holds N*N queues (only N*(N-1) used; diagonal unused).
 *
 * MPST endpoint layout (March heap object, tag = 0, 3 fields):
 *   field 0 (i64): session pointer (cast to intptr_t)
 *   field 1 (i64): role index (0..N-1)
 *   field 2 (i64): closed flag
 */

#define MPST_MAX_ROLES 16

typedef struct {
    pthread_mutex_t lock;
    int64_t n_roles;
    char *role_names[MPST_MAX_ROLES];   /* role index → name (malloc'd copy) */
    march_chan_qnode **queues;  /* n_roles * n_roles array of queue heads */
    march_chan_qnode **tails;   /* corresponding tails */
    int64_t refcount;          /* N when all endpoints alive */
} march_mpst_session;

static march_mpst_session *mpst_session_new(int64_t n_roles) {
    march_mpst_session *s = (march_mpst_session *)calloc(1, sizeof(march_mpst_session));
    pthread_mutex_init(&s->lock, NULL);
    s->n_roles = n_roles;
    int64_t n2 = n_roles * n_roles;
    s->queues = (march_chan_qnode **)calloc((size_t)n2, sizeof(march_chan_qnode *));
    s->tails  = (march_chan_qnode **)calloc((size_t)n2, sizeof(march_chan_qnode *));
    s->refcount = n_roles;
    return s;
}

/* Resolve a March string (march_string *) role name to an index.
 * If the name hasn't been seen, register it at the next index. */
static int64_t mpst_resolve_role(march_mpst_session *s, void *role_str) {
    march_string *ms = (march_string *)role_str;
    for (int64_t i = 0; i < s->n_roles; i++) {
        if (s->role_names[i] &&
            (int64_t)strlen(s->role_names[i]) == ms->len &&
            memcmp(s->role_names[i], ms->data, (size_t)ms->len) == 0) {
            return i;
        }
    }
    /* Name not found — this shouldn't happen for well-typed programs.
     * Search for first empty slot. */
    for (int64_t i = 0; i < s->n_roles; i++) {
        if (!s->role_names[i]) {
            s->role_names[i] = (char *)malloc((size_t)(ms->len + 1));
            memcpy(s->role_names[i], ms->data, (size_t)ms->len);
            s->role_names[i][ms->len] = '\0';
            return i;
        }
    }
    fprintf(stderr, "march: MPST role '%.*s' not found and no slots available\n",
            (int)ms->len, ms->data);
    abort();
}

static void mpst_session_release(march_mpst_session *s) {
    int64_t rc = __sync_sub_and_fetch(&s->refcount, 1);
    if (rc <= 0) {
        int64_t n2 = s->n_roles * s->n_roles;
        for (int64_t i = 0; i < n2; i++) {
            for (march_chan_qnode *n = s->queues[i]; n; ) {
                march_chan_qnode *next = n->next;
                march_decrc(n->value);
                free(n);
                n = next;
            }
        }
        for (int64_t i = 0; i < s->n_roles; i++) {
            free(s->role_names[i]);
        }
        free(s->queues);
        free(s->tails);
        pthread_mutex_destroy(&s->lock);
        free(s);
    }
}

static void mpst_enqueue(march_mpst_session *s, int64_t from, int64_t to, void *val) {
    int64_t idx = from * s->n_roles + to;
    march_chan_qnode *node = (march_chan_qnode *)malloc(sizeof(march_chan_qnode));
    node->next = NULL;
    node->value = val;
    pthread_mutex_lock(&s->lock);
    if (s->tails[idx]) { s->tails[idx]->next = node; s->tails[idx] = node; }
    else               { s->queues[idx] = s->tails[idx] = node; }
    pthread_mutex_unlock(&s->lock);
}

static void *mpst_dequeue(march_mpst_session *s, int64_t from, int64_t to) {
    int64_t idx = from * s->n_roles + to;
    march_chan_qnode *node = NULL;
    pthread_mutex_lock(&s->lock);
    node = s->queues[idx];
    if (node) {
        s->queues[idx] = node->next;
        if (!s->queues[idx]) s->tails[idx] = NULL;
    }
    pthread_mutex_unlock(&s->lock);
    if (!node) {
        fprintf(stderr, "march: MPST.recv on empty queue (from=%lld, to=%lld)\n",
                (long long)from, (long long)to);
        abort();
    }
    void *val = node->value;
    free(node);
    return val;
}

static void *mpst_make_endpoint(march_mpst_session *session, int64_t role, int64_t closed) {
    void *ep = march_alloc(16 + 3 * 8);
    int64_t *fields = (int64_t *)((char *)ep + 16);
    fields[0] = (int64_t)(intptr_t)session;
    fields[1] = role;
    fields[2] = closed;
    return ep;
}

#define MPST_SESSION(ep) ((march_mpst_session *)(intptr_t)(((int64_t *)((char *)(ep) + 16))[0]))
#define MPST_ROLE(ep)    (((int64_t *)((char *)(ep) + 16))[1])

/* Pre-register role names into session->role_names[i] in the given order.
 * [roles_csv] is a March string of comma-separated role names in the SAME
 * (role-name-sorted) order as the endpoint tuple positions, e.g.
 * "Client,Logger,Server".  This makes mpst_resolve_role(name) return the
 * fixed positional index that matches each endpoint's role index, instead of
 * the fragile first-encounter order.  A NULL / empty string leaves the table
 * all-NULL and falls back to lazy first-encounter registration. */
static void mpst_register_roles(march_mpst_session *s, void *roles_csv) {
    if (!roles_csv) return;
    march_string *ms = (march_string *)roles_csv;
    if (ms->len <= 0) return;
    const char *p = ms->data;
    const char *end = ms->data + ms->len;
    int64_t idx = 0;
    while (p < end && idx < s->n_roles) {
        const char *start = p;
        while (p < end && *p != ',') p++;
        int64_t len = (int64_t)(p - start);
        s->role_names[idx] = (char *)malloc((size_t)(len + 1));
        memcpy(s->role_names[idx], start, (size_t)len);
        s->role_names[idx][len] = '\0';
        idx++;
        if (p < end) p++;  /* skip the comma */
    }
}

/* MPST.new(proto_name, n_roles, roles_csv) → flat N-tuple of endpoints.
 * For N roles, returns a tuple (ep_0, ep_1, ..., ep_{N-1}) whose positions
 * match the role-name-sorted order of [roles_csv].  Endpoint i carries role
 * index i, and role_names[i] is pre-registered from [roles_csv] so that
 * name-based routing in send/recv lines up with the tuple positions. */
void *march_mpst_new(void *proto_name, int64_t n_roles, void *roles_csv) {
    (void)proto_name;
    march_mpst_session *session = mpst_session_new(n_roles);
    mpst_register_roles(session, roles_csv);
    /* Build a flat N-tuple: hdr(16) + n_roles fields (tag 0, like march_chan_new). */
    void *tup = march_alloc(16 + n_roles * 8);
    int64_t *fields = (int64_t *)((char *)tup + 16);
    for (int64_t i = 0; i < n_roles; i++)
        fields[i] = (int64_t)(intptr_t)mpst_make_endpoint(session, i, 0);
    return tup;
}

/* MPST.send(endpoint, target_role_name_string, value) → new_endpoint */
void *march_mpst_send(void *ep, void *target_role_str, void *val) {
    march_mpst_session *session = MPST_SESSION(ep);
    int64_t my_role = MPST_ROLE(ep);
    int64_t target_role = mpst_resolve_role(session, target_role_str);
    mpst_enqueue(session, my_role, target_role, val);
    __sync_add_and_fetch(&session->refcount, 1);
    void *new_ep = mpst_make_endpoint(session, my_role, 0);
    mpst_session_release(session);
    return new_ep;
}

/* MPST.recv(endpoint, source_role_name_string) → (value, new_endpoint) */
void *march_mpst_recv(void *ep, void *source_role_str) {
    march_mpst_session *session = MPST_SESSION(ep);
    int64_t my_role = MPST_ROLE(ep);
    int64_t source_role = mpst_resolve_role(session, source_role_str);
    void *val = mpst_dequeue(session, source_role, my_role);
    __sync_add_and_fetch(&session->refcount, 1);
    void *new_ep = mpst_make_endpoint(session, my_role, 0);
    mpst_session_release(session);
    void *tup = march_alloc(16 + 2 * 8);
    int64_t *tfields = (int64_t *)((char *)tup + 16);
    tfields[0] = (int64_t)(intptr_t)val;
    tfields[1] = (int64_t)(intptr_t)new_ep;
    return tup;
}

/* MPST.close(endpoint) → Unit */
int64_t march_mpst_close(void *ep) {
    march_mpst_session *session = MPST_SESSION(ep);
    mpst_session_release(session);
    return 0;
}

/* ── String.from_codepoint: encode Unicode codepoint as UTF-8 ────────── */

/* Encode a Unicode codepoint as UTF-8. Returns a March string (or None tag).
 * Validates: 0x0 ≤ cp ≤ 0x10FFFF and rejects surrogate pairs (0xD800-0xDFFF).
 * Returns: Some(utf8_string) or None (as a March option value). */
void *march_codepoint_to_utf8(int64_t cp) {
    /* Validate codepoint range */
    if (cp < 0 || cp > 0x10FFFF) {
        return march_alloc(16);  /* None: tag = 0, rc = 1 */
    }

    /* Reject surrogate pairs */
    if (cp >= 0xD800 && cp <= 0xDFFF) {
        return march_alloc(16);  /* None */
    }

    unsigned char buf[4];
    int len = 0;

    if (cp <= 0x7F) {
        /* 1-byte sequence: 0xxxxxxx */
        buf[0] = (unsigned char)cp;
        len = 1;
    } else if (cp <= 0x7FF) {
        /* 2-byte sequence: 110xxxxx 10xxxxxx */
        buf[0] = (unsigned char)(0xC0 | (cp >> 6));
        buf[1] = (unsigned char)(0x80 | (cp & 0x3F));
        len = 2;
    } else if (cp <= 0xFFFF) {
        /* 3-byte sequence: 1110xxxx 10xxxxxx 10xxxxxx */
        buf[0] = (unsigned char)(0xE0 | (cp >> 12));
        buf[1] = (unsigned char)(0x80 | ((cp >> 6) & 0x3F));
        buf[2] = (unsigned char)(0x80 | (cp & 0x3F));
        len = 3;
    } else {
        /* 4-byte sequence: 11110xxx 10xxxxxx 10xxxxxx 10xxxxxx */
        buf[0] = (unsigned char)(0xF0 | (cp >> 18));
        buf[1] = (unsigned char)(0x80 | ((cp >> 12) & 0x3F));
        buf[2] = (unsigned char)(0x80 | ((cp >> 6) & 0x3F));
        buf[3] = (unsigned char)(0x80 | (cp & 0x3F));
        len = 4;
    }

    /* Create March string from UTF-8 bytes */
    march_string *s = march_string_alloc(len);
    memcpy(s->data, buf, (size_t)len);
    s->data[len] = '\0';

    /* Wrap in Some(...) constructor: tag = 1, rc = 1, payload = string pointer */
    void *opt = march_alloc(16 + 8);
    march_hdr *hdr = (march_hdr *)opt;
    hdr->tag = 1;  /* Some tag */
    int64_t *payload = (int64_t *)((char *)opt + 16);
    payload[0] = (int64_t)(intptr_t)s;
    return opt;
}

/* ── REPL JIT persistent variable slot table ──────────────────────────────
 *
 * Each REPL variable (let x = ..., fn f = ...) is assigned a slot index at
 * declaration time.  All slots are unified int64_t: scalars (Int/Bool/Float)
 * are stored as raw bits, heap pointers are stored as intptr_t casts.
 *
 * This replaces the old "emit_prev_global_bridges" mechanism that declared
 * REPL globals as LLVM external symbols and relied on RTLD_GLOBAL resolution
 * across .so fragment boundaries — a design that leaked OCaml tagged-integer
 * representations whenever the interpreter was involved.  With slots, all
 * values live in a single persistent C array visible to every JIT fragment
 * without any cross-.so symbol resolution.
 */
#define MARCH_REPL_NSLOTS 4096
static int64_t march_repl_slots[MARCH_REPL_NSLOTS];

int64_t march_repl_get(int64_t slot) {
    return march_repl_slots[(size_t)slot];
}

void march_repl_set(int64_t slot, int64_t val) {
    march_repl_slots[(size_t)slot] = val;
}

/* The release of each slot's value, when the fragment that stored it gave
 * one: its type's deep drop (the remote shell's init fragments, see
 * lib/tir/llvm_repl.ml emit_repl_expr).  A slot is untyped here, so a
 * release must come from code that knows the type: march_decrc frees only
 * the top cell of a list or record, and a Float slot holds raw IEEE bits that
 * IS_HEAP_PTR cannot tell from a pointer.  NULL for a scalar slot. */
static void (*march_repl_slot_drops[MARCH_REPL_NSLOTS])(void *);

void march_repl_set_drop(int64_t slot, void (*drop)(void *)) {
    march_repl_slot_drops[(size_t)slot] = drop;
}

void (*march_repl_get_drop(int64_t slot))(void *) {
    return march_repl_slot_drops[(size_t)slot];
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

void march_panic(void *s);   /* march_runtime.c */

typedef struct {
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
    s->desc = strdup(desc);
    int32_t n = 0;
    for (const char *p = desc; *p; p++) if (*p == ';') n++;
    s->nfields   = n;
    s->names     = calloc(n > 0 ? n : 1, sizeof(char *));
    s->name_lens = calloc(n > 0 ? n : 1, sizeof(int64_t));
    s->kinds     = calloc(n > 0 ? n : 1, 1);
    const char *p = desc;
    for (int32_t i = 0; i < n; i++) {
        const char *colon = strchr(p, ':');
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
    pthread_mutex_lock(&rec_shape_mu);
    for (int32_t i = 0; i < rec_shape_count; i++) {
        if (strcmp(rec_shape_table[i]->desc, desc) == 0) {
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
    if (drop) drop(p); else march_decrc(p);
}

void march_decrc_erased_local(void *p) {
    if (!IS_HEAP_PTR(p)) return;
    march_rec_drop_fn drop = rec_erased_drop(p);
    if (drop) drop(p); else march_decrc_local(p);
}

static int64_t rec_field_raw(void *rec, int32_t i) {
    return *(int64_t *)((char *)rec + 16 + (size_t)i * 8);
}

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
    case 'i': return (raw << 1) | 1;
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
    if (bits & 1) { *kind = 'i'; return bits >> 1; }      /* tagged int */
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
        return bits;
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
    char *desc = malloc(strlen(s->desc) + 1);
    size_t w = 0;
    for (int32_t i = 0; i < s->nfields; i++) {
        char k = (i == fi) ? kind : s->kinds[i];
        w += (size_t)sprintf(desc + w, "%s:%c;", s->names[i], k);
    }
    return desc;
}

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
            ((march_hdr *)out)->pad = ((march_hdr *)rec)->pad;
        } else {
            char *desc = rec_desc_with_kind(s, fi, fk);
            ((march_hdr *)out)->pad = march_record_shape_intern(desc);
            free(desc);
        }
        return out;
    }
    /* New field: intern the extended shape. */
    int32_t pos;
    char *desc = rec_desc_insert(s, ks->data, ks->len, k, &pos);
    int32_t id = march_record_shape_intern(desc);
    free(desc);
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
        if (fk == 'f')      { /* raw double bits, store verbatim */ }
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
    int32_t id = march_record_shape_intern(desc);
    free(desc);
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

/* Dynamic field read for statically-unknown record types.  Returns the value
 * in UNIFORM representation ('i' fields low-bit tagged, 'f' raw double bits,
 * heap pointers verbatim): consumers view the ptr result through their static
 * type, untagging scalar views conditionally (ashr iff odd).  No incrc here —
 * Perceus inserts any needed IncRC on the projection result itself, exactly
 * like a static EField load.  Shape 0 falls back to the legacy behavior (raw
 * slot-0 read) so non-record cells reaching this path behave as before. */
void *march_record_field_dyn(void *rec, const char *name, int64_t len) {
    march_record_shape *s = rec_shape_of(rec);
    if (!s) return *(void **)((char *)rec + 16);
    int32_t i = rec_find_field(s, name, len);
    if (i < 0) {
        char buf[160];
        snprintf(buf, sizeof buf, "record field access: no field \"%.*s\" in record",
                 (int)(len < 100 ? len : 100), name);
        rec_panic(buf);
    }
    int64_t raw = rec_field_raw(rec, i);
    if (s->kinds[i] == 'i') return (void *)(intptr_t)((raw << 1) | 1);
    return (void *)(intptr_t)raw;
}

/* get_actor_field(pid, field): a PARTIAL lookup, unlike march_record_field_dyn
 * above (a total EField read that panics on a missing name) — March code,
 * most often through a small generic helper (e.g. supervision_strategies
 * .march's child_int), reads a named actor state field without statically
 * knowing whether it exists, and expects Option(b): None if absent. Reuses
 * the SAME runtime shape registry march_record_field_dyn consults — a shape
 * id stamped into the actor struct header's pad word at spawn time (the
 * EAlloc actor-struct branch in llvm_emit.ml, guarded by
 * Tir_names.is_actor_struct_name) — so this works regardless of whether the
 * caller's static Pid(a) type is concrete or still an unresolved type
 * variable (the realistic case: nothing in get_actor_field's own signature
 * forces monomorphization on `a` through an indirecting helper function).
 * Returns a niche-tagged Option: NULL = None, (n<<1)|1 = Some(n) for an 'i'
 * (Int/Bool/Unit/Atom) field, the raw pointer verbatim for anything else —
 * matching march_record_field_dyn's found-value convention exactly. */
void *march_get_actor_field(void *pid, void *name) {
    march_string *ns = (march_string *)name;
    march_record_shape *s = rec_shape_of(pid);
    if (!s) return NULL;
    int32_t i = rec_find_field(s, ns->data, ns->len);
    if (i < 0) {
        /* An actor compiled with --hot-reload keeps its state in a separate
         * record the struct's $f_state field points at (lower_actor.ml);
         * look the name up there. */
        int32_t si = rec_find_field(s, "$f_state", 8);
        if (si < 0 || s->kinds[si] == 'i') return NULL;
        void *st = (void *)(intptr_t)rec_field_raw(pid, si);
        if (!st || !(s = rec_shape_of(st))) return NULL;
        i = rec_find_field(s, ns->data, ns->len);
        if (i < 0) return NULL;
        pid = st;
    }
    /* Typed `Pid(a) -> String -> Option(Int)`: only an immediate ('i':
     * Int/Bool/Unit/Atom) field is returned.  A pointer or float field is
     * None: handing its raw bits back as a value was an unchecked cast (and
     * an unowned reference). */
    if (s->kinds[i] != 'i') return NULL;
    /* A relaxed atomic load (the same `ldr` as a plain one): this reads
     * another actor's live state from outside it, and a supervisor's
     * child-pid word is stored by the runtime from whichever thread ran
     * the restart (march_runtime.c, sup_slot_publish). */
    int64_t raw = __atomic_load_n((int64_t *)((char *)pid + 16 + (size_t)i * 8),
                                  __ATOMIC_RELAXED);
    return (void *)(intptr_t)((raw << 1) | 1);
}

/* Record update (`{ r with f: v, ... }`) for statically-unknown record types
 * (the EUpdate counterpart of march_record_field_dyn above): one allocation,
 * the base cell's fields copied, the named fields overwritten.  Varargs are
 * [n] quadruples of (const char *name, int64_t name_len, void *value, int64_t
 * kind); values arrive in UNIFORM representation (scalars low-bit tagged)
 * with the call site's static kind char, exactly like march_record_put.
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
        ((march_hdr *)out)->pad = ((march_hdr *)rec)->pad;
    } else {
        char *desc = malloc(strlen(s->desc) + 1);
        size_t w = 0;
        for (int32_t i = 0; i < s->nfields; i++)
            w += (size_t)sprintf(desc + w, "%s:%c;", s->names[i], new_kinds[i]);
        ((march_hdr *)out)->pad = march_record_shape_intern(desc);
        free(desc);
    }
    free(names); free(lens); free(vals); free(kins); free(idx);
    free(is_upd); free(upd_bits); free(new_kinds);
    return out;
}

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
        fprintf(stderr,
                "march_html_escape_ctx: expected a String, got %s. The caller "
                "in lib/tir/llvm_emit.ml must normalise the value before "
                "calling; this function never dispatches on a heap tag.\n",
                (((uintptr_t)v & 1u) != 0) ? "an immediate" : "a constructor");
        abort();
    }
    return mh_escape_string(escaper_id, v);
}

static int32_t iolist_type_id(void);   /* defined with the ctor table below */
static int is_iolist_type_id(int32_t tid);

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
        int len = mh_i64_to_dec((intptr_t)v >> 1, b);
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
        fprintf(stderr,
                "march_html_auto_escape: refusing to flatten constructor tag "
                "%d as an IOList (IOList has only tags 0..2). Pass a String, "
                "an immediate, or a real IOList; see the html_auto_escape "
                "dispatch in lib/tir/llvm_emit.ml.\n",
                ((march_hdr *)v)->tag);
        abort();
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
       partial tag guard above, unchanged. */
    {
        int32_t tid = march_hdr_type_id(v);
        if (tid != 0 && !is_iolist_type_id(tid)) {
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
static pthread_mutex_t ctor_tbl_mu = PTHREAD_MUTEX_INITIALIZER;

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
        ctor_id_map *nm = calloc(1, sizeof(ctor_id_map) + (size_t)cap * sizeof(ctor_id_slot));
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
    if (strcmp(ctor_types[s->index - 1].name, name) == 0) return; /* same name, equivalent table */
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

/* Set while ctor_render falls back to the generic renderer for a cell whose
 * header id resolved but whose tag/kind did not match its rows: without it
 * the generic renderer's hook would hand the same cell straight back. */
static __thread int ctor_dyn_suppress = 0;
static void *ctor_render_dyn(void *v, int repr);

/* Copy [n] bytes of [p] into a fresh NUL-terminated buffer. */
static char *ctor_strndup(const char *p, size_t n) {
    char *s = malloc(n + 1);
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
    row->fields = n > 0 ? calloc((size_t)n, sizeof(march_ctor_field)) : NULL;
    for (int32_t i = 0; i < n; i++) {
        const char *comma = p;
        while (comma < end && *comma != ',') comma++;
        row->fields[i].kind = *p;
        row->fields[i].type_id = 0;
        if (*p == 'A') {
            int32_t local = (int32_t)strtol(p + 1, NULL, 10);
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
    pthread_mutex_lock(&ctor_tbl_mu);
    if (*cache != 0) { pthread_mutex_unlock(&ctor_tbl_mu); return *cache - 1; }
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
        march_ctor_type *grown = malloc((size_t)want * sizeof(*ctor_types));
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
        const char *eol = strchr(p, '\n');
        if (!eol) break;
        if (*p == 'T') {
            const char *f1 = strchr(p, '\t') + 1;         /* local id */
            int32_t local = (int32_t)strtol(f1, NULL, 10);
            const char *f2 = strchr(f1, '\t') + 1;        /* kind */
            const char *f3 = strchr(f2, '\t') + 1;        /* name */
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
                const char *e2 = strchr(q, '\n');
                if (!e2) break;
                nrows++;
                q = e2 + 1;
            }
            cur->nrows = nrows;
            cur->rows = nrows > 0 ? calloc((size_t)nrows, sizeof(march_ctor_row)) : NULL;
            row_i = 0;
        } else if (cur && row_i < cur->nrows && (*p == 'C' || *p == 'F')) {
            march_ctor_row *row = &cur->rows[row_i++];
            const char *f1 = strchr(p, '\t') + 1;
            if (*p == 'C') {
                row->tag = (int32_t)strtol(f1, NULL, 10);
                const char *f2 = strchr(f1, '\t') + 1;     /* ctor name */
                const char *f3 = strchr(f2, '\t');         /* field list */
                row->name = ctor_strndup(f2, (size_t)(f3 - f2));
                ctor_parse_fields(row, f3 + 1, eol, base);
            } else {
                row->tag = row_i - 1;
                const char *f2 = strchr(f1, '\t');         /* field kind */
                row->name = ctor_strndup(f1, (size_t)(f2 - f1));
                ctor_parse_fields(row, f2 + 1, eol, base);
            }
        }
        p = eol + 1;
    }
    *cache = base + 1;
    /* From here on the generic renderer can resolve header ids. */
    march_render_dyn_hook = ctor_render_dyn;
    pthread_mutex_unlock(&ctor_tbl_mu);
    return base;
}

/* ── Rendering ──────────────────────────────────────────────────────── */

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
    b->p = realloc(b->p, want);
    b->cap = want;
}
static void cb_puts(ctor_buf *b, const char *s, size_t n) {
    cb_need(b, n); memcpy(b->p + b->len, s, n); b->len += n; b->p[b->len] = '\0';
}
static void cb_putz(ctor_buf *b, const char *s) { cb_puts(b, s, strlen(s)); }
static void cb_putc(ctor_buf *b, char c) { cb_puts(b, &c, 1); }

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
                    char e[5];
                    snprintf(e, sizeof(e), "\\x%02x", (unsigned)c);
                    cb_putz(b, e);
                } else cb_putc(b, (char)c);
        }
    }
    cb_putc(b, '"');
}

/* Depth cap: the table cannot describe a cyclic type, but a corrupted or
 * mis-typed slot could still walk one, and printing is never worth a stack
 * overflow. */
#define CTOR_MAX_DEPTH 24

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
        case 'i': {
            char tmp[24];
            int n = snprintf(tmp, sizeof(tmp), "%lld", (long long)raw);
            cb_puts(b, tmp, (size_t)n);
            break;
        }
        case 'b': cb_putz(b, raw ? "true" : "false"); break;
        case 'I': {
            char tmp[24];
            int n = snprintf(tmp, sizeof(tmp), "%lld", (long long)(raw >> 1));
            cb_puts(b, tmp, (size_t)n);
            break;
        }
        case 'B': cb_putz(b, (raw >> 1) ? "true" : "false"); break;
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
            int is_str = fv
                && (march_str_is_inline(fv)
                    || (IS_HEAP_PTR(fv) && ((march_hdr *)fv)->tag == MARCH_STRING_TAG));
            if (is_str) {
                char scratch[24];
                const char *d = march_str_data(fv, scratch);
                if (d) { cb_put_nested_str(b, d, march_str_len(fv), repr); break; }
            }
            /* Carry the convention across the generic renderer: its hook
             * renders a stamped cell back through ctor_render. */
            cb_put_march_string(b, march_value_to_string_mode(fv, repr), 1);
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
        void *nm = march_atom_name_registered(a);
        if (nm) cb_put_march_string(b, nm, 1);
        else cb_putz(b, ":<atom>");
        return;
    }
    int64_t *f = march_atom_cell_slots(a);
    void *nm = march_atom_name_registered(f[0]);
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
        int64_t raw = f[2 + i];
        march_ctor_field fld = atom_cell_field(f, i, desc);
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
    int64_t v = (int64_t)(intptr_t)a;
    if (!march_atom_is_cell(v)) return march_hash_int(v);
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
    free(b.p);
    return (int64_t)(h & UINT64_C(0x3FFFFFFFFFFFFFFF));
}

void *march_atom_value_to_string(void *a) {
    ctor_buf b = { NULL, 0, 0 };
    atom_render(&b, (int64_t)(intptr_t)a, 0);
    void *s = march_string_lit(b.p ? b.p : "", (int64_t)b.len);
    free(b.p);
    return s;
}

/* march_atom_value_to_string for the REPL JIT's value printer (pp_atom,
 * lib/jit/repl_jit.ml), which dlsym's it: a C string, so the caller never
 * decodes a March String.  Writes at most [cap] - 1 bytes and a NUL into
 * [buf] and returns the full length, so a short buffer is retried. */
int64_t march_atom_value_cstr(void *a, char *buf, int64_t cap) {
    ctor_buf b = { NULL, 0, 0 };
    atom_render(&b, (int64_t)(intptr_t)a, 0);
    if (buf && cap > 0) {
        size_t n = b.len < (size_t)cap ? b.len : (size_t)cap - 1;
        if (n > 0) memcpy(buf, b.p, n);
        buf[n] = '\0';
    }
    free(b.p);
    return (int64_t)b.len;
}

static int64_t ctor_slot(void *v, int32_t i) {
    return *(int64_t *)((char *)v + 16 + (size_t)i * 8);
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
    return t->kind == 'V' && strcmp(t->name, "List") == 0;
}

/* The `__show_elem` builtin (the prelude's List / Option / Result / tuple
 * Show impls): [shown] is `show(x)`.  A String element prints quoted and
 * escaped, like a String inside a record or a constructor; anything else
 * keeps its own `show`.  The emitter calls this only where [x]'s static type
 * is String, but that type is also what Mono gives a dangling type variable,
 * so [x] is classified here: a tagged immediate or a non-String cell returns
 * [shown] unchanged.  Borrows both arguments; the result is owned. */
void *march_show_elem(void *x, void *shown) {
    int is_str = x && ((uintptr_t)x & 1u) == 0
        && (march_str_is_inline(x)
            || (IS_HEAP_PTR(x) && ((march_hdr *)x)->tag == MARCH_STRING_TAG));
    if (!is_str) { march_incrc(shown); return shown; }
    char scratch[24];
    const char *d = shown ? march_str_data(shown, scratch) : NULL;
    ctor_buf b = { NULL, 0, 0 };
    cb_put_escaped(&b, d ? d : "", d ? march_str_len(shown) : 0);
    void *s = march_string_lit(b.p ? b.p : "", (int64_t)b.len);
    free(b.p);
    return s;
}

/* Generic-renderer fallback for a cell the table could not walk.  [nohook]
 * is set when the cell's own header id resolved to [type_id] and still did
 * not match: the generic renderer would consult the hook, which would hand
 * the same cell back here.  [repr] is passed through so the generic
 * renderer's hook keeps this render's convention. */
static void ctor_put_generic(ctor_buf *b, void *v, int nohook, int repr) {
    if (nohook) ctor_dyn_suppress++;
    cb_put_march_string(b, march_value_to_string_mode(v, repr), 1);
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
                 && strcmp(ctor_types[type_id - 1].name, ctor_types[hdr - 1].name) == 0))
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
            ctor_render_field(b, ctor_slot(v, i),
                              t->rows[i].nfields > 0 ? t->rows[i].fields[0]
                                                     : (march_ctor_field){ 'p', 0 },
                              depth, repr);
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
            ctor_render_field(b, ctor_slot(v, i), r->fields[i], depth + 1, repr);
        }
        cb_putc(b, ')');
        return;
    }
    march_ctor_row *row = ctor_row_for_tag(t, tag);
    if (!row) { ctor_put_generic(b, v, 1, repr); return; }
    if (ctor_type_is_list(t)) {
        if (strcmp(row->name, "Nil") == 0) { cb_putz(b, "[]"); return; }
        if (strcmp(row->name, "Cons") == 0 && row->nfields == 2) {
            cb_putc(b, '[');
            void *cur = v;
            march_ctor_row *r = row;
            int first = 1, guard = 0;
            while (r && strcmp(r->name, "Cons") == 0 && r->nfields == 2
                   && guard++ < 1000000) {
                if (!first) cb_putz(b, ", ");
                first = 0;
                ctor_render_field(b, ctor_slot(cur, 0), r->fields[0], depth + 1, repr);
                void *next = (void *)(uintptr_t)ctor_slot(cur, 1);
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
        ctor_render_field(b, ctor_slot(v, i), row->fields[i], depth + 1, repr);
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
    int32_t nfields;             /* EV_NODE */
} eq_view;

static eq_view eq_view_typed(int64_t raw, int32_t type_id);

/* A slot whose static type is unknown: classify by the word and its header,
 * as ctor_render_field's default arm does. */
static eq_view eq_view_erased(int64_t raw) {
    eq_view r = { EV_OPAQUE, raw, 0, 0.0, 0, NULL, 0 };
    void *v = (void *)(uintptr_t)raw;
    if (raw & 1) { r.cls = EV_IMM; return r; }
    if (v && march_str_is_inline(v)) { r.cls = EV_STR; return r; }
    if (!IS_HEAP_PTR(v)) return r;
    int32_t tag = ((march_hdr *)v)->tag;
    if (tag == MARCH_STRING_TAG) r.cls = EV_STR;
    else if (tag == MARCH_ATOM_TAG) r.cls = EV_ATOM;
    else if (tag == MARCH_FLOAT_TAG) { r.cls = EV_FLOAT; r.d = march_unbox_float(v); }
    else if (tag >= 0) {
        int32_t dyn = ctor_type_index_for_hdr(v);
        if (dyn > 0) return eq_view_typed(raw, dyn);
    }
    return r;
}

/* A slot the descriptor says holds a value of type [type_id]: the same
 * decisions, in the same order, as ctor_render. */
static eq_view eq_view_typed(int64_t raw, int32_t type_id) {
    eq_view r = { EV_OPAQUE, raw, 0, 0.0, 0, NULL, 0 };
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
        && !(t->inst && t->name && strcmp(t->name, ctor_types[hdr - 1].name) == 0))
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
    eq_view r = { EV_OPAQUE, raw, 0, 0.0, 0, NULL, 0 };
    switch (f.kind) {
        case 'i': r.cls = EV_INT;  r.n = raw; return r;
        case 'I': r.cls = EV_INT;  r.n = raw >> 1; return r;
        case 'b': r.cls = EV_BOOL; r.n = raw != 0; return r;
        case 'B': r.cls = EV_BOOL; r.n = (raw >> 1) != 0; return r;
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
    int64_t raw = ctor_slot((void *)(uintptr_t)v->raw, i);
    if (v->kind != 'R') return eq_view_field(raw, v->rows->fields[i]);
    const march_ctor_row *fr = &v->rows[i];
    return eq_view_field(raw, fr->nfields > 0 ? fr->fields[0] : (march_ctor_field){ 'p', 0 });
}

/* Do two nodes have the same constructor (or both be tuples, or records with
 * the same field names), with the same number of fields? */
static int eq_same_node(const eq_view *a, const eq_view *b) {
    if (a->nfields != b->nfields) return 0;
    int a_ctor = a->kind != 'R' && a->kind != 'U';
    int b_ctor = b->kind != 'R' && b->kind != 'U';
    if (a_ctor != b_ctor || (!a_ctor && a->kind != b->kind)) return 0;
    if (a->rows == b->rows || a->kind == 'U') return 1;
    if (a_ctor) return strcmp(a->rows->name, b->rows->name) == 0;
    for (int32_t i = 0; i < a->nfields; i++)
        if (strcmp(a->rows[i].name, b->rows[i].name) != 0) return 0;
    return 1;
}

static int eq_str(int64_t a, int64_t b) {
    if (a == b) return 1;
    void *sa = (void *)(uintptr_t)a, *sb = (void *)(uintptr_t)b;
    int64_t n = sa ? march_str_len(sa) : 0;
    if (n != (sb ? march_str_len(sb) : 0)) return 0;
    if (n == 0) return 1;
    char ba[24], bb[24];
    return memcmp(march_str_data(sa, ba), march_str_data(sb, bb), (size_t)n) == 0;
}

/* Recursive in every field but the last, which is a loop, so a long list's
 * spine does not grow the stack. */
static int eq_views(eq_view a, eq_view b) {
    for (;;) {
        /* An erased immediate takes the other side's reading. */
        if (a.cls == EV_IMM && b.cls != EV_IMM) { eq_view t = a; a = b; b = t; }
        if (b.cls == EV_IMM) {
            switch (a.cls) {
                case EV_INT: case EV_BOOL: return a.n == b.raw >> 1;
                case EV_UNIT:              return b.raw >> 1 == 0;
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
            case EV_OPAQUE: return march_poly_eq((void *)(intptr_t)a.raw,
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
    return eq_view_field(f[2 + i], atom_cell_field(f, i, desc));
}

/* Structural == on two Atom values (see march_runtime.h's payload-atom
 * block).  Two nullary atoms are equal iff their hashes are; a nullary atom
 * never equals a payload atom; two payload atoms are equal iff they have the
 * same name, the same payload count and pairwise-equal payloads. */
int64_t march_atom_eq(void *ap, void *bp) {
    int64_t a = (int64_t)(intptr_t)ap, b = (int64_t)(intptr_t)bp;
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
        return march_value_to_string(v);
    ctor_buf b = { NULL, 0, 0 };
    ctor_render(&b, v, type_id, 0, 1);
    void *s = march_string_lit(b.p ? b.p : "", (int64_t)b.len);
    free(b.p);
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
    free(b.p);
    return s;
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

/* ── IOList.to_string, native (iolist_to_string) ─────────────────────────
 *
 * Two passes over the tree -- size, then copy straight into the one result
 * String -- with an explicit stack, so a long `append(acc, x)` chain (a left
 * spine one level deeper per append) cannot overflow the C stack.  The March
 * definition in stdlib/iolist.march built a cons cell per leaf, reversed the
 * list and joined it; Lower_expr routes native calls here instead.  Borrows
 * [iol]. */
typedef struct { void **p; int64_t n, cap; void *small[64]; } iol_stack;

static void iol_push(iol_stack *s, void *x) {
    if (s->n == s->cap) {
        int64_t cap = s->cap * 2;
        void **g = malloc((size_t)cap * sizeof *g);
        memcpy(g, s->p, (size_t)s->n * sizeof *g);
        if (s->p != s->small) free(s->p);
        s->p = g; s->cap = cap;
    }
    s->p[s->n++] = x;
}

/* Visit the leaves of [iol] in order; [buf] NULL measures. */
static int64_t iol_walk(void *iol, char *buf) {
    iol_stack st; st.p = st.small; st.n = 0; st.cap = 64;
    int64_t off = 0;
    void *node = iol;
    for (;;) {
        /* [node] is an IOList cell (or NULL); a pushed entry is a List cell
           whose remaining elements are still to visit. */
        if (node) {
            int32_t tag = *(int32_t *)((char *)node + 8);
            if (tag == 1) {
                void *str = *(void **)((char *)node + 16);
                if (str) {
                    int64_t n = march_str_len(str);
                    if (buf) {
                        char sso[MARCH_SSO_MAX + 1];
                        memcpy(buf + off, march_str_data(str, sso), (size_t)n);
                    }
                    off += n;
                }
            } else if (tag == 2) {
                iol_push(&st, *(void **)((char *)node + 16));
            }
        }
        node = NULL;
        while (st.n > 0) {
            void *lst = st.p[st.n - 1];
            if (!lst || *(int32_t *)((char *)lst + 8) == 0) { st.n--; continue; }
            node = *(void **)((char *)lst + 16);
            st.p[st.n - 1] = *(void **)((char *)lst + 24);
            break;
        }
        if (!node && st.n == 0) break;
    }
    if (st.p != st.small) free(st.p);
    return off;
}

/* Release one reference to the IOList [iol], freeing every cell that
   reference kept alive, iteratively.  The compiler's synthesized drop for
   IOList recurses once per tree level, and an `append(acc, x)` loop builds
   a left spine one level deeper per append, so dropping a 100k-append
   document that way overflows the native stack (the stdlib to_string this
   builtin replaces consumed the tree level by level and never did).
   Uses the deep-drop primitives (march_decrc_last / march_free_last), so
   every cell is decremented with the same atomic policy as a synthesized
   drop.  A stack entry with bit 0 set is a List cell, otherwise an IOList
   cell (heap cells are 8-byte aligned). */
static void iol_release(void *iol) {
    iol_stack st; st.p = st.small; st.n = 0; st.cap = 64;
    iol_push(&st, iol);
    while (st.n > 0) {
        uintptr_t e = (uintptr_t)st.p[--st.n];
        void *c = (void *)(e & ~(uintptr_t)1);
        if (!march_decrc_last(c)) continue;
        int32_t tag = *(int32_t *)((char *)c + 8);
        if (e & 1) {                     /* List: Cons(head, tail) */
            if (tag == 1) {
                void *head = *(void **)((char *)c + 16);
                void *tail = *(void **)((char *)c + 24);
                iol_push(&st, (void *)((uintptr_t)tail | 1));
                iol_push(&st, head);
            }
        } else if (tag == 1) {           /* Str(String) */
            march_decrc(*(void **)((char *)c + 16));
        } else if (tag == 2) {           /* Segments(List(IOList)) */
            iol_push(&st, (void *)((uintptr_t)*(void **)((char *)c + 16) | 1));
        }
        march_free_last(c);
    }
    if (st.p != st.small) free(st.p);
}

/* IOList.to_string.  CONSUMES [iol] (Borrow lists it owned): the tree is
   released here, iteratively, after the copy. */
void *march_iolist_to_string(void *iol) {
    void *res;
    void *str = (iol && *(int32_t *)((char *)iol + 8) == 1)
                    ? *(void **)((char *)iol + 16) : NULL;
    if (str) {
        /* A single leaf is its own String: share it. */
        march_incrc(str);
        res = str;
    } else {
        int64_t sz = iol_walk(iol, NULL);
        march_string *r = (march_string *)march_string_alloc(sz);
        iol_walk(iol, r->data);
        r->data[sz] = '\0';
        res = r;
    }
    iol_release(iol);
    return res;
}

/* ── ~H whole-template render (html_render) ────────────────────────────────
 *
 * The native lowering of a `~H` template (Lower_expr, IOList.html_template):
 * every literal chunk and hole of one template arrives here in a single call,
 * as parallel arrays of part kinds and values, and each run of parts between
 * nested IOLists is sized once and written into ONE String.  A template with
 * no nested partial is therefore one String plus its leaf, where the generic
 * lowering built a leaf per literal, a cons cell per part, and a temporary
 * String per escaped hole (about 15 allocations for a two-hole table row).
 *
 * A part kind is (HR_* << 16) | escaper id.  Every value is BORROWED
 * (Borrow.all_args_borrowed_builtins); a nested IOList that is linked into the
 * result gets a reference of its own.  The emitter (Llvm_emit_html.
 * emit_html_render) normalises anything it cannot pass raw -- a Safe, a
 * Float, a user ADT -- to an already-escaped String (HR_VERB) and releases it
 * after the call, so the escaping and trust decisions stay where
 * emit_html_escape_ctx_static makes them. */
#define HR_LIT    1   /* literal chunk: copied as is */
#define HR_IOLIST 2   /* nested IOList: linked in, not copied */
#define HR_INT    3   /* raw Int (in the pointer slot); ids HTML/ATTR/NONE only */
#define HR_STR    4   /* String, escaped with the part's id */
#define HR_VERB   5   /* String already escaped/trusted: copied as is */
#define HR_DYN    6   /* erased value: decided by header type id at run time */
#define HR_RAW    7   /* hb_render only: literal bytes (a C constant), length
                         in bits 24.. of the kind word */

static void *hr_iolist_cell(int32_t tag, void *field) {
    void *c = march_alloc(field ? 24 : 16);
    ((march_hdr *)c)->tag = tag;
    ((march_hdr *)c)->pad = iolist_type_id();
    if (field) *(void **)((char *)c + 16) = field;
    return c;
}

static int32_t hr_list_type_id(void) {
    static int32_t id = 0;
    return march_type_id_memo(&id, "List");
}

static int hr_dec_len(int64_t n) {
    uint64_t u = n < 0 ? (uint64_t)0 - (uint64_t)n : (uint64_t)n;
    int len = n < 0 ? 1 : 0;
    do { len++; u /= 10; } while (u);
    return len;
}

#define HR_SLACK 16
/* Copy [n] bytes to a destination that has HR_SLACK spare bytes. Short
   fragments (the common case: literal template text, ids) use two
   overlapping fixed-width moves instead of a libc memcpy call. */
static inline void hr_copy(char *o, const char *d, size_t n) {
    if (n >= 8 && n <= 16) {
        uint64_t a, b;
        memcpy(&a, d, 8); memcpy(&b, d + n - 8, 8);
        memcpy(o, &a, 8); memcpy(o + n - 8, &b, 8);
    } else if (n >= 4 && n < 8) {
        uint32_t a, b;
        memcpy(&a, d, 4); memcpy(&b, d + n - 4, 4);
        memcpy(o, &a, 4); memcpy(o + n - 4, &b, 4);
    } else if (n < 4) {
        for (size_t t = 0; t < n; t++) o[t] = d[t];
    } else if (n <= 256) {
        /* 16-byte moves, the last one overlapping: reads exactly [n]. */
        size_t t = 0;
        for (; t + 16 < n; t += 16) memcpy(o + t, d + t, 16);
        memcpy(o + n - 16, d + n - 16, 16);
    } else {
        memcpy(o, d, n);
    }
}

static int hr_needs_no_escape(void *x, int attr) {
    char sso[MARCH_SSO_MAX + 1];
    const char *d = march_str_data(x, sso);
    return march_html_escape_extra(d, (size_t)march_str_len(x), attr) == 0;
}

void *march_html_render(int64_t n, const int64_t *kinds, void *const *vals) {
    enum { SMALL = 32 };
    int64_t k_small[SMALL]; void *v_small[SMALL]; int64_t sz_small[SMALL];
    int64_t *k  = n <= SMALL ? k_small  : malloc((size_t)n * sizeof *k);
    void   **v  = n <= SMALL ? v_small  : malloc((size_t)n * sizeof *v);
    int64_t *sz = n <= SMALL ? sz_small : malloc((size_t)n * sizeof *sz);
    int has_dyn = 0;

    /* Resolve erased parts first: a genuine IOList in HTML context is linked
       in (march_html_hole_dyn's rule); anything else becomes the String
       march_html_escape_ctx_dyn produces, released at the end. */
    for (int64_t i = 0; i < n; i++) {
        k[i] = kinds[i]; v[i] = vals[i];
        if ((k[i] >> 16) != HR_DYN) continue;
        int64_t id = k[i] & 0xFFFF;
        void *x = v[i];
        if (id == 0 && x && ((uintptr_t)x & 1u) == 0 && IS_HEAP_PTR(x)
            && ((march_hdr *)x)->tag >= 0
            && is_iolist_type_id(march_hdr_type_id(x))) {
            k[i] = (int64_t)HR_IOLIST << 16;
        } else {
            v[i] = march_html_escape_ctx_dyn(id, x);
            k[i] = ((int64_t)HR_DYN << 16) | 0x8000;   /* owned verbatim String */
            has_dyn = 1;
        }
    }

    void *out[SMALL]; void **segs = out; int64_t nseg = 0, cap = SMALL;
    int64_t i = 0;
    while (i < n) {
        if ((k[i] >> 16) == HR_IOLIST) {
            void *x = v[i++];
            if (!x) continue;
            march_incrc(x);
            if (nseg == cap) {
                void **g = malloc((size_t)(cap * 2) * sizeof *g);
                memcpy(g, segs, (size_t)nseg * sizeof *g);
                if (segs != out) free(segs);
                segs = g; cap *= 2;
            }
            segs[nseg++] = x;
            continue;
        }
        /* A run of one String that needs no escaping -- a template that is
           all literal text, or a literal between two nested IOLists -- is
           linked in rather than copied (a literal is immortal, so this is
           what IOList.from_string(lit) did). */
        if (i + 1 >= n || (k[i + 1] >> 16) == HR_IOLIST) {
            int kind = (int)(k[i] >> 16), id = (int)(k[i] & 0x7FFF);
            void *x = v[i];
            int plain = kind == HR_LIT || kind == HR_VERB
                || (kind == HR_STR && (id == MARCH_ESC_NONE
                    || ((id == MARCH_ESC_HTML || id == MARCH_ESC_ATTR)
                        && hr_needs_no_escape(x, id == MARCH_ESC_ATTR))));
            if (plain && kind != HR_DYN) {
                i++;
                if (march_str_len(x) == 0) continue;
                march_incrc(x);
                if (nseg == cap) {
                    void **g = malloc((size_t)(cap * 2) * sizeof *g);
                    memcpy(g, segs, (size_t)nseg * sizeof *g);
                    if (segs != out) free(segs);
                    segs = g; cap *= 2;
                }
                segs[nseg++] = march_iolist_leaf(x);
                continue;
            }
        }
        /* Size the run [i, j). */
        int64_t j = i, total = 0;
        for (; j < n && (k[j] >> 16) != HR_IOLIST; j++) {
            int kind = (int)(k[j] >> 16);
            int id = (int)(k[j] & 0x7FFF);
            if (kind == HR_INT) { sz[j] = hr_dec_len((intptr_t)v[j]); total += sz[j]; continue; }
            char sso[MARCH_SSO_MAX + 1];
            const char *d = march_str_data(v[j], sso);
            int64_t len = march_str_len(v[j]);
            if (kind == HR_STR) {
                if (id == MARCH_ESC_HTML || id == MARCH_ESC_ATTR)
                    len += (int64_t)march_html_escape_extra(d, (size_t)len, id == MARCH_ESC_ATTR);
                else if (id != MARCH_ESC_NONE)
                    len = (int64_t)march_ctx_escape(id, d, (size_t)len, NULL);
            }
            sz[j] = len; total += len;
        }
        if (total > 0) {
            /* HR_SLACK spare bytes past the payload let the escaper and
               hr_copy use fixed-width stores right up to the end of the
               run; the string's length is set back to the payload. */
            march_string *r = (march_string *)march_string_alloc(total + HR_SLACK);
            r->len = total;
            char *o = r->data;
            char *const oend = r->data + total + HR_SLACK;
            for (int64_t q = i; q < j; q++) {
                int kind = (int)(k[q] >> 16);
                int id = (int)(k[q] & 0x7FFF);
                if (kind == HR_INT) { mh_i64_to_dec((intptr_t)v[q], o); o += sz[q]; continue; }
                char sso[MARCH_SSO_MAX + 1];
                const char *d = march_str_data(v[q], sso);
                size_t len = (size_t)march_str_len(v[q]);
                if (kind == HR_STR && id != MARCH_ESC_NONE) {
                    if (id == MARCH_ESC_HTML || id == MARCH_ESC_ATTR)
                        march_html_escape_write_n(o, (size_t)(oend - o), d, len, id == MARCH_ESC_ATTR);
                    else
                        march_ctx_escape(id, d, len, o);
                } else {
                    hr_copy(o, d, len);
                }
                o += sz[q];
            }
            *o = '\0';
            if (nseg == cap) {
                void **g = malloc((size_t)(cap * 2) * sizeof *g);
                memcpy(g, segs, (size_t)nseg * sizeof *g);
                if (segs != out) free(segs);
                segs = g; cap *= 2;
            }
            segs[nseg++] = march_iolist_leaf(r);
        }
        i = j;
    }

    void *res;
    if (nseg == 0)      res = hr_iolist_cell(0, NULL);           /* Empty */
    else if (nseg == 1) res = segs[0];
    else {
        void *lst = march_alloc(16);                              /* Nil */
        ((march_hdr *)lst)->pad = hr_list_type_id();
        for (int64_t q = nseg - 1; q >= 0; q--) {
            void *c = march_alloc(32);
            ((march_hdr *)c)->tag = 1;                            /* Cons */
            ((march_hdr *)c)->pad = hr_list_type_id();
            ((void **)((char *)c + 16))[0] = segs[q];
            ((void **)((char *)c + 16))[1] = lst;
            lst = c;
        }
        res = hr_iolist_cell(2, lst);                             /* Segments */
    }

    if (has_dyn)
        for (int64_t q = 0; q < n; q++)
            if (k[q] == (((int64_t)HR_DYN << 16) | 0x8000)) march_decrc(v[q]);
    if (segs != out) free(segs);
    if (k != k_small) { free(k); free(v); free(sz); }
    return res;
}

/* ── ~H render buffer (hb_new / hb_render / hb_finish) ─────────────────────
 *
 * Destination-passing rendering (Tir pass Html_dps): a function whose result
 * is a ~H template gets an `f$hb(hb, ...)` variant that appends its output to
 * a buffer instead of returning an IOList, and a partial called directly in a
 * hole -- `${price(x)}`, or `IOList.from_list(List.map(xs, fn x -> card(x)))`
 * -- appends straight into the caller's buffer.  A whole page then renders
 * into ONE String with no IOList tree to build, walk and free (Askama's
 * model).  The buffer is a march_string grown by doubling; hb_finish hands it
 * over as the result's single leaf without copying (the bytes past [len] are
 * slack the allocator frees with the string).
 *
 * The handle is passed as an Int (a plain C pointer, never a March value), so
 * Perceus never counts it.  Every hb_new is matched by exactly one hb_finish
 * in the code Html_dps generates. */
typedef struct { march_string *s; int64_t cap; } march_hb;

#define HB_INIT 256
#define HB_HINT_MAX (64 * 1024)

/* The size the last pages on this thread came to, decaying slowly, so a
   page's buffer usually starts big enough and never regrows. */
static __thread int64_t hb_hint = HB_INIT;

int64_t march_hb_new(void) {
    march_hb *h = malloc(sizeof *h);
    if (!h) { fputs("march: out of memory\n", stderr); exit(1); }
    int64_t cap = hb_hint;
    h->s = (march_string *)march_string_alloc(cap + HR_SLACK);
    h->s->len = 0;
    h->cap = cap;
    return (int64_t)(intptr_t)h;
}

/* Room for [more] bytes past the current length, plus HR_SLACK. */
static char *hb_reserve(march_hb *h, int64_t more) {
    int64_t need = h->s->len + more;
    if (need > h->cap) {
        int64_t cap = h->cap * 2;
        while (cap < need) cap *= 2;
        march_string *g = (march_string *)march_string_alloc(cap + HR_SLACK);
        memcpy(g->data, h->s->data, (size_t)h->s->len);
        g->len = h->s->len;
        march_decrc(h->s);
        h->s = g;
        h->cap = cap;
    }
    return h->s->data + h->s->len;
}

/* Append one ~H template's parts -- the same (kinds, vals) arrays
 * march_html_render takes, every value BORROWED.  A nested IOList is copied
 * in (its tree stays the caller's); everything else is escaped in place. */
void march_hb_render(int64_t hbv, int64_t n, const int64_t *kinds, void *const *vals) {
    march_hb *h = (march_hb *)(intptr_t)hbv;
    for (int64_t i = 0; i < n; i++) {
        int kind = (int)((kinds[i] >> 16) & 0xFF);
        if (kind == HR_RAW) {
            int64_t len = kinds[i] >> 24;
            char *o = hb_reserve(h, len);
            hr_copy(o, (const char *)vals[i], (size_t)len);
            h->s->len += len;
            continue;
        }
        int id = (int)(kinds[i] & 0x7FFF);
        void *x = vals[i];
        void *owned = NULL;
        if (kind == HR_DYN) {
            int64_t eid = kinds[i] & 0xFFFF;
            if (eid == 0 && x && ((uintptr_t)x & 1u) == 0 && IS_HEAP_PTR(x)
                && ((march_hdr *)x)->tag >= 0
                && is_iolist_type_id(march_hdr_type_id(x))) {
                kind = HR_IOLIST;
            } else {
                owned = x = march_html_escape_ctx_dyn(eid, x);
                kind = HR_VERB;
            }
        }
        if (kind == HR_IOLIST) {
            if (!x) continue;
            int64_t sz = iol_walk(x, NULL);
            char *o = hb_reserve(h, sz);
            iol_walk(x, o);
            h->s->len += sz;
            continue;
        }
        if (kind == HR_INT) {
            int64_t sz = hr_dec_len((intptr_t)x);
            char *o = hb_reserve(h, sz);
            mh_i64_to_dec((intptr_t)x, o);
            h->s->len += sz;
            continue;
        }
        char sso[MARCH_SSO_MAX + 1];
        const char *d = march_str_data(x, sso);
        int64_t len = march_str_len(x);
        int64_t sz = len;
        int esc = kind == HR_STR && id != MARCH_ESC_NONE;
        /* One pass for a short value in HTML, attribute or whole-URL
           context: reserve the most escaping can produce (6 bytes for one,
           `&quot;`) and write straight in, instead of measuring first. */
        if (esc && len <= 1024
            && (id == MARCH_ESC_HTML || id == MARCH_ESC_ATTR
                || (id == MARCH_ESC_URL_WHOLE && march_url_whole_allowed(d, (size_t)len)))) {
            int attr = id != MARCH_ESC_HTML;
            int64_t most = len * 6;
            char *o = hb_reserve(h, most);
            h->s->len += (int64_t)march_html_escape_write_n(o, (size_t)most, d, (size_t)len, attr);
            if (owned) march_decrc(owned);
            continue;
        }
        /* The same for a URL query or path hole: reserve 3 bytes a byte and
           percent-encode straight in.  A path value that starts with '.'
           might be a dot segment (replaced, not encoded): left to the
           general path below. */
        if (esc && len <= 1024
            && (id == MARCH_ESC_URL_COMPONENT
                || (id == MARCH_ESC_URL_PATH && len > 0 && d[0] != '.'))) {
            char *o = hb_reserve(h, len * 3);
            h->s->len += (int64_t)march_url_component_write(o, d, (size_t)len);
            if (owned) march_decrc(owned);
            continue;
        }
        if (esc) {
            if (id == MARCH_ESC_HTML || id == MARCH_ESC_ATTR)
                sz += (int64_t)march_html_escape_extra(d, (size_t)len, id == MARCH_ESC_ATTR);
            else
                sz = (int64_t)march_ctx_escape(id, d, (size_t)len, NULL);
        }
        char *o = hb_reserve(h, sz);
        if (esc) {
            if (id == MARCH_ESC_HTML || id == MARCH_ESC_ATTR)
                march_html_escape_write_n(o, (size_t)(sz + HR_SLACK), d, (size_t)len, id == MARCH_ESC_ATTR);
            else
                march_ctx_escape(id, d, (size_t)len, o);
        } else {
            hr_copy(o, d, (size_t)len);
        }
        h->s->len += sz;
        if (owned) march_decrc(owned);
    }
}

/* End the buffer: its bytes as one IOList leaf (Empty when nothing was
 * written), and the handle freed.  The leaf is always a heap String, as
 * march_html_render's are: not every C entry point accepts an inline
 * (SSO) string. */
void *march_hb_finish(int64_t hbv) {
    march_hb *h = (march_hb *)(intptr_t)hbv;
    march_string *s = h->s;
    free(h);
    int64_t len = s->len;
    int64_t decayed = hb_hint - hb_hint / 8;
    int64_t want = len + len / 8 > decayed ? len + len / 8 : decayed;
    hb_hint = want < HB_INIT ? HB_INIT : want > HB_HINT_MAX ? HB_HINT_MAX : want;
    if (len == 0) { march_decrc(s); return hr_iolist_cell(0, NULL); }
    s->data[len] = '\0';
    return march_iolist_leaf(s);
}

/* ── Capability checks ─────────────────────────────────────────────────────
 *
 * march_cap_check_raw(kind, target) is the one run-time check point every
 * stdlib capability entry point calls (through Authority.check in
 * stdlib/authority.march). It answers 0 (admitted without looking further)
 * or 1 (Authority.check walks the current layers, runtime/march_authority.c).
 * The interpreter (lib/eval/eval_builtins.ml) and the JS runtime
 * (runtime/march_runtime.mjs) implement the same rule;
 * test/run_cap_conformance.ml pins that every backend agrees. */

/* march_runtime.c: the launch layers (NULL = none) and the flag the first
 * frame push sets. */
extern _Atomic(void *) march_cap_launch;
extern _Atomic int march_cap_frames_ever;
void **march_sched_auth_slot(void);

/* ocap phase 4 (runtime/march_runtime.c): 0 = admitted without looking
 * further (no launch layers, empty slot); 1 = Authority.check walks the
 * layers.  The fast path reads two globals and never touches TLS: with no
 * launch layers and no frame ever pushed, no slot can be non-empty. */
int64_t march_cap_check_raw(void *kind, void *target) {
    (void)kind;
    (void)target;
    if (atomic_load_explicit(&march_cap_launch, memory_order_relaxed) == NULL
        && !atomic_load_explicit(&march_cap_frames_ever, memory_order_relaxed))
        return 0;
    if (atomic_load_explicit(&march_cap_launch, memory_order_acquire) != NULL)
        return 1;
    return *march_sched_auth_slot() != NULL ? 1 : 0;
}

/* Distinct entry points let the audit attribute each native GPU operation
 * to its caller. The wrapper checks the corresponding kind on the slow path. */
int64_t march_gpu_dispatch_check_raw(void) {
    return march_cap_check_raw(NULL, NULL);
}

int64_t march_gpu_readback_check_raw(void) {
    return march_cap_check_raw(NULL, NULL);
}

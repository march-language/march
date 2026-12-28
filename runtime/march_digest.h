/* SHA-1, SHA-256, SHA-512, MD5, HMAC, PBKDF2, Base64, and Bytes to and from
 * arrays and lists.
 *
 * Included once by each runtime: march_runtime.c or march_extras.c (native) and
 * march_runtime_wasm.c.  Not a header to include anywhere else.  What differs
 * between the two (the width of a slot, scratch memory) goes through the MR_
 * macros of march_portable.h; the C library calls used here are the ones
 * march_runtime_wasm.c supplies itself, since a browser module links none. */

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
        int64_t v = MR_ELEM_INT(*(void **)((char *)p + 16));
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

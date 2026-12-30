/* What is built on random bits: random_bytes, random_int and UUIDs.
 *
 * Included once by each runtime, march_extras.c (native) and
 * march_runtime_wasm.c, each after its own platform_random_bytes and
 * random_u64.  Not a header to include anywhere else. */

/* ── march_random_bytes ──────────────────────────────────────────────── */

void *march_random_bytes(int64_t n) {
    if (n <= 0) return bytes_from_raw(NULL, 0);
    uint8_t *buf = malloc((size_t)n);
    platform_random_bytes(buf, (size_t)n);
    void *result = bytes_from_raw(buf, (size_t)n);
    free(buf);
    return result;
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

/* ── UUID v7 ──────────────────────────────────────────────────────────── */
static void uuid_v7_bytes(uint8_t bytes[16], int64_t ts_ms) {
    platform_random_bytes(bytes, 16);
    bytes[0] = (uint8_t)(ts_ms >> 40);
    bytes[1] = (uint8_t)(ts_ms >> 32);
    bytes[2] = (uint8_t)(ts_ms >> 24);
    bytes[3] = (uint8_t)(ts_ms >> 16);
    bytes[4] = (uint8_t)(ts_ms >>  8);
    bytes[5] = (uint8_t)(ts_ms      );
    bytes[6] = (uint8_t)((bytes[6] & 0x0f) | 0x70);  /* version 7 */
    bytes[8] = (uint8_t)((bytes[8] & 0x3f) | 0x80);  /* variant 10xx */
}

/* uuid_v7_at(unix_ms) / uuid_v7(): March builtins, compiled through explicit
 * rows in lib/tir/llvm_builtins.ml.  Until 2026-09-25 these were the
 * unprefixed C functions `uuid_v7_at` / `uuid_v7`, reached only through
 * mangle_extern's identity fallthrough -- so no capability table knew the
 * symbol and a compiled uuid_v7() left no IO.Clock marker in the binary.
 * A negative timestamp is an error, as in the interpreter (eval_builtins.ml). */
void *march_uuid_v7_at(int64_t ts_ms) {
    if (ts_ms < 0) {
        fprintf(stderr, "march: runtime error: uuid_v7_at: negative timestamp %lld\n",
                (long long)ts_ms);
        exit(1);
    }
    uint8_t b[16]; uuid_v7_bytes(b, ts_ms);
    char buf[37];
    snprintf(buf, sizeof(buf),
        "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        b[0],b[1],b[2],b[3], b[4],b[5], b[6],b[7], b[8],b[9],
        b[10],b[11],b[12],b[13],b[14],b[15]);
    return march_string_lit(buf, 36);
}

void *march_uuid_v7(void) {
    return march_uuid_v7_at(march_unix_time_ms());
}

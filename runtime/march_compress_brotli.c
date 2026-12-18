/* march_compress_brotli.c -- the brotli shim for the March native compiler
 * (Compress.Brotli).  Needs libbrotlienc/libbrotlidec.
 *
 * The driver compiles this file only when libbrotlienc/libbrotlidec resolves, and refuses a program
 * that reaches Compress.Brotli when it does not, naming the package
 * (apk add brotli-dev | apt install libbrotli-dev | brew install brotli): the binary's behaviour never depends on the build host
 * (specs/2026-09-23-static-compile-output-design.md, decision D3).  It is an
 * archive member, so a program that never calls it neither links it nor
 * records libbrotlienc/libbrotlidec.
 *
 * MARCH_BROTLI_STUB: the REPL/JIT runtime .so (bin/toolchain.ml), which links every
 * member and has no program to refuse, builds the not-available stubs below
 * when libbrotlienc/libbrotlidec is missing.  The driver never defines it. */

#include "march_compress_common.h"

#ifndef MARCH_BROTLI_STUB
#include <brotli/encode.h>
#include <brotli/decode.h>

void *march_brotli_encode(void *bytes_val, int64_t mode, int64_t quality) {
    size_t in_len;
    uint8_t *in_buf = compress_bytes_to_raw(bytes_val, &in_len);
    if (!in_buf) return compress_make_err("brotli_encode: out of memory");
    if (in_len > MAX_INPUT_SIZE) {
        free(in_buf);
        return compress_make_err("brotli_encode: input too large");
    }

    size_t out_size = BrotliEncoderMaxCompressedSize(in_len);
    if (out_size == 0) out_size = in_len + 64;
    uint8_t *out_buf = malloc(out_size);
    if (!out_buf) { free(in_buf); return compress_make_err("brotli_encode: out of memory"); }

    BrotliEncoderMode bmode;
    switch ((int)mode) {
        case 1:  bmode = BROTLI_MODE_TEXT;  break;
        case 2:  bmode = BROTLI_MODE_FONT;  break;
        default: bmode = BROTLI_MODE_GENERIC; break;
    }

    BROTLI_BOOL ok = BrotliEncoderCompress(
        (int)quality, BROTLI_DEFAULT_WINDOW, bmode,
        in_len, in_buf, &out_size, out_buf);
    free(in_buf);

    if (!ok) {
        free(out_buf);
        return compress_make_err("brotli_encode: compression failed");
    }

    void *result = compress_bytes_from_raw(out_buf, out_size);
    free(out_buf);
    return compress_make_ok(result);
}

/* Decode all of [in] into a malloc'd buffer, growing it as needed.  Returns
 * NULL and sets [*out] (the caller frees it) and [*out_len], or an error
 * message.  Streaming because the one-shot BrotliDecoderDecompress reports a
 * buffer that is too small as plain ERROR, the same as corrupt data.
 * lib/eval/compress_stubs.c has the interpreter's copy. */
static const char *brotli_decode_grow(const uint8_t *in, size_t in_len,
                                      uint8_t **out, size_t *out_len) {
    size_t cap = in_len < 64 ? 1024 : in_len * 8;
    if (cap > MAX_DECOMPRESS_SIZE) cap = MAX_DECOMPRESS_SIZE;
    uint8_t *buf = malloc(cap);
    BrotliDecoderState *st = BrotliDecoderCreateInstance(NULL, NULL, NULL);
    const char *err = NULL;
    size_t avail_in = in_len, len = 0;
    if (!buf || !st) err = "brotli_decode: out of memory";
    while (!err) {
        uint8_t *next_out = buf + len;
        size_t avail_out = cap - len;
        BrotliDecoderResult res = BrotliDecoderDecompressStream(
            st, &avail_in, &in, &avail_out, &next_out, NULL);
        len = cap - avail_out;
        if (res == BROTLI_DECODER_RESULT_SUCCESS) break;
        if (res != BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT) {
            /* Corrupt, or NEEDS_MORE_INPUT: all of it was given, so truncated. */
            err = "brotli_decode: decompression failed";
        } else if (cap >= MAX_DECOMPRESS_SIZE) {
            err = "brotli_decode: output size limit exceeded";
        } else {
            cap = cap * 2 > MAX_DECOMPRESS_SIZE ? MAX_DECOMPRESS_SIZE : cap * 2;
            uint8_t *tmp = realloc(buf, cap);
            if (tmp) buf = tmp;
            else err = "brotli_decode: out of memory";
        }
    }
    if (st) BrotliDecoderDestroyInstance(st);
    if (err) { free(buf); return err; }
    *out = buf;
    *out_len = len;
    return NULL;
}

void *march_brotli_decode(void *bytes_val) {
    size_t in_len;
    uint8_t *in_buf = compress_bytes_to_raw(bytes_val, &in_len);
    if (!in_buf) return compress_make_err("brotli_decode: out of memory");
    if (in_len > MAX_INPUT_SIZE) {
        free(in_buf);
        return compress_make_err("brotli_decode: input too large");
    }

    uint8_t *out_buf = NULL;
    size_t out_len = 0;
    const char *err = brotli_decode_grow(in_buf, in_len, &out_buf, &out_len);
    free(in_buf);
    if (err) return compress_make_err(err);

    void *result = compress_bytes_from_raw(out_buf, out_len);
    free(out_buf);
    return compress_make_ok(result);
}

#else /* MARCH_BROTLI_STUB */

void *march_brotli_encode(void *bytes_val, int64_t mode, int64_t quality) {
    (void)bytes_val; (void)mode; (void)quality;
    return compress_make_err("Compress.Brotli: libbrotli not available — install libbrotli and rebuild");
}

void *march_brotli_decode(void *bytes_val) {
    (void)bytes_val;
    return compress_make_err("Compress.Brotli: libbrotli not available — install libbrotli and rebuild");
}

#endif /* MARCH_BROTLI_STUB */

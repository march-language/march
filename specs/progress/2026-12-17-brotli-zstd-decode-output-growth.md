# Brotli and zstd decoders grow their output buffer

`[P1]` Runtime and interpreter. Done 2026-12-17.

## Symptom

`Compress.Brotli.decode` returned `Err(InvalidInput("brotli_decode: decompression
failed"))` for valid data: 4200 bytes of a repeated phrase, which brotli encodes in 30
bytes. `brotli -dc` decoded the same bytes.

## Cause

The decoder guessed an output size (8x the input, at least 1 KB) and doubled it on
`BROTLI_DECODER_RESULT_NEEDS_MORE_OUTPUT`. It called the one-shot
`BrotliDecoderDecompress`, which never returns that: a buffer that is too small is
`BROTLI_DECODER_RESULT_ERROR`, the same as corrupt data. The loop never ran twice, and the
256 MB cap was reported as corrupt input.

Zstd's decoder had no loop. It sized the buffer from the frame header, and for a frame that
does not record its content size it guessed 4x and stopped there.

Both faults were in `runtime/march_compress_{brotli,zstd}.c` and in the interpreter's copy,
`lib/eval/compress_stubs.c`. Gzip and deflate already stream into a growing buffer.

## Fix

`brotli_decode_grow` and `zstd_decode_grow` use the streaming APIs and double the buffer up
to the cap. Zstd takes that path only when the frame has no recorded size; a frame that has
one is still decoded in one call. Unchanged: bytes after the end of a brotli stream are
ignored.

## Tests

`compress_decoders` in `test/test_codegen.ml` runs one program interpreted and compiled:
4 KB and 1 MB bodies, an empty one, truncated and corrupt input, an unsized zstd frame, and
streams one byte over the cap.

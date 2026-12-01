# JSON parsers reject raw control characters in strings

**Landed:** 2026-12-01

## What was wrong

`Json.parse` and `JsonStream` (and so the derived `from_json_events` decoder)
accepted a byte below `0x20` written raw inside a string or object key.
RFC 8259 section 7 requires it to be escaped, and browsers' `JSON.parse`
refuses it.  The leniency hid broken encoders: a `bastion` test that read
hand-built JSON back with `Json.parse` passed against output a browser would
reject.  The encoder side was fixed earlier
(`2026-11-11-json-control-bytes-raw.md`).

## The earlier decision

The streaming design (`specs/2026-07-30-json-streaming-design.md`) passed
control bytes through on purpose, to give the same verdicts as `Json.parse`,
and deferred strictness.  Both parsers change together here, so they still
agree.

## Fix

- `Json.scan_string` returns an error for a byte below `0x20`.
- `JsonStream.str_run` scans each plain run for one (`control_at`) and reports
  `EMalformed` at its offset, unless the token passes `max_token_bytes` first,
  so the verdict does not depend on how the input is chunked.

Whitespace between tokens (tab, newline, carriage return) is unchanged.
Invalid UTF-8 inside strings is still passed through.

`control_at` is a byte-by-byte pass over each string run that the streaming
tokenizer did not make before.  It allocates nothing, but long strings cost
more: on `bench/json_stream_strings.march` scaled to 40 MB (`--opt 2`, macOS
arm64, three runs each) streaming took 56-71 ms before and 102-119 ms after.
`Json.parse` (64-110 ms on the same input) is unchanged, as it already scanned
byte by byte.

Tests: `test/stdlib/test_json.march` and `test/stdlib/test_json_stream.march`.

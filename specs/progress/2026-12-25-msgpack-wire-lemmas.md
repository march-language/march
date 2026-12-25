# Verified laws for the Msgpack wire codec (2026-12-25)

## Why

Every cluster message goes through `Msgpack`. Its only lemma was `reject_trailing_bytes`
(symbolic); the byte arithmetic had none. A wrong shift, weight, width boundary or sign test
corrupts messages in a way a few example tests can miss.

## What

39 lemmas in `stdlib/msgpack.march`, all private, all proved by the refinement checker
(207 obligations in the file, none skipped). 20 mutation tests in
`test/test_refine_stdlib_list.ml` (group `reflect-stdlib-list`) each replace one source line
with a plausible slip and require the named lemma to stop proving.

### Integers

- `int_round_trip`: for every March Int `n` and every following input `rest`, reading
  `encode_int(n)` followed by `rest` gives `n` and leaves exactly `rest`. Covers fixint and
  the 8, 16, 32 and 64 bit forms, both signs.
- `int8_round_trip`, `uint16_round_trip`, `int16_round_trip`, `uint32_round_trip`,
  `int32_round_trip`, `uint64_round_trip`, `int64_round_trip`: the same for each fixed width
  over the whole range of that width (wider than the range `encode_int` uses it for).
- `uint32_split_join`, `int32_split_join`, `int64_split_join`, `low_word_split_join`,
  `from_int64_halves`: splitting into big-endian bytes and joining gives the same integer.
- `encode_int_is_bytes`: every byte written is in `[0, 255]`.
- `encode_int_is_smallest`: the encoding is 1, 2, 3, 5 or 9 bytes, the fewest its range allows.
- `decoded_int64_fits`: the top-byte checks keep a decoded uint64 in `[0, 2^62 - 1]` and a
  decoded int64 in `[-2^62, 2^62 - 1]`, or give an error. No decoded integer wraps.
- `int_value_consumes`: a successful integer read consumes exactly 0, 1, 2, 4 or 8 bytes
  after the format byte.
- `read_int_matches_decode`: the `Bytes` reader `read_int` and the list decoder give the same
  integer for the same bytes (uint8/16/32 and int8/16/32).

### Length headers

- `str_header_round_trip`, `bin_header_round_trip`, `array_header_round_trip`,
  `map_header_round_trip`: for a length in `[0, 2^32)`, the header starts with a format byte
  of its own kind and the decoder reads the same length back, leaving the input after it.
- `str_header_is_smallest` and the same for bin, array, map: the header is bytes only and is
  the shortest form that holds the length.
- `size16_round_trip`, `size32_round_trip`, `read_size_consumes`: the 2- and 4-byte length
  forms, and exact consumption of a header.
- `tags_are_disjoint`: no format byte starts two kinds of value, so the order `decode_one`
  tests them in does not matter.

### Byte runs

- `take_bytes_exact`: taking `len(xs)` bytes from `xs ++ rest` gives `xs` and leaves `rest`.
- `take_bytes_consumes`: a successful `take_bytes(bs, n, _)` consumes exactly `n` bytes.
- `bin_body_round_trip`: reading the body of an encoded Bin gives the bytes written and
  leaves the input after them.
- `bytes_of_is_bytes`: a Bin payload is written as bytes only, one per element.
- Helpers: `list_len_shift`, `list_len_not_negative`, `append_nil`, `rev_rev`,
  `int64_bytes_then`.

## Refactor of the implementation

The checker could not read `decode_one` (it is mutually recursive with `decode_n_vals`), so
the arithmetic moved into top-level helpers that `decode_one` and `read_int` now call:

- `be16`, `be32`, `from_int8`: the byte joins that were written inline in `decode_one`.
- `is_int_tag`, `is_str_tag`, `is_bin_tag`, `is_array_tag`, `is_map_tag`: format byte kinds.
- `int_value(b, rest)`: reads an integer after its format byte. `decode_int` wraps the result
  in `Int(n)`.
- `read_size(b, rest)`: reads the length of a str, bin, array or map header.
- `int_body_width`, `int_of_body`: the width and sign rule of `read_int`.
- The fix-form headers are written as `160 + len`, `144 + len`, `128 + len`, not
  `int_or(base, len)`. They are equal for every length the fix form is used for; the checker
  knows `int_or` exactly only with a mask constant. They differ for a negative length, which
  `encode` never produces: `Msgpack.array_header_bytes(-1)` gave the byte 255 and now gives 143.
  Both are meaningless.

Checked equal before and after, interpreted and compiled with `--opt 2`: a program that prints
the encoding of 29 integers at every width boundary, every prefix of each encoding decoded,
str/bin/array/map at lengths 0 to 70000, all 259 first bytes from -2 to 256 against eight
tails (every error message), nested values, and the `Bytes` readers. 75,847 bytes of output,
identical in all four runs.

Cost: list decoding is slower. `int_value` and `read_size` return a `Result` that `decode_one`
takes apart again, where the old code built the final value directly. A compiled (`--opt 2`)
loop that decodes a 35 KB message of mixed values 3000 times took a median of 6.6 s before and
7.8 s after (four runs each, 6.2 to 8.1 s and 7.2 to 8.9 s). The `Bytes` readers, which the
cluster's large frames use, do not go through these helpers, apart from `read_int`'s two
small ones.

`test/test_unit_stability.ml`: the provenance dev pins rose by one (90 and 85). The program's
unit gained the drop glue of `Result((Int, List(Int)), String)`, the result type of the two new
helpers.

## What is not proved

See `specs/todos/2026-12-25-msgpack-laws-still-blocked.md`.

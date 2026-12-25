# Verified laws for the Msgpack wire codec (2026-12-25)

## Why

Every cluster message goes through `Msgpack`. Its only lemma was `reject_trailing_bytes`
(symbolic); the byte arithmetic had none. A wrong shift, weight, width boundary or sign test
corrupts messages in a way a few example tests can miss.

## What

41 lemmas in `stdlib/msgpack.march`, all private, all proved by the refinement checker
(223 obligations in the file, none skipped). 21 mutation tests in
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
- `int_width_matches_encoder`: the first byte of an encoded integer is an integer format
  byte, and the number of body bytes the decoder expects after it (`int_body_width`) is the
  number the encoder wrote.

### Length headers

- `str_header_round_trip`, `bin_header_round_trip`, `array_header_round_trip`,
  `map_header_round_trip`: for a length in `[0, 2^32)`, the header starts with a format byte
  of its own kind and the decoder reads the same length back, leaving the input after it.
- `str_header_is_smallest` and the same for bin, array, map: the header is bytes only and is
  the shortest form that holds the length.
- `str_header_width` and the same for bin, array, map: the number of length bytes the decoder
  expects after the format byte (`size_width`) is the number the encoder wrote.
- `size16_round_trip`, `size32_round_trip`: the 2- and 4-byte length forms.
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

The checker cannot read `decode_one` (it is recursive through `decode_n_vals`), so the
decisions and the arithmetic moved into top-level helpers that return plain values.
`decode_one` keeps taking the bytes off the list itself and calls:

- `is_int_tag`, `is_str_tag`, `is_bin_tag`, `is_array_tag`, `is_map_tag`: format byte kinds.
- `int_body_width`, `fixint_value`, `int_of_body`, `int64_fits`, `from_int64`, `be16`, `be32`:
  how many bytes an integer has, and its value. `read_int` uses the same `int_body_width` and
  `int_of_body`, so the `Bytes` reader and the list decoder share one sign rule.
- `size_width`, `fix_size`: how many length bytes a header has, and the fix-form length.
  `decode_sized` then decodes the body by kind.
- `int_end_error`, `int64_range_error`, `size_end_error`: the error texts, by format byte.

The round-trip laws are stated on two ghost functions, `int_value_mp` and `read_size_mp`.
Every ghost function in the module ends in `_mp`: a ghost function is refused when any
declaration in the whole program has the same short name, so a plain name such as `count`
stopped every user program that defines its own `count` from compiling. Each is a
model of one branch of `decode_one`: the same text, less the `Int(...)` wrapper and the body
decoding. Every function a model calls is one `decode_one` calls. What the models add and the
checker does not compare with `decode_one` is the five `match` expressions that take 1, 2, 4
or 8 bytes off the list. The width laws (`int_width_matches_encoder`, `*_header_width`) and
the split/join laws are about run code only.

A first version had `decode_one` call `int_value` and `read_size` as real functions returning
`Result((Int, List(Int)), String)`. That made compiled list decoding 10 to 18% slower: the
compiler frees the helper's `Ok` cell and tuple and allocates new ones (no reuse on the `Ok`
path), two extra allocations for each integer and header. Every cluster message goes through
`Msgpack.decode`, so it was replaced with the shape above, which allocates nothing extra.

The fix-form headers are written as `160 + len`, `144 + len`, `128 + len`, not
`int_or(base, len)`. They are equal for every length the fix form is used for; the checker
knows `int_or` exactly only with a mask constant. They differ for a negative length, which
`encode` never produces: `Msgpack.array_header_bytes(-1)` gave the byte 255 and now gives 143.
Both are meaningless.

Checked equal before and after, interpreted and compiled with `--opt 2`: a program that prints
the encoding of 29 integers at every width boundary, every prefix of each encoding decoded,
str/bin/array/map at lengths 0 to 70000, all 259 first bytes from -2 to 256 against eight
tails (every error message), nested values, and the `Bytes` readers. 75,847 bytes of output,
identical in all four runs.

Speed, compiled with `--opt 2`: a loop that decodes a 35 KB message of mixed values 3000
times, runs interleaved with the build before this work. Four rounds (11, 11, 21 and 15 runs
of each; the last two pinned to one core) gave medians of 5.64 / 5.72 s, 6.10 / 6.30 s,
5.88 / 6.08 s and 5.06 / 5.20 s: 1.4% to 3.4% slower, on a machine whose runs spread by 15%.
The first version measured 5.72 s where this one measures 5.20 s.

`test/test_unit_stability.ml`: the provenance dev pins rose by one (90 and 85).
`Msgpack.str_bytes$own0` is emitted in the program's unit and inlines the str header writer;
the checked `+` there names a source-position string constant that renumbers with the edit.

## What is not proved

See `specs/todos/2026-12-25-msgpack-laws-still-blocked.md`.

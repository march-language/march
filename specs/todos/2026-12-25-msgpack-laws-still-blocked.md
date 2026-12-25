# Msgpack: laws the checker cannot state yet

Logged 2026-12-25, after `specs/progress/2026-12-25-msgpack-wire-lemmas.md`.

1. **`decode(encode(v)) == v` over the value tree.** `decode_one` and `decode_n_vals` /
   `decode_n_pairs` call each other and `decode_one` passes the same list on
   (`unproved:no-int-parameter`): the cycle needs a lexicographic metric (input length, then
   which function). The round-trip laws are stated on `int_value_mp` and `read_size_mp`, ghost
   models of two branches of `decode_one` built from the helpers it calls, and on
   `take_bytes`. With `decode_one` reflected the models can go. Also blocked by item 2 of
   `2026-12-25-refine-constructor-named-as-builtin-type.md`.
2. **"`decode_one` never returns more input than it was given, and returns less."** Needs the
   same cycle. `take_bytes_consumes` is proved; that the integer and header branches take
   exactly `int_body_width` and `size_width` bytes is only true by reading the code.
3. **Str values.** `str_to_bytes` and `bytes_to_str` call `string_byte_at`,
   `string_byte_length`, `string_from_chars` and `char_from_int`; string contents are not in
   the logic. The str header and the body read (`take_bytes_exact`) are proved; that the bytes
   are the string's is not.
4. **The `Bytes` writers and readers** (`int_bytes`, `str_bytes`, `bin_header_bytes`,
   `array_header_bytes`, `read_int`, `read_str`, `read_bin`, `read_array_header`).
   `bytes_of_list` calls `byte_to_char`; `be_at` and `read_len` call `string_byte_at`. The
   list each writer converts is covered (`encode_int`, the header writers), and `read_int`
   shares `int_body_width` and `int_of_body` with the list decoder. That `be_at` joins bytes
   as `be16` / `be32` do, and that `read_len` picks the width `size_width` does, is not.
5. **`value_eq` is an equivalence.** `list_int_eq`, `list_val_eq`, `list_pair_eq` and
   `value_eq` match on a tuple of both arguments; the termination check does not see the
   structural descent (`unproved:no-int-parameter`).
6. **A length of 2^32 or more.** The header writers take the low 32 bits without a check, so
   the header laws have the precondition `0 <= len < 2^32`. A list that long does not fit in
   memory; nothing states it.

# Gen: byte, Unicode and special-float generators

From a downstream report ("Check/Gen has no ... Unicode, byte or NaN/infinity
generators"). Added to stdlib/gen.march:

- `Gen.byte()`: `Int` in [0, 255], shrinks toward 0.
- `Gen.bytes()`: a `Bytes` of `byte`s, length in [0, size]; built with the
  `bytes_from_list` builtin so no refinement on `Bytes.from_list` is involved.
- `Gen.unicode_char()`: a scalar value, drawn from weighted buckets (printable
  ASCII, any ASCII, 2-, 3- and 4-byte UTF-8, and an edge-case list). The value
  is generated and shrunk as an index into the code points with the surrogates
  cut out (`cp_to_index` / `index_to_cp`), so no shrink candidate is ever a
  surrogate. Shrinks toward 'a'.
- `Gen.unicode_string()`: a string of `unicode_char`s via `String.from_codepoint`.
- `Gen.float_special()`: one of NaN, +/-infinity, 0.0, -0.0, the smallest
  subnormal, the smallest normal, +/-max finite, epsilon about a third of the
  time (each shrinks to 0.0); otherwise `Gen.float(-1.0e6, 1.0e6)`.

Tests: six cases in test/stdlib/test_gen.march, run interpreted and compiled.
Turning `index_to_cp` into the identity makes the two Unicode tests fail;
removing the special values' shrink makes the float test fail. The new doc
examples run in scripts/check-stdlib-doctests.py (gen is `doc: try`).
docs/property-testing.md lists the new generators.

Stateful (model-based) testing is still open: specs/todos/2026-12-13-gen-stateful-testing.md.

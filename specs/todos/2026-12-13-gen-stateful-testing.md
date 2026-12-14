`[P3]` `Gen`/`Check` have no stateful (model-based) testing.

From a downstream report ("Check/Gen has no stateful testing, Unicode, byte
or NaN/infinity generators"). The byte, Unicode and special-float generators
landed 2026-12-13 (specs/progress/2026-12-13-gen-unicode-bytes-special-floats.md).

Left, and needs a design: generate a command sequence against a pure model,
run it against the real system checking a postcondition after each step,
and shrink the sequence (drop commands, shrink their arguments) on failure,
keeping only sequences whose preconditions still hold.

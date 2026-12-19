# `[P3]` Interpreter and compiled differ on `trim` of form feed and on escaped control bytes (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

Two small interpreter-vs-compiled differences:

1. `String.trim("\x0c a \x0c")` has byte size 1 interpreted and 3 compiled. The doc lists
   space, tab, newline and CR only. `lib/eval/eval_builtins.ml` uses OCaml `String.trim`,
   which also strips form feed.
2. `to_string(Some("a\0\x08\x1b\x7fb"))` prints `Some("a\x00\x08\x1b\x7fb")` interpreted
   and `Some("a\000\b\027\127b")` compiled: `runtime/march_extras.c` still emits OCaml
   `String.escaped` decimal escapes where the interpreter uses hex. Already filed the day
   before, with the JS side, as `2026-12-16-nested-string-control-byte-escape-differs.md`:
   close both together.

Related, lower still: `String.pad_left` / `pad_right` with a fill that is not one byte
(a precondition violation) panics interpreted and pads with the first byte compiled.

## Resolution (2026-12-19)

1. `string_trim` in the interpreter strips space, tab, LF and CR only, like
   `string_trim_start`/`_end` and the native and wasm trims. The JS runtime's
   three trims used `String.prototype.trim`, which also strips form feed,
   vertical tab and Unicode spaces such as U+00A0; they now loop over the same
   four characters.
2. Nested-string escapes: closed with
   `2026-12-16-nested-string-control-byte-escape-differs.md`. Native
   `cb_put_escaped` (`runtime/march_extras.c`) and JS `march_show_str` write
   `\xNN` like the interpreter's `Test_report.quote`, and drop `\b`.

`String.pad_left` / `pad_right` with a fill that is not one byte breaks a
documented precondition, so it is not a bug; dropped from this item.

Pinned by `test/native/string_builtin_parity.march` (compiled, interpreted,
`--target js`).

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

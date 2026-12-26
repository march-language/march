# selfhost: the token filter in March

Done 2026-12-25.

`selfhost/filter.march` (`MarchFilter`) is a port of `make` in
`lib/parser/token_filter.ml`: the soft keywords, the newline handling inside
`match` / `with ... else` / `choose by` bodies, and the parenthesis guard
(`f(1)(2)` is an error, a `(` that opens a line becomes `LPAREN_STMT`).
`MarchToken` gained the eleven tokens only the filter makes.

The OCaml filter's mutable variables are one record, `FilterState`;
`MarchFilter.next(st)` gives one token and the next state. 515 lines of
March against 398 of OCaml, comments left out.

Held equal by `selfhost/test/test_selfhost.ml`, group `filter`: the token
stream after the filter, with each token's position as menhir reads it and
the curried-call error, compared on the lexer's inputs (keywords, hard
cases, the corpus, 3000 damaged copies) and on about 100 inputs written for
the filter. Twelve deliberate breaks of the March filter each turned the
test red; one needed a new input first (a `|` arm separator on its own line
followed by a newline before `->`).

Not ported: `make_with_state` (open-construct tracking for parse-error
messages). It goes with the parser's error reporting.

Two bugs of the OCaml filter were found. The port first kept them, so the
two stayed equal; both are now fixed in both filters:

- `specs/progress/2026-12-25-token-filter-requeue-reorders-tokens.md`: a valid
  program is rejected.
- `specs/progress/2026-12-25-token-filter-lookahead-corrupts-positions.md`: a
  wrong span.

# selfhost: the parser's diagnostics in March

Logged 2026-12-25. Done 2026-12-25.

`selfhost/parse.march` (`MarchParse.module_`) gives, for a rejected program,
the one diagnostic `March_parser.Parse.module_` gives: the same code,
message, span, notes and machine fix. Nothing in the compiler runs it.

## How

The tree comes from `selfhost/parser.march`, a recursive-descent parser. It
cannot say where menhir's LR(1) automaton stops or which `error` production
it reduces there. So the automaton itself runs in March:

- `selfhost/gen/gen_tables.ml` reads the automaton from menhir's `.cmly`
  file and writes it as `selfhost/parser_tables.march` (2299 states, 680
  productions, as base-64 strings). `dune build @selfhost/gen/tables
  --auto-promote` regenerates it; `@selfhost/runtest` fails while it is
  stale.
- `recognize` in `parse.march` drives the tables over the filtered tokens,
  with no semantic actions, only for a program the recursive-descent parser
  did not turn into a tree. It follows menhir's "simplified" error strategy:
  a token with no action becomes `error`, the parser reduces while it can,
  shifts `error` if it can, and otherwise stops.
- Each check a grammar ACTION makes is in `parser.march` and returns the
  OCaml message, hint and position together with its rule and the tokens the
  rule covers. The automaton looks for the reduction of that rule over those
  tokens: if it gets there, the check's message wins; if it stops first, its
  own outcome does.
- The messages of the 39 `error` productions are in `error_rule`, keyed by
  the production's text, which the generated tables carry.
- `Token_filter.make_with_state` is a fold over the tokens the parser had
  asked for (`open_state`).
- `Parse.run`'s refinements are ported function for function:
  `syntax_patterns`, `scan_open`, `refine_structural`,
  `unterminated_string`, `annotation_fix`, the `;` fix.

Two facts about the generated parser that the port depends on, both found
by the test:

- It asks the lexer for the next token as soon as it has shifted one, before
  any reduction, even a default reduction. So an action that raises runs
  with the following token already read: the open constructs include that
  token, and a lexer error in it is reported in place of the action's
  message. Nothing is read after `EOF`.
- The caret under "I got stuck here:" is as wide as the lexer's last match,
  not as the token: one byte for a one-line string (its closing quote),
  three for a triple-quoted one, one for a line break.

## Held equal

`selfhost/test/test_selfhost.ml`, group `errors`: both sides print the
diagnostic as lines and the test compares the text.

| Input | Rejected | Result |
|---|---|---|
| the corpus (2284 files) | 61 | all equal |
| 3000 damaged copies | 1625 | all equal |
| 123 hand-written rejected programs | 123 | all equal |
| the keyword, hard, filter and parser cases (304) | 243 | all equal |
| by hand: every `.march` file in the repository (3096) | | all equal |
| by hand: 30000 damaged copies | 16707 | all equal |

Deliberate breaks of the March side: 21 tried, 19 turned the group red (two
only after a new input was added). The two that stay green are described in
`selfhost/README.md`; neither changes a diagnostic on any input tried.

## Found on the way

- The OCaml lexer's interpolation depth leaked from one parse into the next
  (`specs/progress/2026-12-25-lexer-interpolation-state-leaks-between-parses.md`).
  Fixed.
- `selfhost/ast_json.march` overflows the stack on a list literal of about
  60 elements (`specs/todos/2026-12-25-selfhost-ast-json-deep-list-overflow.md`).
  Open; the generated tables avoid such a list.

## Not done

- The REPL entry points
  (`specs/todos/2026-12-25-selfhost-repl-entry-points.md`).
- Drawing a diagnostic (source line, carets, the fix as a diff): that is
  `lib/errors`, not the parser.

# A token lexed after the filter restored an older position got a wrong span

Logged 2026-12-25, fixed 2026-12-26. Found while porting the filter to March.

`on loop(x)` gave these tokens after `Token_filter.make`:

```
1:0-1:2 LOWER_IDENT "on"
1:3-1:7 LOWER_IDENT "loop"
1:2-1:8 LPAREN            <- should be 1:7-1:8
```

**Cause.** The filter reads one token ahead to decide about a soft keyword,
then writes the older token's positions back into the lexbuf. If the token
read ahead is a soft keyword too, the next step reads a fresh token while the
lexbuf still holds the older position. ocamllex computes a token's start from
`lex_curr_p`, so the fresh token started where the older one ended, and
across a line break it got the wrong line. It moved spans only, never which
tokens the parser gets.

**Fix.** `make` in `lib/parser/token_filter.ml` wraps the lexer: it remembers
where the lexer stopped and puts that position back before each real read.
Every lookahead goes through the wrapper, so the ones that restore a position
needed no change. In `selfhost/filter.march` the lexer keeps its own
position, so the fix there was to delete `place` and `place_error`, the code
that copied the bug.

An `NL` that separates two arms still carries the position of a later token,
in both filters. That is a different thing, and no span is taken from it that
is known to be wrong.

## Checks

- `test/test_compiler.ml`, "soft keywords in a row keep positions".
- `selfhost/test/test_selfhost.ml`, "every token is where the lexer put it":
  apart from newlines, the filtered stream has the lexer's positions one for
  one, on the corpus and the filter cases. Comparing the two filters could
  not show this, because both had the bug.
- Six new filter cases, with line breaks, a two-line string and lexer errors.
- With the fix taken out of the OCaml filter, all of these go red.

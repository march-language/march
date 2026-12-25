# A token lexed after the filter restored an older position gets a wrong span

Logged 2026-12-25. Found while porting the filter to March
(`selfhost/filter.march`), which reproduces it (`place`) so the two stay equal.

`on loop(x)` gives these tokens after `Token_filter.make`:

```
1:0-1:2 LOWER_IDENT "on"
1:3-1:7 LOWER_IDENT "loop"
1:2-1:8 LPAREN            <- should be 1:7-1:8
```

Cause: the soft-keyword layer reads one token ahead to decide about `on`,
then calls `restore ()`, which writes `on`'s positions back into
`lexbuf.lex_start_p` and `lex_curr_p`. The token it read ahead (`loop`) is
itself a soft keyword, so the next `step` reads one more token (`(`) straight
from ocamllex while the lexbuf still says "the last token ended at 1:2".
ocamllex computes a new token's `lex_start_p` from the old `lex_curr_p`, so
the `(` starts where `on` ended. Across a line break the same thing gives a
token the wrong line or measures its column from the wrong line start.

It needs two soft-keyword candidates in a row (`on loop`, `test describe`,
`not not`, `role by`), or the NL layer's `peek_keeping_pos` followed by a
fresh read. It moves spans only, never which tokens the parser gets, so it
shows up as a caret in the wrong place in a diagnostic.

Fix: after `restore ()`, keep the read-ahead token's real `lex_curr_p`
somewhere and put it back in the lexbuf before the next call into ocamllex
(the same for `peek_keeping_pos`). Then delete `place` and `place_error` in
`selfhost/filter.march`; the selfhost test will say whether the two agree.

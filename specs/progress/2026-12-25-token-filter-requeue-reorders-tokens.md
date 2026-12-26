# The token filter reordered tokens when it peeked while its queue was not empty

Logged 2026-12-25. Found while porting the filter to March
(`selfhost/filter.march`).

This valid program was rejected:

```march
mod Reorder do
  fn foo(n : Int) : Int do n end
  fn f(x : Int, y : Int) : Int do
    match x do
      0 ->
        let baz = 1
        foo(match y do
          1 -> 1
          _ -> 2
        end)
      _ -> 2
    end
  end
end
```

```
A function's return type comes after a colon, `: Int`, not an arrow `-> Int`
8 |           1 -> 1
```

The parser does not see `foo ( match y do`. It sees `foo ( match do NL y ...`.

Cause, in `lib/parser/token_filter.ml`:

1. The line `foo(match y do` starts inside an arm's body, so the newline
   before it runs `lookahead_is_new_arm`. That scan reads `foo ( match y do`
   up to the `do` and puts all of them in `buffer`.
2. Later `dispatch` takes `match` from the buffer and calls
   `peek_keeping_pos`, which takes the next token (`y`) from the FRONT of the
   buffer and `push_buf`s it to the BACK. `do` is now ahead of `y`.

`buffer` is a FIFO queue and `push_buf` always adds at the end. Pushing a
peeked token back is only right when the buffer was empty. Every
`push_buf` site has the problem (`peek_keeping_pos` after `MATCH` and
`CHOOSE`, and the "body continuation" branches of the NL handler), whenever
an arm lookahead has left tokens queued behind the one being put back.

## Fixed 2026-12-25

`buffer` in `lib/parser/token_filter.ml` is now a list with the next token
first, and `push_buf` puts a token back at its front. `lookahead_is_new_arm`
had the second half of the same mistake: it read the lexer directly, so with
tokens already buffered it scanned PAST them and then queued what it read
behind them. It now reads through `raw` (buffered tokens first) and puts the
scanned tokens back in front of what is left.

`selfhost/filter.march` got the same change (`push_back`, `scan_ahead`), and
the selfhost test holds the two equal again.

How the change was checked:

- The filtered token stream of every `.march` file in the repository (3091)
  and of the selfhost test's 3000 damaged copies was recorded before and
  after. The only input whose tokens changed is the hand-written case that
  reproduces this bug. So no program that parsed before parses differently.
- `test/test_compiler.ml`, `token_filter_pattern_start`, "match in a call on
  a later arm-body line": parses and evaluates the program above and a
  second shape. Red with the fix stashed, green with it.

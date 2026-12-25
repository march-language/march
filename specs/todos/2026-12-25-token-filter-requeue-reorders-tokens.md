# The token filter reorders tokens when it peeks while its queue is not empty

Logged 2026-12-25. Found while porting the filter to March
(`selfhost/filter.march`), which keeps the behaviour so the two stay equal.

This valid program is rejected:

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

Fix: put a peeked token back at the front (a deque, or a separate one-slot
"unread" cell read before the queue). Then make the same change in
`selfhost/filter.march` (`push_back`), or the selfhost test goes red.
The test has inputs that reach this (`filter cases`, the ones with a `match`
inside a call inside an arm).

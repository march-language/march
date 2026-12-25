# `[P2]` `march fmt` rewrites a list pattern `["a", x]` as `Cons("a", Cons(x, Nil))`

Found while moving forgepm to March main (f32cc846). The formatter prints a
list-literal pattern in its desugared form, so formatting a router rewrites
every arm:

```march
mod Repro do
  fn route(segs) do
    match segs do
    ["packages"] -> 1
    ["packages", _] -> 2
    [] -> 3
    _ -> 0
    end
  end
end
```

`march fmt` turns the three arms into `Cons("packages", Nil) -> 1`,
`Cons("packages", Cons(_, Nil)) -> 2` and `Nil -> 3`. The program means the
same, but the output is much harder to read, and forgepm's rule is to format
every changed file, so one edit to `lib/forgepm/web/web_router.march` rewrote
about 20 unrelated arms. Those files were left unformatted there.

Likely cause: the parser builds a list pattern directly as nested
`Cons`/`Nil` constructor patterns, so the printer cannot tell the two
spellings apart. The fix is either a list-pattern node in the AST (or a flag
on the constructor pattern) that the formatter prints back as `[...]`.
List-literal expressions keep their brackets, so only patterns are affected.

Done when the repro above is a fixed point of `march fmt`, with a formatter
test for `[]`, `[x]`, `[x, y]` and a nested list pattern, and a pattern the
user wrote as `Cons(...)` still prints as `Cons(...)`.

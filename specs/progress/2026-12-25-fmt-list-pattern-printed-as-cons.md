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

## Fixed (2026-12-25)

Cause, confirmed: `simple_pattern` in `lib/parser/parser.mly` builds
`[a, b]` as `PatCon(Cons, [a; PatCon(Cons, [b; PatCon(Nil, [])])])`. There is
no list-pattern node in `lib/ast/ast.ml`, and `fmt_pat` in
`lib/format/format.ml` printed every `PatCon` as `Name(args)`. (Expressions
were never affected because `fmt_expr` rebuilds a list literal from any
`Cons`/`Nil` chain.)

Fix, in the formatter only: the parser gives every `Cons`/`Nil` name of a
bracket pattern the span of the whole `[...]`, so such a name starts at a `[`
in the source, and a name the user wrote starts at its own first letter.
`list_pat_elems` (`lib/format/format.ml`) reads that character from the
source text the formatter already holds, and requires the whole chain to
share the one span. `fmt_pat` prints `[...]` for it, and `fmt_let_pat` no
longer wraps it in parentheses (`let [a, _] = v`). A hand-written
`Cons(...)`/`Nil` prints as before, and so does each part of a mixed pattern
such as `Cons(x, [])`.

No AST node or flag was added and the parser is unchanged, so no other
consumer of patterns (typecheck, exhaustiveness, desugar, eval, lowering, the
LSP, the error corpus) sees any difference. Without source text
(`format_module m` with no `~src`) patterns print in constructor form, as
before.

Tests: group "list patterns" in `test/test_fmt.ml` (`[]`, `[x]`, `[x, y]`,
nested, inside a tuple, inside constructor/as/or patterns, the router repro,
hand-written `Cons`, mixed spellings, `[ ]` and multi-line brackets, function
heads and `let`). Ten of the eleven fail without the fix; the hand-written
`Cons` case passes both ways and guards against over-correcting.

Note on "fixed point": the arms of the repro now survive unchanged. The
formatter still puts a blank line after `mod ... do` and before the module's
`end`; that is its existing layout rule, not part of this bug.

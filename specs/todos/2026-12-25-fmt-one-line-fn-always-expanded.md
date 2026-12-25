# `[P3]` `march fmt` expands every one-line function to at least three lines

Found with the list-pattern bug (`specs/progress/2026-12-25-fmt-list-pattern-printed-as-cons.md`).
Not a regression: `emit_fn` in `lib/format/format.ml` has no inline form. It
always prints `fn ... do`, the body on its own lines, and `end`, and a `match`
always gets one line per arm (the header comment's rule "Match arms each on
their own line"). So a table of aligned one-liners

```march
fn port() : Int do match env() do "prod" -> 80 | "test" -> 81 | _ -> 82 end end
fn host() : Int do match env() do "prod" -> 1  | "test" -> 2  | _ -> 3  end end
```

becomes seven lines per function, with a blank line between them:

```march
fn port() : Int do
  match env() do
  "prod" -> 80
  "test" -> 81
  _ -> 82
  end
end
```

Even `fn env() : String do "prod" end` becomes three lines. The stdlib has
about 600 one-line functions (`grep -E '^\s*p?fn .* do .* end\s*$' stdlib/*.march`),
so the formatter's style and the house style disagree, and a project that
formats on save cannot keep such tables.

This is a style decision, not a bug with one right answer. Options:

1. Keep it (gofmt-style: one shape per construct) and say so in the
   formatter's header comment and the tooling docs.
2. Keep a function on one line when the user wrote it on one line and it fits
   in 80 columns (the formatter already keeps other source choices, such as
   blank lines between statements). The same question then applies to
   `match ... | ... end` written on one line.

Done when one option is chosen and documented, and, for option 2, there are
formatter tests for a one-line function, a one-line `match` body, and a
one-liner that is too long and must still be broken.

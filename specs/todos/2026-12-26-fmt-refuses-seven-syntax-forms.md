# `[P3]` `march fmt` refuses a file that uses any of seven syntax forms

Logged 2026-12-26. Found by the formatter comparison in
`selfhost/test/test_selfhost.ml` (group `format`, "parser cases"): of the
111 hand-written parser cases, the OCaml formatter refuses 7. The round-trip
check catches each one, so nothing is destroyed: `march fmt` and
`forge format` report "not formatted: ... This is a formatter bug" and leave
the file as it was. But such a file can never be formatted.

The March port (`selfhost/format.march`) refuses the same seven, on purpose:
it is held equal to `lib/format/format.ml`. Fix both together.

| Source | What the check says |
|---|---|
| a list comprehension: `[x * 2 for x in xs]`, `[a for (a, _) in xs, a > 0]` | parses to a different program |
| `spawn(Worker, 1, p)` (a spawn with arguments) | parses to a different program |
| atom variants and an empty record in a type: `type A = B \| :d \| :e(Int)`, `type E = {}`, `tag T` | does not parse |
| `use A.B.*`, `use A.{f, g}`, `use A.{}` | does not parse |
| an attribute with an expression payload: `@[local_delivery(Ok(1))]`, `@[stdlib_internal("use X")]` | parses to a different program |
| bounded type parameters: `fn f[a : Eq, b : Ord](x : a) : a` | parses to a different program |
| `type T a b` in a `sig` | does not parse |

One case may hold more than one of the forms on a row; I did not split
them. The inputs are `parser_cases` in the test (indexes 12, 15, 48, 55, 71,
75 and 103).

No file under `stdlib/`, `examples/`, `bench/`, `forge/march/`, `selfhost/`
or the other corpus directories is refused (2293 files, 2232 formatted, the
rest do not parse on purpose).

# The formatter refused a file that used any of seven syntax forms

Logged 2026-12-26, fixed 2026-12-26. Found by the formatter comparison in
`selfhost/test/test_selfhost.ml`: of the 111 hand-written parser cases, the
formatter refused 7. Each time it had printed text that did not parse, or
that parsed to another program. The round-trip check caught it, so no file
was damaged: `march fmt` and `forge format` said "not formatted: ... This is
a formatter bug" and left the file alone. But such a file could never be
formatted.

Both formatters are fixed the same way: `lib/format/format.ml` and its port
`selfhost/format.march`.

| Source | What was printed | Now |
|---|---|---|
| `[x * 2 for x in xs]`, `[a for (a, _) in xs, a > 0]` | `List.map(xs, fn x -> x * 2)`, a different tree | the comprehension |
| `spawn(Worker, 1, p)`, `spawn(worker, 1)` | `spawn(Worker(1, p))`, `spawn(worker(1))` | the comma form |
| `type A = B \| :d \| :e(Int)` | `d \| e(Int)`, the colons lost | `:d \| :e(Int)` |
| `import A.{B, c}` | `import A, only: [B, c]`, which takes lower-case names only | the brace form when a name is upper-case |
| `@[stdlib_internal("use X")]` then `@[stdlib_internal]` | the payload on both | each payload once |
| `fn f[a : Eq, b : Ord](x : a)` | `fn f(x : a)`, the bounds dropped | the bounds |
| `type T a b` in a `sig` | `type T(a, b)` | `type T a b` |

Also `type E = {}` printed as `{  }`; it parsed, and now prints as `{}`.

## How each is recognised

- **Comprehension.** The parser stores one as calls of the single names
  `List.map` and `List.filter` (`desugar_list_comp` in `parser.mly`). A
  written `List.map(...)` is a field access on `List`, so a variable name
  with a dot in it marks the comprehension. A pattern other than a plain
  name is one `match` on the parameter `__celem`.
- **Spawn.** `spawn(Worker, a, b)` is `ESpawn (ECon (Worker, [a; b]))`. A
  written `spawn(Worker(a, b))` is the same tree, so it now prints in the
  comma form too.
- **Atom variant.** Stored without its colon; it is the only variant whose
  name starts lower-case.
- **Attributes.** `fn_attr_args` holds one entry per attribute with a
  payload, in order. Each entry is used once, by the first attribute of its
  name still waiting. The tree does not say WHICH of two same-named
  attributes had the payload, so `@[a] @[a(x)]` prints as `@[a(x)] @[a]`:
  the same tree.
- **Bounds.** Printed on every clause of a multi-clause function, like the
  return type; the parser keeps the first clause's.

## Checks

- `test/test_fmt.ml`, group "once refused": 7 tests, each form must come
  back as written and pass the round-trip check.
- `selfhost/test/test_selfhost.ml`: 4 new formatter cases cover the forms;
  both formatters print the same text for them. `check_format` now FAILS on
  a refusal of a hand case or a corpus file: both formatters agreeing on a
  refusal is no longer enough. A refused damaged copy is printed, not
  failed: the copies change with the corpus, so failing would turn an
  unrelated change red.
- Every corpus file and hand case: no refusal, both formatters equal. Of
  3000 damaged copies, 2 are refused, both for a bare carriage return
  (`specs/progress/2026-12-26-fmt-refuses-bare-carriage-return.md`), an older
  bug that this check brought out.
- Deliberate breaks of the March formatter: 11 single-line changes, one or
  more per fix. All 11 turn the test red. One (a comprehension's binding
  level) was green at first and needed a case: `[x for x in xs].size`.

## Left as it is

- `tag T` prints as `type T = T`, `use A.B.*` as `import A.B`, and
  `alias A.B as E` as `alias A.B, as: E`. Each is the same tree in another
  spelling.
- `opaque type S = { a : Int }` prints as `type S = { a : Int }`. The parser
  gives both the same tree: `opaque` on a record type is dropped at parse
  time, before the formatter sees it.
- A comprehension wider than the line stays on one line.

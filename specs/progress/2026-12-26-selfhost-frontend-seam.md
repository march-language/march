# selfhost: the seam at `Parse.module_`

Done 2026-12-26.

The compiler can now run the frontend written in March in place of its own
lexer, token filter and parser. It does so only when the environment
variable `MARCH_FRONTEND` names the built program; the default is the OCaml
frontend, unchanged.

```bash
dune build selfhost/bin/march-frontend
MARCH_FRONTEND=$PWD/_build/default/selfhost/bin/march-frontend march app.march
```

## What was built

- **A wire format for the tree** (`lib/wire`): positional text with every
  field of every node. `lib/wire/gen/gen_wire.ml` reads the type definitions
  of `lib/ast/ast.ml` with compiler-libs and writes the OCaml writer and
  reader (`March_wire.Ast_wire`, at build time) and the March writer
  (`selfhost/ast_wire.march`, committed, checked for staleness by
  `@selfhost/runtest`). `March_wire.Diag_wire` and `MarchParse.wire` do the
  same for the parse diagnostic.
- **The frontend program**, `selfhost/frontend.march`, built by
  `selfhost/bin/dune` as `march-frontend`: `frontend NAME FILE` prints `ok`
  and the tree, or `error` and the diagnostic.
- **The switch**, `lib/parser/selfhost_frontend.ml`, used by `Parse.module_`
  and `Parse.module_of_lexbuf`. A frontend that is missing, fails or answers
  with something else raises; there is no quiet fallback.

## How it is held

`selfhost/test/test_selfhost.ml`:

- group `wire`: the March program's answer equals the wire text of the OCaml
  parser's answer, byte for byte, and that text reads back as the same OCaml
  value. Inputs: the corpus (2284 files), 3000 damaged copies, and the
  keyword, hard, filter, parser and error cases.
- group `seam`: `Parse.module_` and `Parse.module_of_lexbuf`, called in the
  test process with the March frontend behind them, against the plain call
  (same tree, same diagnostic, same exception), on the hand-written cases;
  the caller's `~stuck` text; five kinds of broken frontend.

Deliberate breaks that turn it red: dropping `fn_needs`, `actor_mailbox` or
`iface_laws` in the March parser (none of which the JSON comparison saw), a
wrong fix tier and a dropped note in the diagnostic, a frontend that answers
`ok` for a rejected program, a seam that ignores `~stuck`, and an edited
`selfhost/ast_wire.march`.

With the real compiler, through the built `march-frontend`: the parse cases
of the golden diagnostics (`run_errors`, 45 tests) and the compiler suite's
parser group pass, and a small program runs with the same output (7 parses
cross: the file and stdlib modules).

## Not done

`specs/todos/2026-12-26-selfhost-seam-open-items.md`.

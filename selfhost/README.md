# The compiler frontend in March

The compiler is an OCaml program. The goal is to write more of the toolchain
in March: forge first (`forge/march/`), then parts of the compiler. This
directory holds the parts of the compiler frontend that exist in March.

Nothing in the compiler runs this code yet. Each piece is a March library
that mirrors one OCaml module, and a test holds the two equal. A March tool
can use a piece as soon as it is here. The compiler itself can only switch to
a piece when the stages after it are in March too, or when there is a
bootstrap story; that is a later decision.

## What is here

| March | Ports | Module |
|---|---|---|
| `token.march` | the token type of `lib/parser/parser.mly`, the keyword table of `lib/lexer/lexer.mll` | `MarchToken`: one constructor per lexer token, `keyword`, `name` |
| `lexer.march` | `lib/lexer/lexer.mll` | `MarchLexer`: `next` (one token and the state after it), `tokens` (a whole text), `message` (an error as the OCaml lexer words it) |
| `ast.march` | the types of `lib/ast/ast.ml` and its pure helpers | `MarchAst`: every node type; `show_ty`, `show_needs`, `proof_children`, `inspect_unprintable_ty`, the defaults |
| `filter.march` | `make` in `lib/parser/token_filter.ml` | `MarchFilter`: `next` (the next token the parser sees), `tokens`, `message`, `position` |
| `lexdump.march` | nothing | a program that prints a file's tokens, one a line, from the lexer or after the filter; the test runs it |

Not here yet: the parser. See
`specs/todos/2026-12-25-selfhost-token-filter-and-parser.md`.

## Names

March has one namespace for modules and one for types, and a constructor is
visible everywhere without a module name. These files load next to the
stdlib, so:

- modules are `March...`;
- AST types are `Ast...` (`AstExpr`, `AstTy`), lexer types `Lex...`;
- token constructors are `Tk...` (`TkFn`, `TkPipeArrow`);
- AST constructors keep their OCaml names (`ELit`, `PatVar`, `DFn`), except
  the few the stdlib already has. The list is at the top of `ast.march`.

## The token filter

The OCaml filter is a closure over a dozen mutable variables: a context
stack, three stacks of pending depths, a lookahead queue, a stack of match
states, and the flags of the parenthesis guard. In March they are one
record, `FilterState`, and every function takes a state and gives the next
one. `MarchFilter.next(st)` gives one token and the state after it.

The port is 515 lines against 398 lines of OCaml for `make` (comments and
blank lines left out on both sides). Record update (`{ st with ... }`) keeps
it readable. One thing is clumsy: a state bound by a tuple pattern
(`let? (tok, st1) = ...`) cannot be updated in place, because the
typechecker does not know its record type there, so those updates go
through small named setters.

The port keeps two things in the OCaml filter that are bugs, because the
parser sees them. Both are filed: a token put back while the lookahead queue
is not empty goes behind the queued tokens
(`specs/todos/2026-12-25-token-filter-requeue-reorders-tokens.md`, which
rejects a valid program), and a token lexed after the filter restored an
older position gets a wrong span
(`specs/todos/2026-12-25-token-filter-lookahead-corrupts-positions.md`). Fix
one in both filters or in neither.

## The lexer

The lexer is a pure function. It takes the text and a small state (offset,
line, start of line, interpolation depth) and gives a token and the next
state, or an error with its position. It has no global state; the OCaml lexer
keeps the interpolation depth in two globals.

It reads bytes with `string_byte_at`, so a position is a byte offset and a
column is counted in bytes, as `Lexing.position` counts them.

A float token keeps its source text (`TkFloat("1.5e3")`), because the lexer
test compares what both lexers have. The parser will turn it into a Float.

The OCaml lexer has corners that look like mistakes (one interpolation depth
and not a stack, `cap purely` lexing as `CAP_PURE` then `ly`). The port keeps
them, because the parser sees them. They are listed at the top of
`lexer.march`. Fix one in both lexers or in neither.

By hand:

```bash
MARCH_LIB_PATH=selfhost march --compile --opt 2 -o lexdump selfhost/lexdump.march
ls stdlib/*.march > list.txt
./lexdump lex list.txt      # or: ./lexdump filter list.txt
```

Compiled with `--opt 2` it lexes and prints the repository's 10.6 MB of
March source in about 1.6 seconds on the machine it was written on.

## The test

`selfhost/test/test_selfhost.ml` (`dune build @selfhost/test/runtest`), five
cases:

1. Every keyword of `Lexer.keyword_table`, alone and as part of a longer
   identifier.
2. About 90 hard cases written by hand: nested interpolation, `\r` in both
   kinds of string, every escape, the `cap` words, numbers at the Int limit,
   unterminated comments.
3. Every `.march` file under `stdlib`, `examples`, `bench`, `forge/march`,
   `selfhost`, `test/errors`, `test/stdlib`, `test/native` and `specs/lang`.
4. 3000 damaged copies of small corpus files (a byte removed, added or
   changed, or the file cut short), which reach every lexer error.
5. `MarchAst.show_ty` and `inspect_unprintable_ty` on 240 generated types.
   The test writes a March program that builds each type as a March value.

Cases 1 to 4 compare one line per token: position, name, payload. A
difference is reported as the first differing line of the first differing
file, and the inputs are kept.

The test was seen to fail before it was trusted: seven deliberate breaks of
the lexer and five of `show_ty` each turned it red. Three of the lexer breaks
were caught only by the hard cases, so add a hard case when you touch a
corner the corpus does not use.

`MARCH_TEST_CORPUS=dir:dir` replaces the corpus directories for a run by hand;
`MARCH_TEST_CORPUS=.` is every `.march` file in the repository (3091 when this
was written, all equal). The default list is shorter only to keep the dune
dependencies short.

What the test does not cover: the AST node types other than `ty`,
`needs_elem`, `name` and a few `expr` shapes are typechecked but never
built. The parser port will build them.

## How a piece moves

The same steps as `forge/march/README.md`:

1. Port the OCaml module to a March module here. Keep it pure.
2. Add its questions to `selfhost/test/test_selfhost.ml`: the OCaml module
   and the March module answer the same inputs and the answers are compared.
   Break the March module on purpose and see the test fail.
3. A change to one side is a change to both, until the OCaml side is
   deleted.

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
| `ast_json.march` | `lib/dump/ast_json.ml` | `MarchAstJson`: `module_`, `decl`, `expr`, `pattern`, `ty`, `fn_def` (a tree as the JSON `--emit-core-ast` prints), `float` (C's `%.17g`), `str` |
| `parser.march` | the grammar of `lib/parser/parser.mly` | `MarchParser`: `module_` (the text of a file to its `AstModule`, or where it was rejected), `where_` |
| `lexdump.march` | nothing | a program that prints a file's tokens, one a line, from the lexer or after the filter, or its tree as JSON from the parser; the test runs it |

Not here: the text of parse errors (`lib/parser/parse.ml`, the grammar's
`error` productions, `Token_filter.make_with_state`) and the REPL entry
points. See `specs/todos/2026-12-25-selfhost-parse-errors.md`.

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

The port keeps one bug of the OCaml filter, because the parser sees it: a
token lexed after the filter restored an older position gets a wrong span
(`specs/todos/2026-12-25-token-filter-lookahead-corrupts-positions.md`). Fix
it in both filters or in neither. A second bug the port found, tokens put
back in the wrong order, is fixed in both
(`specs/progress/2026-12-25-token-filter-requeue-reorders-tokens.md`).

## The parser

`lib/parser/parser.mly` is an LR(1) grammar that menhir compiles.
`parser.march` is a recursive-descent parser written by hand: one function
per nonterminal, each taking the tokens not yet read and giving a value and
the tokens after it. The token list is an ordinary persistent list, so
looking two tokens ahead costs nothing and needs no buffer.

`MarchParser.module_(file, src)` gives the tree `Parse.module_` gives, node
for node and span for span, or `Err` for a program the OCaml parser rejects.
What had to be reproduced by hand:

- **Spans.** A menhir `$loc` runs from the first token of a rule to its
  last. Some are not what you would guess: the name of a binary operator
  spans the whole expression, and each `let` in a lambda body spans to the
  end of the last `let` of that body, because that rule is right-recursive.
- **Conflicts.** Where the grammar has a shift/reduce conflict menhir
  shifts, which here means "take the longer reading".
- **Checks in grammar actions.** A repeated `backoff` label, clauses of one
  function that are not adjacent, an attribute payload the grammar does not
  know: these reject a program, so they are ported.
- **Desugaring the grammar does.** String interpolation, list literals, list
  comprehensions, `with`, `let?`, bounded quantifiers.

What is not ported is the text of a parse error. A rejected program gets
`ParseReject(line, col)`, the position where this parser gave up. That is
often not the position menhir reports, so the test compares only the
verdict.

The port is about 2900 lines of code against 2833 lines of grammar. Every function
carries `@[no_warn_recursion]`, because a recursive-descent parser recurses
on purpose and `--check` reports each such call otherwise.

By hand:

```bash
MARCH_LIB_PATH=selfhost march --compile --opt 2 -o lexdump selfhost/lexdump.march
./lexdump parse list.txt    # one line of JSON per file, or ERROR line:col
```

## The AST as JSON

`MarchAstJson.module_(m)` gives the bytes `Ast_json.module_to_json` gives for
the same tree, with one field fixed: `"resolved_ty"` (the typechecker's type
of an expression) is always `null`, as it is from the OCaml writer with an
empty type table. There is no typechecker in March.

Floats took the most work. The OCaml writer prints a float with `%.17g`, and
March has no such format. `MarchAstJson.float` takes the double apart with
exact float arithmetic into a whole number times a power of two, gets its
exact decimal digits from `BigInt`, and rounds them half to even to 17
digits. Negative zero prints as `0` where OCaml prints `-0`; the parser
never makes one.

The writer skips some fields of the tree, as the OCaml writer does
(`fn_needs`, `actor_mailbox`, `iface_laws` and others; the list is at the
top of `ast_json.march`). Two parsers that differ only there look equal,
so the parser test does not check those fields
(`specs/todos/2026-12-25-ast-json-skips-fields.md`).

## The lexer

The lexer is a pure function. It takes the text and a small state (offset,
line, start of line, interpolation depth) and gives a token and the next
state, or an error with its position. It has no global state; the OCaml lexer
keeps the interpolation depth in two globals.

It reads bytes with `string_byte_at`, so a position is a byte offset and a
column is counted in bytes, as `Lexing.position` counts them.

A float token keeps its source text (`TkFloat("1.5e3")`), because the lexer
test compares what both lexers have. The parser turns it into a Float with
`string_to_float`.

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

`selfhost/test/test_selfhost.ml` (`dune build @selfhost/test/runtest`) has
four groups.

**`lexer`** and **`filter`** run the same inputs through the lexer alone and
through the lexer and the filter:

1. Every keyword of `Lexer.keyword_table`, alone and as part of a longer
   identifier.
2. About 90 hard cases written by hand: nested interpolation, `\r` in both
   kinds of string, every escape, the `cap` words, numbers at the Int limit,
   unterminated comments.
3. For the filter only, about 100 more: each soft keyword where it is a
   keyword and where it is a name, newlines in every kind of match body,
   `with ... else`, `choose by`, and the parenthesis guard.
4. Every `.march` file under `stdlib`, `examples`, `bench`, `forge/march`,
   `selfhost`, `test/errors`, `test/stdlib`, `test/native` and `specs/lang`.
5. 3000 damaged copies of small corpus files (a byte removed, added or
   changed, or the file cut short), which reach every lexer error.

Both compare one line per token: position, name, payload. For the filter
the position is the one menhir reads when the token is returned. A
difference is reported as the first differing line of the first differing
file, and the inputs are kept.

**`parser`** runs every input of the two groups above through both parsers,
and about 110 more written by hand for corners of the grammar the corpus
uses rarely or never (every attribute form, supervision options, protocol
steps, `calc`, refinement aliases, each check a grammar action makes). Both
sides print the tree as JSON, or `ERROR`, and the test compares the text.
For a rejected program only the verdict is compared. About half of the
hand-written cases and nearly all damaged copies are programs both parsers
must reject. `MARCH_TEST_SHOW=n` prints the first `n` differences.

**`ast`** has two cases:

1. `MarchAst.show_ty` and `inspect_unprintable_ty` on 240 generated types.
2. `MarchAstJson.module_` on about 60 trees: corpus files the OCaml parser
   parsed, chosen so that each adds a JSON key or node kind the earlier ones
   lack, the first 30 small files, and one tree built by hand for what the
   parser never makes (`EResultRef`, `ELetStar`, `DProofCap`, ...) and for
   floats and strings with awkward values. The case fails if a node kind of
   the OCaml writer is in none of the trees.

These cases are older than the March parser, so the test writes a March program
that builds each tree as a March value (`m_decl`, `m_expr`, ... print an
OCaml tree as March constructor calls). Those printers match exhaustively:
a new AST constructor does not compile until it is printed.

The test was seen to fail before it was trusted. Deliberate breaks, each of
which turned it red: 7 of the lexer, 12 of the filter, 5 of `show_ty`, 14
of the JSON writer, 12 of the parser. Three of them were green at first and
needed a new input: a `|` separator on its own line with a newline before
`->`, a float that is an exact tie at the eighteenth digit, and a `backoff`
clause that leaves a label at its default. So add an input when you
touch a corner the corpus does not use.

`MARCH_TEST_CORPUS=dir:dir` replaces the corpus directories for a run by hand;
`MARCH_TEST_CORPUS=.` is every `.march` file in the repository (3095 when this
was written, all equal for the lexer, the filter and the parser). The default list is shorter only to
keep the dune dependencies short. `MARCH_TEST_KEEP=1` keeps the scratch
directory of a passing run.

## How a piece moves

The same steps as `forge/march/README.md`:

1. Port the OCaml module to a March module here. Keep it pure.
2. Add its questions to `selfhost/test/test_selfhost.ml`: the OCaml module
   and the March module answer the same inputs and the answers are compared.
   Break the March module on purpose and see the test fail.
3. A change to one side is a change to both, until the OCaml side is
   deleted.

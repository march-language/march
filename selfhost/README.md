# The compiler frontend in March

The compiler is an OCaml program. The goal is to write more of the toolchain
in March: forge first (`forge/march/`), then parts of the compiler. This
directory holds the parts of the compiler frontend that exist in March.

Each piece is a March library that mirrors one OCaml module, and a test
holds the two equal. A March tool can use a piece as soon as it is here.

The compiler does not run this code by default. It can: with the environment
variable `MARCH_FRONTEND` set, the compiler parses every module through these
pieces, compiled as one program. See "The seam" below. The OCaml frontend
stays the default and is what builds the March one.

## What is here

| March | Ports | Module |
|---|---|---|
| `token.march` | the token type of `lib/parser/parser.mly`, the keyword table of `lib/lexer/lexer.mll` | `MarchToken`: one constructor per lexer token, `keyword`, `name` |
| `lexer.march` | `lib/lexer/lexer.mll` | `MarchLexer`: `next` (one token and the state after it), `tokens` (a whole text), `message` (an error as the OCaml lexer words it) |
| `ast.march` | the types of `lib/ast/ast.ml` and its pure helpers | `MarchAst`: every node type; `show_ty`, `show_needs`, `proof_children`, `inspect_unprintable_ty`, the defaults |
| `filter.march` | `make` in `lib/parser/token_filter.ml` | `MarchFilter`: `next` (the next token the parser sees), `tokens`, `message`, `position` |
| `ast_json.march` | `lib/dump/ast_json.ml` | `MarchAstJson`: `module_`, `decl`, `expr`, `pattern`, `ty`, `fn_def` (a tree as the JSON `--emit-core-ast` prints), `float` (C's `%.17g`), `str` |
| `parser.march` | the grammar of `lib/parser/parser.mly` | `MarchParser`: `module_` (the text of a file to its `AstModule`, or where it was rejected); `module_of_tokens`, `repl_input_of_tokens`, `repl_sequence_of_tokens`, `expr_of_tokens`, `ty_of_tokens` (the grammar's five entry points); `where_` |
| `parse.march` | `lib/parser/parse.ml`, the grammar's `error` productions, `make_with_state` in `lib/parser/token_filter.ml` | `MarchParse`: `module_` (the text of a file to its `AstModule`, or the diagnostic the OCaml parser gives); `repl_input`, `repl_sequence`, `expr`, `ty` (the same for the other entry points); `show` |
| `parser_tables.march` | nothing: generated from `lib/parser/parser.mly` by `gen/gen_tables.ml` | `MarchParserTables`: menhir's LR(1) automaton for the grammar, as strings |
| `ast_wire.march` | nothing: generated from `lib/ast/ast.ml` by `lib/wire/gen/gen_wire.ml` | `MarchAstWire`: `w_module_` (a tree as wire text, the form the OCaml compiler reads back) and one such function per entry point; `w_span`, `str` |
| `format.march` | `lib/format/format.ml` | `MarchFormat`: `format_source` (a file's text to its formatted text, with the round-trip check), `format_module`, `verify`, `comments`; `fmt_ty`, `fmt_pat`, `expr_inline` |
| `render.march` | `render_diagnostic` and `render_fix_block` in `lib/errors/errors.ml`, without colour | `MarchRender`: `render` (a parse diagnostic as the text the compiler prints: header, source line, carets, notes, the fix as changed lines, the explain pointer) |
| `ast_shape.march`, `ast_spans.march` | nothing: generated from `lib/ast/ast.ml` by `lib/wire/gen/gen_wire.ml` | `MarchAstShape`: `w_module_` (a tree as text with every span left out; two trees are equal apart from spans when the texts are). `MarchAstSpans`: `e_decl` (the last source line of any span inside a declaration) |
| `codes.march` | nothing: generated from `lib/errors/code.ml` and `specs/lang/errors/` by `gen/gen_codes.ml` | `MarchCodes`: `category` (the title of a diagnostic's header), `has_page` (whether `march --explain` has a page for the code) |
| `frontend.march` | nothing | the program the compiler runs at the seam: a file's text in; the tree or one diagnostic out, as wire text. Built as `selfhost/bin/march-frontend` |
| `bin/frontlib.march` | nothing | the same as a library the compiler calls in its own process: the tree comes back as bytes. Built as `selfhost/bin/march-frontend.so` |
| `lexdump.march` | nothing | a program that prints a file's tokens, one a line, from the lexer or after the filter, its tree as JSON from the parser, its parse diagnostic (as data, or drawn), the frontend's answer as wire text, or its formatted text; the test runs it |

The formatter and the diagnostic renderer are not frontend pieces: the
compiler does not reach them through the seam. They are here because they
sit on the parser, and their first user is `forge format`
(`forge/march/cmd_format.march`). See "The formatter" below.

## The seam

The two halves of the frontend meet at `March_parser.Parse` (`module_`, and
`repl_input`, `repl_sequence`, `expr` and `ty`): text goes in; a tree or one
diagnostic comes out. Nothing else is shared. The
lexer, the token filter, the parser and the parse diagnostics are on one
side, and desugaring, type checking and the back end are on the other.

```bash
dune build selfhost/bin/march-frontend
MARCH_FRONTEND=$PWD/_build/default/selfhost/bin/march-frontend march app.march
```

With `MARCH_FRONTEND` naming a program, `Parse.module_` writes the source to
a file and runs `PROGRAM module NAME FILE`; the other functions put their own
name in place of `module`. The program answers with two lines: `ok` and the
tree, or `error` and the diagnostic. The older forms that raise
(`Parse.module_of_lexbuf`, ...) cross the same way when their lexbuf holds a
whole unread text. Unset, empty or `off` means the OCaml frontend.
The code is `lib/parser/selfhost_frontend.ml`.

With `MARCH_FRONTEND` naming a library (`selfhost/bin/march-frontend.so`, or a
`.dylib`), the compiler loads it and calls it, with no process or files
(`lib/inproc`). A March panic is then an OCaml exception, and the next call
works. `selfhost/test/test_inproc.ml` holds its answers equal to the OCaml
frontend's. Speed and limits: `specs/2026-12-31-march-parser-in-process.md`.

**The wire format.** The tree crosses as text, in a format made for this
(`lib/wire`): positional, every field of every node, no names.

| Value | Text |
|---|---|
| variant | `(K a b ...)`, `K` the constructor's index in `ast.ml` |
| record, tuple | `( a b ...)`, fields in the order of `ast.ml` |
| list | `[ a b ...]` |
| option | `()` or `( a)` |
| string | in double quotes, with `\\`, `\"`, `\n`, `\r` escaped |
| int, float, bool | digits; `%.17g`; `0` or `1` |

It is not the JSON of `--emit-core-ast`: that format leaves fields out, and
other tools read it. One generator, `lib/wire/gen/gen_wire.ml`, reads the
type definitions of `lib/ast/ast.ml` and writes all three sides: the OCaml
writer and reader (`March_wire.Ast_wire`, generated at build time) and the
March writer (`ast_wire.march`, committed). So a field added to `ast.ml`
reaches the format by itself. On the March side `ast.march` must follow by
hand, and the generated writer does not typecheck until it does. After a
change to `ast.ml`:

```bash
dune build @selfhost/gen/wire --auto-promote
```

`dune build @selfhost/runtest` fails while the committed file is stale. The
diagnostic crosses in the same format (`March_wire.Diag_wire`,
`MarchParse.wire`).

**What the test holds.** For every input, the March program's answer must be
byte for byte the wire text of what the OCaml parser gives (group `wire`),
and that text must read back as the same OCaml value. Together: the March
frontend's answer arrives in the compiler as exactly the value the OCaml
parser would have built. Because the format has every field, this also
compares the fields the JSON comparison never saw. Group `seam` then calls
`Parse.module_` and `Parse.module_of_lexbuf` in the test process with a
March frontend behind them and compares with the plain call.

**A broken frontend is an error.** A program that is missing, exits with an
error, or answers with something else raises `Failure`. The compiler never
falls back to the OCaml parser quietly, because then a run with the variable
set would prove nothing.

**What does not cross**, and stays OCaml whatever the variable says: a lexbuf
that reads from a channel, or does not start at line 1.

**Limits** (`specs/todos/2026-12-26-selfhost-seam-open-items.md`):

- **Long lists are slow.** A list literal is one nested `Cons` per element,
  and the writers build one string per level, so the time grows with the
  square of the length: 5000 elements take 0.3 s, 20000 take 10 s. (Depth
  itself is no longer a limit: `main` has a 256 MiB stack, and the `deep`
  inputs of the test hold a 4000-element list and 3000 nested brackets.)
- **A process per parse.** Fine for `march FILE` (a small program crosses
  7 times: the file and the stdlib modules not served from a cache). Too
  slow for the language server, which parses on every keystroke.
- **Caches.** A result the compiler already cached (`--check`, a compiled
  artifact) is served without parsing. To be sure a run crossed the seam,
  use a fresh `HOME` and working directory.
- **A rejected text is parsed twice** by the `*_of_lexbuf` forms: the OCaml
  parser runs after the March one to raise the exception its callers catch.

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
one. `MarchFilter.next(st)` gives the state whose `cur` is the next token.

The port is 515 lines against 398 lines of OCaml for `make` (comments and
blank lines left out on both sides). Record update (`{ st with ... }`) keeps
it readable. One thing is clumsy: a state bound by a tuple pattern
(`let? (tok, st1) = ...`) cannot be updated in place, because the
typechecker does not know its record type there, so those updates go
through small named setters.

The port found two bugs in the OCaml filter, now fixed in both: tokens put
back in the wrong order
(`specs/progress/2026-12-25-token-filter-requeue-reorders-tokens.md`), and a
wrong span for a token lexed after an older position was restored
(`specs/progress/2026-12-25-token-filter-lookahead-corrupts-positions.md`).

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

For a rejected program `MarchParser` alone gives little: `ParseReject(line,
col)`, the position where this parser gave up, which is often not the
position menhir reports. Where a grammar ACTION refuses the program it gives
`ParseRaise`, with the message, hint and position of the OCaml action and
the rule it belongs to. `MarchParse` turns either into the OCaml parser's
diagnostic; see "Parse errors" below.

The port is about 2900 lines of code against 2833 lines of grammar. Every function
carries `@[no_warn_recursion]`, because a recursive-descent parser recurses
on purpose and `--check` reports each such call otherwise.

By hand:

```bash
MARCH_LIB_PATH=selfhost march --compile --opt 2 -o lexdump selfhost/lexdump.march
./lexdump parse list.txt    # one line of JSON per file, or ERROR line:col
./lexdump diag list.txt     # OK, or the diagnostic: code, message, span, notes, fix
```

## Parse errors

`MarchParse.module_(file, src)` gives the tree, or the one diagnostic
`March_parser.Parse.module_` gives for the same text: the same code,
message, span, notes and machine fix.

A hand-written parser cannot say what menhir reports. Menhir's answer
depends on the LR automaton: which token it has no action for, and which
`error` production of the grammar it can reduce from there. So `MarchParse`
runs that automaton. `gen/gen_tables.ml` reads it from menhir (the `.cmly`
file) and writes it as `parser_tables.march`, and `recognize` in
`parse.march` drives it over the filtered tokens with no semantic actions.
It runs only for a program `MarchParser` did not turn into a tree. It ends
in one of four ways:

| The automaton | The diagnostic |
|---|---|
| is stuck at a token | "I got stuck here:" at that token (`syntax_error`) |
| reduces a production that ends in `error` | that production's message; `error_rule` has all 39, by the production's text |
| needs a token the lexer or the filter could not give | their error (`lex_error`, `semicolon_separator`, ...) |
| reduces the rule whose action refuses the program | the message `MarchParser` recorded for that check |

The last row is how the two parsers work together. `MarchParser` says which
rule refused and which tokens the rule covers; the automaton says whether
the OCaml parser gets as far as reducing that rule, or stops earlier for
another reason.

Things that had to match exactly:

- **Menhir's error strategy.** A token with no action becomes the `error`
  token. The parser then reduces while it can, shifts `error` if the state
  allows it, and otherwise stops. It never pops the stack.
- **When the next token is read.** The generated parser asks the lexer for
  the next token as soon as it has shifted one, before any reduction, even a
  reduction that needs no lookahead. So an action that refuses a program runs
  with the following token already read, and a lexer error in that token is
  reported first. Only after `EOF` is nothing read.
- **The open constructs.** The "this `fn` has no matching `end`" family reads
  a record of the `do` blocks open when the parser stopped
  (`Token_filter.make_with_state`). Here it is a fold over the tokens the
  parser had asked for.
- **The width of the caret.** For "I got stuck here:" the OCaml span is as
  long as the lexer's LAST match, which for a string token is its closing
  quote and for a line break is one byte. `MarchFilter.lexemes` gives that
  length for each token.

After that come the refinements of `Parse.run`, ported function for
function: `syntax_patterns` (`->` for a return type, braces for a block, a
leading `|`, a trailing comma, a dangling operator, `def`, an unclosed
bracket), `refine_structural`, `unterminated_string`, `annotation_fix`, and
the fix for `;`.

Regenerate the tables after a grammar change:

```bash
dune build @selfhost/gen/tables --auto-promote
```

`dune build @selfhost/runtest` fails while the committed file is stale. The
state numbers come from menhir, so a menhir release that numbers states
differently also needs this command once (the file was written with menhir
20260209).

The port found one bug in the OCaml parser, now fixed: the lexer keeps its
interpolation depth in two globals, and a parse that stopped inside `${`
left them set for the next parse in the same process
(`specs/progress/2026-12-25-lexer-interpolation-state-leaks-between-parses.md`).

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
top of `ast_json.march`). Two parsers that differ only there look equal in
JSON. The wire format has every field, and the `wire` group of the test
compares the two parsers there (see "The seam").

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
five groups.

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

**`errors`** runs the same inputs through `Parse.module_` and
`MarchParse.module_`, and about 120 more rejected programs written by hand:
one for each `error` production, for the actions that raise, for each
refinement of `Parse.run`, and for the caret widths. Both sides print the
diagnostic as lines (code, message, span, each note, the fix with its tier)
and the test compares the text. After a failure the scratch directory holds
both transcripts (`diag.want.<group>.txt` from OCaml, `diag.out.txt` from
March). `MARCH_TEST_DAMAGED=n` changes the number of damaged copies for a
run by hand; with 30000 of them (about 17000 rejected) and every `.march`
file in the repository, all diagnostics were equal when this was written.
Two deliberate breaks of `parse.march` stay green, and are left as they
are: the token range of the `error` symbol on the automaton's stack (nothing
reads it), and whether a line break counts as "the last token" for the open
constructs (the OCaml filter says no; none of those 33000 inputs can tell).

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
of the JSON writer, 12 of the parser, 19 of the parse errors. Three of them were green at first and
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

## The formatter

`MarchFormat.format_source(file, src)` gives what
`March_format.Format.format_source_checked` gives: the formatted text
(`FmtOk`), the parse diagnostic of a source that does not parse
(`FmtNoParse`), or why the output was refused (`FmtRefused`). The refusal is
the round-trip check: the output must parse back to the same tree and keep
every comment, in order. A formatter bug then refuses to format instead of
destroying code.

How the port is built:

- **No mutable buffer.** The OCaml formatter appends to a `Buffer` and keeps
  the next comment's index in a record. Here every emitter takes the lines
  written so far (a list, newest first) and gives the list back, and the
  functions that write comments also give back the comments not yet written.
- **The source as lines.** The formatter looks at the source text for three
  things: comments (they are not in the tree), blank lines between
  statements, and the byte a list pattern starts with (`[a, b]` and
  `Cons(a, Cons(b, Nil))` are one tree). `scan` reads the text once and
  gives the comments and one flag byte per line.
- **"The same tree apart from spans."** OCaml walks the two values with
  `Obj`. Here both trees are written as text with every span left out
  (`MarchAstShape`, generated), and the texts are compared.
- **A declaration's last line** is the greatest end line of any span in it
  (`MarchAstSpans.e_decl`, generated). The OCaml code finds spans by their
  runtime shape.
- **Floats.** OCaml prints a float literal with the fewest digits that read
  back as the same number (`%.12g`, `%.15g`, `%.17g`). The port tries 1 to
  17 digits the same way, on `BigInt` digits.

`MarchRender.render(src, filename, d, shown)` draws a parse diagnostic as
`Errors.render_diagnostic` does without colour. OCaml remembers in a global
table which codes have already shown their `march --explain` pointer;
`render` takes that list and gives it back.

After a change to `lib/ast/ast.ml`, `lib/errors/code.ml` or the pages in
`specs/lang/errors/`:

```bash
dune build @selfhost/gen/wire @selfhost/gen/codes --auto-promote
```

**What the test holds** (groups `format` and `render`). For every input the
March formatter's answer equals the OCaml formatter's: the same text, or
the same refusal with the same reason. The round-trip check is also asked
directly about texts that are not a source's formatted form (a comment
dropped, moved or added, another program, a text that does not parse),
because the formatter's own output never fails it. Every rejected input's
diagnostic is drawn by both renderers and compared.

**What is not ported:** `march fmt` and the language server's formatting
still run the OCaml formatter. Colour, labels and warnings in the renderer
(a parse diagnostic has none). See
`specs/todos/2026-12-26-selfhost-formatter-open-items.md`.

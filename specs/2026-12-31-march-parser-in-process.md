# The March parser inside the compiler's process

2026-12-31, updated 2027-01-01. Measured on Linux x86-64. Off by default.

`MARCH_FRONTEND` runs the March frontend as a separate program for each parse.
`lib/inproc` calls it as a function instead. With `MARCH_FRONTEND` naming a
`.so`, it opens the library and `Parse.module_` calls it. Everything
else about the seam is the same, except that a tree crosses as bytes, not as wire text.

```bash
dune build selfhost/bin/march-frontend.so lib/inproc/bench/bench.exe
L=$PWD/_build/default/selfhost/bin/march-frontend.so
MARCH_FRONTEND=$L march app.march
_build/default/lib/inproc/bench/bench.exe $L time FILE...
```

## Can the March runtime live in an OCaml process?

Yes. The parser is plain compiled code and needs no scheduler. The calls run
on one thread, kept between them, with a 1 GiB lazily mapped stack. A forked
child does not have that thread and starts its own.

| Check | Result |
|---|---|
| 3201 `.march` files in the repo, against the OCaml parser | same tree or diagnostic on all (3116 trees, 85 diagnostics) |
| 4000 damaged copies of them | same tree (651) or diagnostic (3349) on all |
| `march --emit-llvm` on 24 programs of `bench/`, both frontends | same output and IR |
| fork after a call, then a call in child and parent | works |
| 4 domains calling at once | right answers |
| REPL, whose JIT opens its own copy of the runtime | works |
| a list literal of 20000 elements | works, 0.2 s |
| a March `panic` | an OCaml `Failure` with its message; the next call works |

## Is it fast enough?

Milliseconds for one parse, median. "First" is the first working version.

| File | OCaml | March, first | March, now |
|---|---|---|---|
| `stdlib/option.march`, 8.5 KB | 0.4 | 3.7 | 1.1 |
| `stdlib/list.march`, 77 KB | 5 | 48 | 14 |
| `selfhost/parser.march`, 132 KB | 12 to 16 | 110 | 29 |
| all 150 files of `stdlib/`, 4.2 MB | 230 | 2310 | 670 |

So it went from about ten times slower than OCaml to about three. What the
time was, on `parser.march`:

- **The hand-over of the tree** (about 30 ms of wire text, written and read).
  The March writer now calls C functions that append to one buffer
  (`selfhost/bin/wire_buf.c`), and OCaml reads the bytes
  (`March_wire.Ast_bytes`). Both sides are generated from `lib/ast/ast.ml`.
- **The runtime library.** `--export` links the runtime into the library, with
  the allocator compiled programs use and direct access to thread-local
  variables, instead of using the REPL's.
- **A new thread for each call** (about 10 ms): cold stack, cold heap.
- **The lexer and the token filter** made about ten cells a token to pass
  answers between their layers. Now the lexer's state is its last token, an
  error is a token too, and each layer hands on one state.
- **The parser** went through seven functions for an expression with no
  operator, and compared each function's name with every earlier one's.

The last two also speed up every March tool that parses.

`march --check` of a small program, warm cache: about 1.35 s with the OCaml
frontend and 1.42 in process. With an empty cache, where the whole stdlib is
parsed: 6.4 and 7.0 s (it was 9.9).

Where the rest goes: taking and freeing heap cells (the largest part), and
drop code that reads some record fields by name at run time
(`specs/todos/2026-12-31-drop-reads-record-fields-by-name.md`).

## Does it stay healthy?

Yes. 4000 parses each of `list.march`, `option.march` and `http_server.march`
leave memory flat after the first few hundred. `list.march` used to leak about
2.8 KB a parse, through a code generation bug that any March program could hit
(`specs/progress/2026-12-31-reuse-asks-once-who-owns-the-cell.md`, fixed).

## What a real version needs

1. Done 2027-01-01: `--export` builds the library
   (`specs/progress/2027-01-01-export-c-library.md`); `selfhost/bin/dune` uses it.
2. Done 2027-01-01: a March panic is an OCaml exception. A stack overflow and
   running out of memory still end the process.
3. Done on Linux 2027-01-01: the language server and the full suites pass with
   the switch on. macOS runs only what CI runs (`selfhost/test/test_inproc.ml`).
4. Done 2027-01-01: the REPL entry points cross too
   (`specs/progress/2027-01-01-selfhost-repl-entry-points.md`).
5. The bootstrap question: the OCaml parser still builds the March one.

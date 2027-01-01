# Experiment: the March parser inside the compiler's process

2026-12-31. Linux x86-64 only. Not a shipped feature.

`MARCH_FRONTEND` runs the March frontend as a separate program for each parse.
This experiment calls it as a function instead. With `MARCH_FRONTEND` naming a
`.so`, `lib/inproc` opens the library and `Parse.module_` calls it. Everything
else about the seam is the same, except that a tree crosses as bytes, not as wire text.

```bash
lib/inproc/build.sh OUT
MARCH_FRONTEND=OUT/libfront.so march app.march
_build/default/lib/inproc/bench/bench.exe OUT/libfront.so time FILE...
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
| a March `panic` | prints its report and **ends the compiler**, exit 1 |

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
  (`lib/inproc/wire_buf.c`), and OCaml reads the bytes
  (`March_wire.Ast_bytes`). Both sides are generated from `lib/ast/ast.ml`.
- **The runtime library.** `build.sh` links the runtime into the library, with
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

1. A compiler flag that builds a library exporting named March functions.
   `build.sh` edits the emitted IR by hand.
2. A panic that returns to the caller. A language server cannot die with it.
3. macOS, the language server and the full suites with the switch on: none was
   tried.
4. The bootstrap question: the OCaml parser still builds the March one.

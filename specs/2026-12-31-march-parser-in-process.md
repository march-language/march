# Experiment: the March parser inside the compiler's process

2026-12-31. Linux x86-64 only. Not a shipped feature.

`MARCH_FRONTEND` runs the March frontend as a separate program for each parse.
This experiment calls it as a function instead. With `MARCH_FRONTEND` naming a
`.so`, `lib/inproc` opens the library and `Parse.module_` calls it. Everything
else about the seam is the same, including the wire text.

```bash
selfhost/inproc/build.sh OUT ~/.cache/march/libmarch_runtime_<hash>.so
MARCH_FRONTEND=OUT/libfront.so march app.march
_build/default/selfhost/inproc/bench.exe OUT/libfront.so time FILE...
```

## Can the March runtime live in an OCaml process?

Yes. The parser is plain compiled code and needs no scheduler. Each call runs
on a new thread with a 1 GiB lazily mapped stack, joined before the call
returns. No March thread is alive between calls, so the compiler can still
fork.

| Check | Result |
|---|---|
| 3201 `.march` files in the repo, against the OCaml parser | same tree or diagnostic on all (3116 trees, 85 diagnostics) |
| `march --emit-llvm` on 24 programs of `bench/`, both frontends | same output and IR |
| fork after a call, then a call in child and parent | works |
| 4 domains calling at once | right answers |
| REPL, whose JIT opens its own copy of the runtime | works |
| a list literal of 20000 elements | works, 0.2 s |
| a March `panic` | prints its report and **ends the compiler**, exit 1 |

## Is it fast enough?

Milliseconds for one parse, median. "mimalloc" is the runtime library built
with the allocator that compiled programs use; the REPL's library uses malloc.

| File | OCaml | March, malloc | March, mimalloc |
|---|---|---|---|
| `stdlib/option.march`, 8.5 KB | 0.4 | 3.7 | 3.0 |
| `stdlib/list.march`, 77 KB | 5.2 | 48 | 36 |
| `selfhost/parser.march`, 132 KB | 12 | 110 | 72 |
| all 150 files of `stdlib/`, 4.2 MB | 230 | 2310 | 1750 |

`march --check` of a small program: 1.28 s with the OCaml frontend, 1.58 s in
process, 1.60 s with a program per parse (warm cache, source edited each time).
With an empty cache, where the whole stdlib is parsed: 6.2, 9.9 and 10.8 s.

So it is fast enough for an editor on ordinary files, and 6 to 10 times slower
than OCaml. Avoiding the process saves little in a command-line build. Of the
March time, about half is parsing. The rest is writing the wire text and
reading it back, which a reader that walks the March tree in memory would
remove.

## Does it stay healthy?

Almost. 2000 parses of `option.march` leave memory flat, but
`list.march` leaks about 2.8 KB a parse. The cause is a code generation bug
that any March program can hit
(`specs/todos/2026-12-31-reuse-after-parent-drop-leaks-fields.md`), not the
calling method.

## What a real version needs

1. A compiler flag that builds a library exporting named March functions.
   `build.sh` edits the emitted IR by hand.
2. A panic that returns to the caller. A language server cannot die with it.
3. The leak above fixed.
4. A cheaper hand-over of the tree than wire text.
5. macOS, the language server and the full suites with the switch on: none was
   tried.
6. The bootstrap question: the OCaml parser still builds the March one.

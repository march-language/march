# A `~dl"..."` literal is computed once

**Logged:** 2026-12-26. **Status:** done.

## What it is

The program a `~dl"..."` literal stands for is built at the literal's first
evaluation and reused. Before, `Datalog.of_string_exn` ran on every
evaluation.

Measured on a loop that builds a two-rule program and runs it over two facts,
20,000 times, compiled with `--opt 2`: 1.80 s before, 0.79 s after. The parse
and compile alone took 1.20 s of the first figure. Interpreted, 300
iterations: 52 s before, 43 s after.

User documentation: `docs/datalog.md`, "A literal is computed once".

## How

1. **Desugar.** Each literal moves to a private zero-argument function of the
   module it stands in, `$dl<n>`, appended after the module's declarations.
   The literal becomes a call of it. Outside a module (a REPL expression) the
   literal stays a call of `Datalog.of_string_exn`. `lib/desugar/desugar.ml`,
   `dl_literal_call`.
2. **Compiled code.** `Llvm_toplevel.emit_fn` emits the body as
   `<name>$init` and makes `<name>` a call of
   `march_module_let_value(cell, init, drop)`. The runtime runs `init`,
   makes the value immortal, and stores it in the cell with a compare and
   swap.
3. **Immortal, deeply.** A program value is a record of maps and lists, shared
   by every thread. The runtime already had a marking pass for this
   (`rc_mark`, used for an HTTP server's pipeline closure): run the value's
   own release with releases switched to "mark immortal, free nothing".
   `march_immortalize_value` runs the type's synthesized deep drop that way.
   `Drop.run` makes sure that drop exists for a once-function's result type.
4. **Interpreter.** `Eval.dl_once` keeps the first result in the function's
   closure.

## Where the code is

| Piece | File |
|---|---|
| The hoist | `lib/desugar/desugar.ml` (`dl_literal_call`, `with_dl_hoist`) |
| Checking order | `lib/typecheck/typecheck_reorder.ml` (`is_dl_once`, `relation_fns`) |
| The name contract | `lib/tir/tir_names.ml` (`is_once_fn`) |
| Never inlined | `lib/tir/inline.ml` (`never_inline`) |
| The drop exists | `lib/tir/drop.ml` (end of `run`) |
| The wrapper | `lib/tir/llvm_toplevel.ml` (`once_fn`, `emit_fn`) |
| The runtime | `runtime/march_runtime.c` (`march_module_let_value`, `march_immortalize_value`) |
| The interpreter | `lib/eval/eval.ml` (`dl_once`) |
| Tests | `test/test_dl_check.ml`, group `dl_relation`, section 5 |

## Decisions

- **A function, not a module-level `let`.** A `let` was the first idea and
  does nothing in compiled code: a module `let` compiles to a zero-argument
  function that is called at every reference (only a `String` one is
  cached), and an entry module's `let` is copied into each function that
  reads it. A function is handled the same way in every module and pass.
- **Only the literal's function is cached**, by name. Caching every compound
  module `let` is the general fix and is filed
  (`specs/todos/2026-12-26-compound-module-let-computed-once.md`).
- **The function depends on every `<name>_relation` of its run** when the
  typechecker orders functions. The check of a literal reads those functions'
  types, and reads them as declared only after they are checked. Without the
  edge, a literal used in `main` before its relation's `derive` reported
  "Nothing defines the relation".
- **The trace says "immortal".** `rc_mark` now emits an `immortal` event
  under `--rc-trace`, so `scripts/gc-trace-report.py` counts the cached
  program as immortal and not as live at exit. This also applies to the HTTP
  pipeline closure the pass was written for.

## Checks

- Eight tasks reading one literal at once: right total, three runs.
- `--rc-trace`: 157 cells immortal after 5 and after 50 iterations; nothing
  else of the program live at exit.
- `MARCH_UNITS=4` and `MARCH_UNITS=module` builds run.
- Not run here: a `MARCH_SANITIZE=1` build (the container has no sanitizer
  headers). CI's `sanitize-gate` covers it.

## Limits

- `--target js` and wasm32 build the program at every evaluation.
- `march facts` lists `Mod.$dl<n>` as a function, and a caller's reference to
  `Datalog.of_string_exn` now goes through it.
- A thread that loses the first-evaluation race leaves its copy allocated,
  once.

# `[P3]` RingBuf in the REPL JIT is untested since the `ring_buf_has` presence query (2026-12-18)

Found by the final review of the 2026-12-17 stdlib-fuzz fix PR.

That PR changed how compiled code reads a RingBuf answer when the element type's `Option` is boxed
at the call site (Float, Unit, `Option(_)`, a niche-shaped ADT): `emit_ring_buf_read`
(`lib/tir/llvm_emit.ml`) now declares and calls `ring_buf_has(rb, i)` before the reader and boxes
the answer from it. `test/native/ringbuf_elements.march` covers `--compile` and the interpreter;
nothing covers the REPL JIT (`lib/jit/`, `test/test_jit.ml`), where the extern must resolve
against the runtime the JIT links (`runtime/sources.list`) and the preamble `declare` must not
collide across fragments.

To do: add a `test_jit` case that, at the prompt, pushes a `Float` and an `Option(Int)` `None`
into a `RingBuf`, then `pop`s and `get`s them in separate fragments, and checks the printed
answers equal the interpreter's (`Some(2.5)`, `Some(None)`, then `None` when empty). Remember
`test_jit` needs `MARCH_BIN` set or its cases silently skip; run it through
`scripts/run-tests.sh test_jit`.

## Done (2026-12-20)

`RingBuf` is linear, so it cannot be a prompt `let`, and the `RingBuf`
module is not in the REPL's scope ("`RingBuf` is a type, not a module"):
the session uses the `ring_buf_*` builtins through generic fns typed at the
prompt (`first_of`, `pop_twice`) and a `none_buf()` that builds an
`Option(Int)` buffer holding `None`. Each read is its own fragment.

The extern and its declare were fine. Writing the test found a crash that
had nothing to do with RingBuf: a ZERO-argument fn declared at the prompt
and called from two fragments killed the JIT REPL (SIGSEGV), e.g.
`fn k() : Int do 5 end`, `k()`, `k()`. Such a call reaches the emitter as an
`EApp` of the slot's closure; in the REPL every closure apply wrapper
releases its closure, and Perceus never counts an `EApp` callee as a use,
so nothing took a reference: the first call freed the slot's closure. The
emitter's slot-closure arm (`lib/tir/llvm_emit.ml`, "EApp of a locally-bound
closure variable") now increments the closure before the call in the REPL.
A fn with parameters was not affected (its call is an `ECallPtr`, which
Perceus increments).

Tests in `test/test_jit.ml`: "RingBuf Float and Option elements at the
prompt" (JIT and interpreter: `Some(2.5)`, `(Some(2.5), None)`,
`Some(None)`, `(Some(None), None)`), and "a zero-argument prompt fn called
twice (JIT)" (also through a fn `g` that calls it twice).

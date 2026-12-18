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

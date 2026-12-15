# Freeing a deeply nested value uses bounded stack

**Done 2026-12-14.** A compiled program crashed (SIGBUS in the green-thread guard page) when it
freed a value nested a few thousand levels deep, however the value was made: a hand-built
`Json.Array([Json.Array([...])])` 5,000 deep in a debug build, about 20,000 in a release build;
`Json.parse_with_max_depth(s, 100000)` on valid input; a left-leaning tree of 100,000 nodes.

**Cause.** `Drop` (`lib/tir/drop.ml`) synthesizes `__drop$T` for each type. It releases every
child but the last with an ordinary call; the last is a tail call, which `llvm_tco` turns into a
loop (that is why a long list costs no stack). When a non-last child's type leads back to `T`
(`JsonValue -> List(JsonValue)`: the list's head is released before its tail), nested values
nest those calls, one or two frames per level.

**Change.**

- `Drop.needs_depth`: a type needs a depth only when some drop function on its cycle of types
  releases a type on that cycle in a position other than the last (`release_order` mirrors the
  builders' field filters and order). `List(String)`'s only cycle is its tail, released last, so
  it is unchanged; `List(JsonValue)`, `JsonValue`, a tree with a left subtree, and
  `Dir({name, kids: List(Dir)})` need one. Every type on a cycle gets the same answer.
- Such a type gets `__dropd$T(x, depth)` with the old body, and `__drop$T(x) = __dropd$T(x, 0)`,
  so every existing caller is unchanged. In the body (`nest_op`), a non-last release of a type on
  the cycle becomes `if depth < 128 then __dropd$C(c, depth + 1) else march_drop_nested(c,
  __drop$C)`, and the last one `__dropd$C(c, depth)`, still a tail call.
- `march_drop_nested` (`runtime/march_runtime.c`, "Deep drop without deep recursion"): the first
  call on a green thread runs the drop and then drains what it queued; calls made meanwhile only
  queue. The stack holds at most about 256 nested drops. The queue lives on the `march_proc`
  (a drop function checks for a yield at entry, so a green thread can move between OS threads
  mid-drop), with a `_Thread_local` fallback off green threads; `march_panic` resets the flag,
  as it does `log_depth`. Freeing order does not matter: everything queued is unreachable.
- Declared in `llvm_builtins.ml` (golden preambles updated), non-allocating in
  `alloc_contract.ml`, emitted with a direct function pointer in `llvm_emit.ml`; a stub in
  `march_runtime_wasm.c`.

**Checked.**

- Hand-built `JsonValue` 5,000 / 100,000 / 1,000,000 deep, `--opt 0` and `--opt 2`: freed.
- `Json.parse_with_max_depth` on valid input 100,000 deep: ok in both modes.
- A left-spine tree and a `Dir` tree 100,000 deep: freed.
- No leak: `live_allocs()` is the same after 1 and 50 rounds of build-and-free at 200,000 deep.
- New `--opt 0` parity test in `json_encode_codegen`: arrays, objects, a tree and a record type
  100,000 deep, plus a deep value freed while still shared.
- Cost: `binary_trees` at depth 21, 3.68 s vs 3.68 s. Parsing and freeing a 13 KB JSON body
  40,000 times, 1.72 s vs 1.68 s (+3%), from the extra argument and compare.

`Json.parse_with_max_depth`'s doc no longer warns that freeing a value past about 5,000
levels can crash.

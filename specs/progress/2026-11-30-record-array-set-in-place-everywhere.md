# A record's array field is set in place in wasm32 too, and right after a read (done 2026-11-30)

Reported from Ur's browser build: about 45% of the game code's busy time went
on copying moving vehicle and walker meshes, which are rebuilt every frame
through `Ur.SceneMesh.face`:

```march
fn face(m : Mesh, ...) : Mesh do
  let quads = m.quads
  let words = m.words
  let n = quads * 2
  { words: NativeArray.set_i32(NativeArray.set_i32(words, n, ..), n + 1, ..), quads: quads + 1 }
end
```

The 2026-11-20 fix (`2026-11-20-array-field-set-in-place.md`) made this write in
place natively. Two gaps remained.

## wasm32 never counted records

`runtime/march_runtime_wasm.c` counted references only for native arrays
(`MARCH_WASM_ARRAY_RC`), and its `march_alloc` (bump or tracing heap) left a new
object's count at zero. So:

- a record's last-reference drop (`march_decrc_last`) always answered "not the
  last", the drop never released the record's fields, and the array field kept
  the record's reference: every set copied the whole array. A probe appending
  200,000 values to a 1,000,000-element array in a record ran out of the 256 MiB
  heap.
- worse, FBIP's inline reuse test (`rc == 1`, in `llvm_emit`) saw a constructor
  cell's birth count of one however many holders it had, because increments of a
  non-array were dropped. Rebuilding a cell another value still held overwrote
  that value: `let a = Buf(arr, 0); let b = push(a, 5)` left `a` reading `b`'s
  array (5573 for an expected 7573 in the probe).

Now every heap object is counted as natively: `march_alloc` starts it at one,
`march_incrc`/`march_decrc` count any eight-byte-aligned object whose count is
between one and the immortal mark, and `march_decrc_last` reports the last
reference so the drop releases the fields. Nothing is freed: the allocator (bump
or tracing heap) still owns reclamation. A count of zero (an object built without
one, such as one from an external allocator that does not store it) is never
counted, so it is never reused or written in place. `MARCH_WASM_ARRAY_RC` is
accepted and no longer changes anything.

## A set as the very next binding after the last read

`insert_owned_aggregate_param_drops` released a parameter early only from a let
whose continuation consumed a native array. When the let holding the set came
straight after the dup of the field (`let words = m.words; let w2 = set_i32(words,
..)`, the shape `face` takes once inlined), the continuation of the read still
mentioned `words`, and the dup statement in between was passed over without the
test, so `m` was released after the set. The test is now asked at every let and
statement on the path (`early_release`), so the release lands right after the
last read wherever the set sits.

Native probe (200,000 appends, `face` shape): 20.7 s -> 0.28 s.

## Tests

- `test/test_codegen.ml`: `test_mesh_field_set_releases_record_first` (the drop
  precedes the set in the IR) and its compiled/interpreter parity twin.
- `scripts/test-wasm-runtime.sh`: every object is counted, with or without the old
  flag; `march_decrc_last`; `march_alloc`'s count of one; uncounted and immortal
  values left alone.
- `scripts/test-wasm-allocator.sh`: a reused block is zeroed but for its count.

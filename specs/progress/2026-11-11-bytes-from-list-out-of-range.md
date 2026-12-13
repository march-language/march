`[P2]` `Bytes.from_list` with a value outside 0..255 gives three different results on three backends (2026-11-11)

The doc string says out-of-range values are unsupported, that native backends keep the low 8 bits and
the browser raises. In fact the interpreter raises, the compiled binary wraps, and `--target js` under
node emits several bytes per bad value (six inputs become sixteen bytes).

Repro:

```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  println(to_string(Bytes.to_list(Bytes.from_list([256, 257, 511, -1, 65, 1000]))))
end
end
```

Expected: one behaviour everywhere, preferably a panic naming `Bytes.from_list`.

Actual (interpreted / compiled): interpreted: run-time error `byte_to_char: 256 out of range 0–255`. Compiled: `[0, 1, 255, 255, 65, 232]`. `--target js` + node: `[239, 160, 128, 239, 160, 129, 239, 163, 191, 239, 191, 191, 65, 239, 171, 168]`.

Source: `from_list` / `from_list_go` in `stdlib/bytes.march`, builtin `byte_to_char` in each backend.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

## Decision (2026-11-23, owner)

Refine the parameter and keep a run-time panic.

- `Bytes.from_list(xs : List({Int | _ >= 0 && _ <= 255}))`. A call the checker can show violates
  it, such as a literal `300`, is a compile error.
- Refinements are not checked at run time (`specs/lang/refinement-types.md`: a refined type
  compiles to its base type), and outside `cap verified` the checker is silent on what it cannot
  prove. Checked 2026-11-23 on a build of `4744a0830`: with the same element refinement on a test
  function, `take([1, 2, 300])` is rejected (`refinement_violated`), but
  `take(List.map([1, 2, 3], fn x -> x * 100))` passes `--check` and runs.
- So `from_list_go` also panics on a value outside 0..255, with a message naming
  `Bytes.from_list`, on every engine. Register it in `panic_surface_contracted`
  (`lib/typecheck/typecheck_modcaps.ml`) as a contracted panic.
- Check the stdlib callers: each should prove the range or come from a source that already
  guarantees it (for example `Bytes.to_list`).

## Progress (2026-12-12)

The run-time half is done: `Bytes.from_list` is the native builtin
`bytes_from_list`, and every engine panics with
`Bytes.from_list: <v> is not a byte (0..255)`
(specs/progress/2026-12-12-bytes-from-list-native.md). The parameter refinement and the
`panic_surface_contracted` entry were still open then; the next section closes them.

## Fixed (2026-12-12)

As decided: `Bytes.from_list(xs : List({Int | _ >= 0 && _ <= 255})) : Bytes`, and
the native builtin `bytes_from_list` panics with `Bytes.from_list: N is not a byte (0..255)`
(specs/progress/2026-12-12-bytes-from-list-native.md), so the interpreter, compiled code and
`--target js` stop alike.
`Bytes.from_list` is in `panic_surface_contracted` (`lib/typecheck/typecheck_modcaps.ml`).

A literal out-of-range element is `refinement_violated` at compile time on every engine.
Values the checker cannot bound (`List.map(..., fn x -> x * 100)`) reach the run-time panic.

The stdlib callers were left as they are: each passes the output of an encoder that
produces bytes (`NetFrame.encode`, `NodeCert.to_bytes`, `Msgpack`, `be64`/`len4`, constant
lists, `Bytes.to_list` round trips), none provably out of range, so none is rejected; outside
`cap verified` the checker is silent on what it cannot prove. None is in a `cap no_panic`
module.

Test: `test_bytes_from_list_out_of_range_panics` (`test/test_codegen.ml`) runs the repro
on the interpreter, compiled and under node, and the literal program through the checker.
Red before the fix (the interpreter printed `byte_to_char: 300 out of range`). The refine
audit baselines gained the new enforced refinement (393 → 394 and so on).

The contract raises 34 new precondition obligations at the stdlib's own `Bytes.from_list`
call sites. 2 are proved; 32 are `unreflectable-subject` skips, because the argument is a
computed list. The CI `conformance` ceiling on `stdlib/list.march`'s skips was raised
from 49 to 81 for them, with the per-file attribution in `.github/workflows/ci.yml`. No
other obligation moved, and those calls keep the run-time range check.

Merged with main after the native `bytes_from_list` change (PR #1491) landed there: that
change added three more stdlib call sites that pass a computed list (`cluster_node`,
`net_frame`, `node_send`), so the ceiling went from 81 to 84 for the same reason.

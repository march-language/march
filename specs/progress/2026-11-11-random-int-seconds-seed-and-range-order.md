`[P3]` `Random.int` repeats within one second; `Random.range` with `hi < lo` panics or returns out-of-range values (2026-11-11)

`Random.int` seeds a fresh generator from `unix_time` truncated to whole seconds, so every call in the
same second returns the same number. `Random.range(rng, lo, hi)` with `hi == lo - 1` stops with
`int_mod: division by zero`, and a smaller `hi` returns a value outside both orders of the interval.
Both are described in the doc strings; neither argument is refined, so nothing warns at the call site.

Repro:

```march
mod A do
needs IO.Console
needs IO.Clock
fn rt(s : String) : Int do
  match string_to_int(s) do
  Some(n) -> n
  None -> 0
  end
end
fn main(_c : Cap(IO.Console), _k : Cap(IO.Clock)) do
  println(to_string(Random.int(1, 1000000) == Random.int(1, 1000000)))
  let (a, _) = Random.range(Random.seed(7), 10, rt("5"))
  println(to_string(a))
  let (b, _) = Random.range(Random.seed(7), 10, rt("9"))
  println(to_string(b))
end
end
```

Expected: two `Random.int` calls differ (with probability 1 - 10^-6); `range` with `hi < lo` is rejected by a `lo <= hi` precondition or a named panic.

Actual (interpreted / compiled): interpreted and compiled agree: `true`, `12` (not in 5..10), then run-time error `int_mod: division by zero`.

Source: `int`, `range` in `stdlib/random.march`.

Update 2026-12-10: the `Random.int` half is fixed. It draws from the `random_int` builtin (the OS
generator natively, a self-seeded generator in the interpreter, `Math.random` on JS), so back-to-back
calls differ and `hi < lo` returns `lo`. The `Random.range` half is still open.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

## Fixed (2026-12-13)

The `Random.range` half: at run time `hi < lo` panics with `Random.range: hi <hi> is less than lo <lo>` instead of dividing by zero or returning a value outside the interval. The `Random.int` half was fixed 2026-12-10 (above). Test: `test/stdlib/test_random.march`, "range with hi < lo panics with a message".

No static refinement on `hi` (2026-12-13): a first version refined it `_ >= lo`, which filed
nine new obligations at `Random.range`'s stdlib call sites (`random.march`, `gen.march`), six
of them unprovable (computed bounds), and raised the conformance job's refine-skip count from
84 to 90 over its ceiling. A `cap verified` module calling it with computed bounds would have
stopped verifying too. The run-time panic is the fix.

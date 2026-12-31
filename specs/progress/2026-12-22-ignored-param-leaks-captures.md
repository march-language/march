# `[P2]` Compiled: a capturing lambda that ignores a heap parameter leaks its captures

Found while testing `specs/progress/2026-12-22-unit-lambda-param-released.md` against cleanup
pads. It needs neither unit nor a kill, and predates both.

```march
type T1 = T1(String -> Int)
fn call1(t : T1, s : String) : Int do match t do T1(f) -> f(s) end end

let xs = [int_to_string(n)]
call1(T1(fn _ -> List.length(xs)), int_to_string(n))
```

Compiled, each call leaves the captured list live: 100 calls grow `live_allocs()` by 200. With
`fn s -> List.length(xs) + string_length(s)` it does not grow.

Likely cause, read from the TIR and not confirmed by a fix: `Perceus.insert_dead_apply_param_drops`
puts `dec_rc _` in front of the body, so the body no longer starts with
`let xs = $clo.$fv1 in dec_rc $clo`. `Drop.rewrite_apply_clo_drop` looks for that prefix and
leaves the environment's release a plain `dec_rc $clo`, which frees the cell and not its
captures. A handler killed while parked in such a lambda leaks them too. Putting the parameter
drop after the closure prefix would keep the shape.

## Fixed (2026-12-31)

The cause was the suspected one. `Perceus.insert_dead_apply_param_drops` now puts the
drop of a dead parameter after the capture prefix and its `dec_rc $clo`, so
`Drop.rewrite_apply_clo_drop` still finds the shape it looks for. A dead parameter that
a capture shadows is dropped just before the binding that shadows it.

Test: `test/native/ignored_param_releases_captures.march`, compiled and interpreted.

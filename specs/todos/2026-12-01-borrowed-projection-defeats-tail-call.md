`[P2]` A field projected from a tuple and passed to a borrowed parameter keeps the tuple alive past a self tail call.

Found while reducing the fold leak
(`specs/progress/2026-12-01-destructured-tuple-leak-literal-record-field.md`); a different
mechanism. Compiled only. Peak memory grows with the iteration count: 168 MB for 10,000 steps
of 2,000 floats (`/usr/bin/time -l`), where a constant few MB is expected.

```march
mod TupleLeak do
  needs IO.Console

  pfn observe(a: NativeFloatArr): (NativeFloatArr, Int) do
    (NativeArray.map_float(a, fn x -> x + 1.0), 1)
  end

  pfn go(n: Int, a: NativeFloatArr): Int do
    if n == 0 do NativeArray.length_float(a)
    else
      let (a2, _v) = observe(a)
      go(n - 1, a2)
    end
  end

  fn main(): Unit needs IO.Console do
    Authority.must(println(int_to_string(go(10000, NativeArray.make_float(2000, 0.0)))))
  end
end
```

`MARCH_DUMP_TXT=tir-perceus` shows why: `go`'s `a` is inferred borrowed (Native arrays are
borrowable, `lib/tir/borrow.ml`), so `a2 = $p3.$fv0` is passed without an inc and the tuple must
outlive the call:

```
let $rc_4 : Int = go($t2, a2) in
dec_rc $p3;
$rc_4
```

The recursive call is no longer in tail position, so every frame keeps its tuple and array
until the recursion unwinds (and the C stack grows with `n`). Nothing is leaked at exit.

Likely fix: when the only thing keeping an owned aggregate alive across a self tail call is a
projection passed at a borrowed position, inc the projection and release the aggregate before
the call (the owned-parameter shape), or demote that parameter to owned. Check the cost against
`bench/tree_transform.march` and `bench/list_ops.march`.

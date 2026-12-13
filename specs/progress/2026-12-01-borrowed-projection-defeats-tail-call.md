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

## Fixed (2026-12-12)

The second option: the parameter is demoted to owned. `Borrow.loop_carried_flips`
(`lib/tir/borrow.ml`) already made a RECORD parameter owned when a call in the same
call-graph cycle passes it anything but one of the caller's borrowed parameters. It now
also covers every other borrowable parameter type, with a narrower test: the parameter is
owned when a call in the cycle passes it a variable the caller OWNS. A new walker,
`iter_calls_derived`, tracks which names are derived from the caller's borrowed parameters
(the parameter itself, a field projected from one, a variable a case over one binds, a
plain rebinding); passing one of those needs no release, so a list walk's tail or a
forwarded borrowed string keeps its parameter borrowed. Literals never flip. A TRMC
destination-passing helper's last argument (the hole it writes through) is excluded.

The repro's `go` is now `go(n:own, a:own)`; post-Perceus its recursive branch is
`inc_rc a2; dec_rc $p3; go($t2, a2)`, a tail call, and peak RSS is 4.5 MB instead of 169 MB.

Cost: `--emit-llvm --opt 2` of `bench/tree_transform.march`, `bench/list_ops.march` and
`bench/binary_trees.march` is byte-identical with and without the change, and no existing
TIR snapshot moved. Pinned by the new snapshot `test/snapshots/src/borrowed_projection_tail_call.march`.

A side effect on the TCO pending-drop list (`march_tco_defer_push`, 2026-09-26): the
shapes that used it, a fresh string handed to an in-cycle borrowed parameter
(`test/native/tco_fresh_arg_decrc.march`, `test/native/mutual_tco_forwarded_arg.march`),
now get an owned parameter, so the value is handed over and nothing is deferred. The two
`mutual_tco_codegen` tests that asserted the push now assert its absence and that the
parameter is released inside the loop. Both native fixtures still pass, including the
live-allocation check, and the mutual shape runs 20M iterations at 4.4 MB peak RSS. The
deferral code stays: it is the fallback for any in-cycle borrowed parameter that is still
handed a fresh value.

`test/native/mutual_tco_deferred_drop.march` pins that fallback. Its IR guard in
`test/dune` requires the deferred pushes, which CI caught: the new rule made that
fixture's `why` owned too. `MARCH_NO_OWNED_LOOP_ARGS=1` now turns the rule off. It is
read once per process and tagged into the CAS key (`noownloop`), like
`MARCH_NO_OWNED_CALLS`, and the fixture's two rules set it. The fixture's output is the
same with the switch on or off.

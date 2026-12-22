# A killed handler leaks a value that a match's fallback closure also captured

`[P3]` Found while checking #1638 on `main` (e754848cd). A leak, never a wrong release: valgrind
(`MARCH_MALLOC=libc`) and ASan report nothing. The same function leaks nothing when no kill
happens.

```march
type Shape = Dot | Box(String, List(String)) | Pair(Shape, Shape)
type Rec = { name : String, tags : List(String), inner : Option(Shape) }

fn stop() : Int do
  let _ = receive()
  1
end

fn pick(r : Rec, k : Int) : Rec do
  match r.inner do
    Some(Pair(Box(a, xs), other)) when k > 0 ->
      let j = stop()
      { r with tags: Cons(a, xs), inner: Some(other), name: r.name ++ int_to_string(j) }
    Some(s) -> { r with inner: Some(Pair(s, s)) }
    None -> r
  end
end
```

An actor holds a `Rec` in its state, built at run time with `inner` a `Pair(Box(..), Dot)`, and a
handler does `{ state with r: pick(state.r, 1) }`. Kill it while it is parked in `stop()`. Counted
with `live_allocs()` over 60 kills, 9 objects stay live per kill, against 13 with
`MARCH_UNWIND=off`. When main keeps its own reference to the record and sends it in the message,
the count is 0, because the leaked reference is then not the last one.

## Cause

`MARCH_DEBUG_UNWIND=2` prints `pad pick: stop() owes xs, other, a`. `r` is missing, although
every path after `stop()` releases it.

The guard makes lowering build a closure for the match's fallback, and it captures `r`. After
inlining, the arm that does not need the closure releases it in place:

```
inc_rc r;
let $jp = alloc $Clo_$jp5_pick($jp5_pick$apply, $t1, r) in
...
let $cfree = march_decrc_freed($jp) in
case $cfree of
  True() -> dec_rc $t1; __drop$Rec(r)      -- the closure's reference to r
  _ -> ();
let j = stop() in
...
__drop$Rec(r)                              -- the frame's own reference
```

`Unwind.holdings` (`lib/tir/unwind.ml`) counts what the frame holds. The `alloc` hands one
reference to the closure, which leaves the frame one. The walk then charges `__drop$Rec(r)` in
the `True` arm to the frame, though it releases the closure's reference. That arm ends at 0, the
other at 1, and the arms join at the minimum, so the pad gets nothing for `r`.

## Suggested fix

Credit the captures back. In the `True` arm of `case march_decrc_freed(c)`, where `c` was bound to
an `EAlloc` of a closure in the same function, add one reference to each heap capture before
walking the arm: freeing the environment is what hands them over. Do it only when the allocation
is in sight and owns its captures (`Drop.owning_apply_fns`). In doubt, keep today's leak.

Done when the reproducer leaves nothing live per kill and is a line of
`test/native/kill_shapes.march`, with the unwind sweeps of `specs/lang/golden/sanitize.sh` clean.
Run it under valgrind with `MARCH_MALLOC=libc` too: the bundled allocator hides a double release.

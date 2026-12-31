# A reused cell leaks its fields when the parent is dropped first

Logged 2026-12-31. Found by calling the March parser 3000 times in one process
(`specs/2026-12-31-march-parser-in-process.md`).

This program leaks 5 objects, at every `--opt` level:

```march
mod Leak do
  needs IO.Console

  type Ty = V(String) | Arrow(Ty, Ty) | Needs(Ty, Int)

  @[no_warn_recursion]
  pfn attach(t : Ty, n : Int) : Ty do
    match t do
      Arrow(a, Arrow(b, c)) -> Arrow(a, attach(Arrow(b, c), n))
      _ -> Needs(t, n)
    end
  end

  @[no_warn_recursion]
  pfn size(t : Ty) : Int do
    match t do
      V(s) -> string_byte_length(s)
      Arrow(a, b) -> size(a) + size(b)
      Needs(u, n) -> size(u) + n
    end
  end

  pfn v(n : Int) : Ty do V("v" ++ int_to_string(n)) end

  fn main() needs IO.Console do
    let t = Arrow(v(1), Arrow(v(2), v(3)))
    println(int_to_string(size(attach(t, 1))))
  end
end
```

```bash
march --rc-trace --compile -o lk leak.march && MARCH_TRACE_GC=1 ./lk
scripts/gc-trace-report.py trace/gc
```

After Perceus, `attach` has this arm:

```
inc_rc $f4;
case $f4 of
  Arrow($f8, $f9) -> dec_rc t;
    let $t1 : Ty = reuse $f4 as Ty.Arrow($f8, $f9) in ...
```

`lib/tir/llvm_case.ml` (the `rb_shared` / `rb_unique` split, used when
`body_reuses_scrut` holds) reads `$f4`'s count at arm entry. The count is 2,
because `t` still holds `$f4`, so it increments `$f8` and `$f9` for the copy it
expects to make. Then `dec_rc t` frees `t` and `$f4`'s count drops to 1. The
reuse tests the count again, finds the cell unique, and writes in place. The
two increments are never given back.

In `selfhost/parser.march` the shape is `attach_needs`, run on every
`a -> b -> c needs S` type.

Possible fix: on the reuse path, when the entry test said shared, decrement
the fields that were incremented. Or do the entry test after the leading
`dec_rc` of other variables. Run the `compiler-rc` skill's checks: snapshots,
`test_properties`, and `bench/tree_transform.march`.

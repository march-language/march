# A zero-parameter extern read as a value is typed as its result

Logged 2026-12-10 while closing item 1 of `2026-11-24-grant-extern-guard-follow-ups.md`.

```march
mod Main do
  needs IO.Console, IO.Foreign
  extern "c" : Cap(IO.Foreign) do
    fn getpid() : Int = "getpid"
  end
  let p = getpid
  fn main() do
    println(int_to_string(p))
  end
end
```

`--check` accepts it with `p : Int`, though `getpid` named without a call is a function value
(`() -> Int`). Interpreted, the run stops with `int_to_string: expected int`; compiled, the TIR is
`fn Main.p() : Int = getpid` and `p` reads a non-pid value (a test printing `p() > 0` printed
"no pid"). A one-parameter extern (`let a = labs`) is typed and run correctly.

What to do: type a bare zero-parameter extern name as `() -> R`, as a zero-parameter `fn` is,
and check that lowering then emits a function value for it (and that the grant eta in
`lib/tir/auth_rt.ml` wraps it, which item 1's fix already allows: `named_value` takes an extern
of any arity).

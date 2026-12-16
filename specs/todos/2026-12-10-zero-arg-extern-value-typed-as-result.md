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

## Re-checked 2026-12-16: not extern-specific, needs a design decision

Still reproduces on `e591fe34`. But the premise above ("as a zero-parameter `fn` is") does not
hold: a zero-parameter **user** `fn` named without a call behaves the same way.

```march
fn zero() : Int do 7 end
let q = zero
fn main() do println(int_to_string(q)) end
```

`--check` accepts it (`q : Int`), and the interpreter stops with `int_to_string: expected int`.
The type checker types every zero-parameter named function as its bare result type on purpose
(`infer_app`'s `| [], t -> t` case and the comments at "a zero-arg `fn` is typed as its bare
return type" in `lib/typecheck/typecheck.ml`); `f()` then applies nothing. The extern arm
(`DExtern`, folding `TArrow` over an empty parameter list) follows the same convention.

So the fix is not a one-line change to the extern arm: giving only externs `Unit -> R` would
make `getpid()` and `zero()` differ, and giving both `Unit -> R` changes the type of every
zero-parameter function (the `plain_let_names` / `fn_arities` checks around the `EApp` arm
exist to paper over the collapsed type). Options: (a) type zero-parameter functions as
`Unit -> R` everywhere; (b) keep the collapsed type and reject a bare reference to a
zero-parameter function or extern as a value ("write `fn -> f()`"). (b) is the small one, but it
rejects programs that are accepted today, so it was not done on release day.

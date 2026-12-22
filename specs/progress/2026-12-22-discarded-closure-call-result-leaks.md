# `[P2]` A statement that discards an owned value leaked it (compiled) (2026-12-22)

```march
fn each(k : Int, f : Int -> String) : () do
  if k == 0 do () else
    f(k)
    each(k - 1, f)
  end
end
```

`each(100, fn i -> "v" ++ int_to_string(i))` left 100 cells live, at `--opt 0` and at the
default level. `let _ = f(k)` did not. `HttpTransport`'s streaming loops leaked one String per
chunk this way.

A discarded statement lowers to `ESeq (e, rest)`. `Perceus_core.discarded_call_result_ty` turns
one that ends in a call into a dead `let`, whose release Perceus already knows how to place. It
missed these:

| Statement | Why it leaked |
|---|---|
| `f(k)`, `r.f(k)`, `h(k)` from a list: any closure call | `ECallPtr` was not accepted, and had no type |
| the same after known-call or HOF specialisation made it direct | the apply function is named by an untyped (`TPtr`) variable |
| `mk(s)` where `mk : String -> (Int -> List(String))` | typed as the INNER function's result, `List(String)`, not as a closure: the callee carries an uncurried type |
| `[x]`, `(a, b)`, `Big(..)` | not a call |
| `if c do f(k) else s end`, with `s` a variable, a literal, a field read or a constructor | every arm had to end in a call |

## Fix

- `tir_expr_ty` types a closure call from the callee's function type and the argument count
  (`call_ptr_result_ty`, the cases `Llvm_emit_call` uses) and a known call from the callee's
  definition (`known_call_ret_ty`, the rule the borrowed-argument rebind already had).
  `discarded_call_result_ty` accepts a closure call.
- The last two rows need more than a release: a constructor's type arguments are gone after
  lowering, and an arm that hands back a value something else owns needs a dup. `Lower_expr`
  binds such a statement to a `let` at its typechecked type (`drops_fresh_value`), which is what
  `let _ = e` lowers to. A statement whose paths all end in calls keeps its shape.

A closure call always returns an owned value: an apply function returns like any function, and a
`$clo_wrap` forwards its target's result. The `let _ =` path already relied on it.

## Checked

`test/native/discarded_result_leak_probe.march`: 59 legs of 1000 discarded values each, over
result types (String, List, niche and boxed Option, Float, Int, Unit, tuple, record, unboxed
aggregate, newtype, closure, atom, Result) and positions (parameter, record field, list element,
direct call, builtin, `let _`, `if`/`match` arms, local recursive function, before a tail call,
task, actor handler). 35 legs leaked before. The "shared" legs discard a value something else
holds (an argument, a record field, a list element, a captured String, a module-level `let`) and
read it afterwards. All flat at `--opt 0` and `--opt 2`, the same output interpreted, and no
error under valgrind with `MARCH_MALLOC=libc` (with the vendored mimalloc valgrind sees no cell).

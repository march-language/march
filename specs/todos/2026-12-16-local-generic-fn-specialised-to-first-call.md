`[P1]` A local generic `fn` used at several types is compiled for the first call's type (2026-12-16)

Silent miscompile; `--check` is clean and the interpreter is right.

```march
mod B2 do
  needs IO.Console
  type Meters = Meters(Int)
  fn main() needs IO.Console do
    fn show2(x) do to_string(x) end
    println(show2(Meters(1)))
    println(show2("s"))
    println(show2(2.5))
  end
end
```

| | line 1 | line 2 | line 3 |
|---|---|---|---|
| interpreted | `Meters(1)` | `s` | `2.5` |
| compiled | `Meters(1)` | `Meters(2398504452192)` | `Meters(2398504452240)` |

Run on e591fe34f. The second and third arguments' raw bits are rendered as `Meters`. With
`to_string` the result is only wrong text; a body that matches on the value or reads a field
would read memory at the wrong type.

## Cause (by reading)

Mono's in-place case for a generic local fn (`lib/tir/mono.ml:1395-1466`) takes the substitution
from `find_first_call fn.fn_name cont` (`:1418`) and specialises the one copy with it, whatever
the later calls pass.

## Fix

Specialise in place only when every call agrees on the substitution; otherwise make one instance
per substitution, or leave the fn erased. The let-bound lambda form (`let f = fn x -> …`) misses
this case altogether because its calls go through the binder; that half is
2026-10-11-to-string-erased-newtype.md, and both are step B-2 of section 2 in
specs/plans/2026-12-16-large-unblocked-bugs-plan.md. Test: the program above as a
`test/native/` golden, plus a variant whose body matches on the argument.

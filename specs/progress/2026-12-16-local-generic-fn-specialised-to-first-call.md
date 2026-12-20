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

## Fixed (2026-12-20)

`Mono.split_local_instances` (`lib/tir/mono.ml`) runs first in `rewrite_calls`'
generalized-local-fn case. It collects every direct call to each fn of the
group in the continuation (`find_all_calls`) and their substitutions. When a
fn's calls disagree, each substitution after the first gets its own copy of
the whole group, renamed `<name>$mi<k>` (self- and sibling calls renamed too),
substituted, and bound just outside the original; the calls at that
substitution are pointed at the copy. The original keeps the first call's
substitution as before. The rewritten nest then meets the same case again
with calls that agree. `Provenance.source_name_of_local` strips `$mi<k>` as it
does `$sh<k>`.

Non-call uses of the fn (passing it as a value) still take the first call's
specialisation. The let-bound lambda half is still
2026-10-11-to-string-erased-newtype.md.

Test: `test/native/local_generic_fn_several_types.march` (the repro, a
variant that matches on the argument, a recursive one, a tuple-returning one),
checked compiled, interpreted, `--jit` and `--target js`.

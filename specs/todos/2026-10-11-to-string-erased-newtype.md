`[P3]` - [ ] **Compiled `to_string` on an erased type prints a newtype or niche value as its payload.**

Filed 2026-10-11, the part of
`specs/progress/2026-10-11-to-string-newtype-in-generic-slot.md` that fix did
not cover.

```march
mod Main do
  needs IO.Console
  type Meters = Meters(Int)
  type Box(a) = Box(a)
  fn main(_c : Cap(IO.Console)) do
    let f = fn x -> to_string(x)
    println(f(Meters(1)))        -- interpreted Meters(1), compiled 1
    println(f(Box(Meters(2))))   -- interpreted Box(Meters(2)), compiled 2
  end
end
```

## Why

The let-bound lambda is not specialised, so its `to_string` sees a `TVar`
and calls the untyped `march_value_to_string`. A boxed ADT names itself
through its header type id, but a newtype or niche value has no cell, so
there is nothing to read.

## Fix direction (needs a design decision)

Either specialise such lambdas per use type, or pass a runtime type
descriptor with an erased value (a dictionary argument for `to_string`, or a
type id carried by the closure). Both change how erased code is compiled, so
this was not done as part of the printing fix.

Also seen while filing: compiling a polymorphically recursive type
(`type Nest(a) = Z(a) | S(Nest(List(a)))`) hung in deep-drop synthesis. That
type is now rejected at its declaration; see
`specs/progress/2026-10-12-nonregular-type-compiler-hang.md`.

## Decision (2026-11-23, owner)

Box a newtype or niche value when it flows into an erased (type-variable) slot of a lambda that
is not specialised, so the runtime renderer sees a header and a type id. That is one allocation
at those boundaries; equality and hashing of erased values must not change. Write a short design
note first. This unblocks 2026-10-07-module-type-layouts.md, which must not widen layouts before
it lands.

## Re-checked 2026-12-16

The repro still prints `1` and `2` compiled (run on e591fe34f); `to_string(true)` in the same erased
lambda prints `1` compiled too. Plan: specs/plans/2026-12-16-large-unblocked-bugs-plan.md, section 2.
Two constraints on the boxing decision, by reading:

- An ordinary boxed cell would change `==`: `march_poly_eq` is identity on two distinct heap cells,
  so the box needs a reserved tag that equality and compare unwrap. There is no erased hash to
  preserve.
- `Box(Meters(2))` is a newtype of a newtype, so a header on the outer value cannot name the inner
  one. The box must carry the static type's descriptor id.

Why the lambda is erased (by reading, confirm with `--dump-tir`): mono's in-place case
(`lib/tir/mono.ml:1395-1466`) looks up calls by the lambda's lifted name, and calls go through the
`let` binder. Open risk: if the call site cannot tell an erased callee from a specialised one,
boxing has to happen on every closure call of such a type, which is more than "one allocation at
those boundaries". Related miscompile in the same code:
2026-12-16-local-generic-fn-specialised-to-first-call.md.

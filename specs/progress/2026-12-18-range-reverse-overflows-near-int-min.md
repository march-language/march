# `[P3]` `Range.reverse` overflows when its stop would be below `int_min_value()` (2026-12-18)

Found in the final review of the List/Range Int-limit fix
(specs/progress/2026-12-17-list-and-range-panic-near-int-limits.md), which left this one alone.

```march
mod Main do
  needs IO.Console
  fn main() needs IO.Console do
    let r = Range.reverse(Range.new(int_min_value(), int_min_value() + 2))
    println(int_to_string(r.start))
  end
end
```

Interpreted: `The program stopped with a run-time error: attempt to subtract with overflow
[runtime_error]`.

Cause: `Range.reverse` (stdlib/range.march) builds the reversed range as
`{start: last, stop: first - r.step, step: 0 - r.step}`. The reversed stop must lie one step
past `first`; when `first` is `int_min_value()` and the step is positive, that stop is
`int_min_value() - 1`, which does not fit in an Int. (`0 - r.step` likewise overflows for a step
of `int_min_value()`; not run.)

Fix direction: build the reversed range without a stop that has to be representable, as the
other Int-limit fixes did (compare against `first` by remainder, or clamp the stop to the Int
limit once the step is known to leave no further element). Done when the repro prints
the range's last element (`int_min_value() + 1`) and a `Check.all` property that `to_list(reverse(r))` equals
`List.reverse(to_list(r))` holds for ranges touching either Int limit.

## Not fixable inside the current record (checked 2026-12-20)

The repro's range is `[int_min_value(), int_min_value() + 1]`. Its reverse must yield
`int_min_value() + 1, int_min_value()` with step `-1`. A descending range is
`(stop, start]`, so it holds `int_min_value()` only when `stop < int_min_value()`:
no Int is a valid stop. Clamping the stop to `int_min_value()` (the fix direction
above) makes `past_stop` drop `int_min_value()` itself, so `to_list(reverse(r))`
would silently lose an element instead of panicking. Remainder tricks do not
help either: every walk (`to_list`, `contains`, `size`, `last`, `is_empty`)
reads the exclusive stop.

The same holds for every ascending range whose first element is
`int_min_value()` (any step), and for every descending range whose first
element is `int_max_value()`. Ranges that only reach a limit at their far end
reverse fine.

So the fix needs one of: a different representation (an inclusive end, or a
flag), a `reverse` whose return type is not `IntRange`, or a documented panic
with a clear message for this case. That is an API decision; left open (lane B
of the 2026-12-20 todo sweep).

## Decision 2026-12-20: documented panic; a representation change is not planned

`IntRange` stays as it is. The unrepresentable cases are a documented panic.

## Fixed (2026-12-20)

`Range.reverse` (stdlib/range.march) still returns an empty range
unchanged, and otherwise checks three cases up front, before
the O(n) walk, panicking with a message that names the cause:

- step `int_min_value()`: `Range.reverse: cannot reverse a range whose step is int_min_value(): the reversed step would be above the largest Int`
- ascending, first element `int_min_value()`: `Range.reverse: cannot reverse a range that starts at int_min_value(): the reversed range would need a stop below the smallest Int`
- descending, first element `int_max_value()`: `... starts at int_max_value(): the reversed range would need a stop above the largest Int`

A second overflow surfaced while writing the property: the old reversed stop
`first - step` overflowed for any ascending range whose first element was
within one step of `int_min_value()` (e.g. `new_step(min + 1, min + 8, 3)`),
not only at the limit itself. Any stop strictly between `first` and the step
past it ends the reversed walk after `first`, so the stop is now `first - 1`
(ascending) or `first + 1` (descending), which fits whenever `first` is not the
limit the checks above refuse.

The doc string of `Range.reverse` documents the panic. `specs/lang/` does not
cover ranges, so there is no language-reference change.

Tests (test/stdlib/test_range.march, `reverse near the Int limits`): fixed
cases near both limits, a `Check.all` property that `to_list(reverse(r))`
equals `List.reverse(to_list(r))` for four families of ranges whose first
element is 1..20 off a limit and whose far end reaches 0..20 from one, the
three panic messages pinned, and empty ranges at a limit returned unchanged.
Checked interpreted (`march test`) and compiled (`--compile --test`).

`--target js`: not applicable. `int_min_value`/`int_max_value` are refused on
the JS target, and `Range.to_list` already used them before this change, so
the Range walks do not build for JS at all.

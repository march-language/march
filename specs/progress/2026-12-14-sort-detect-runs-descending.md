`[P3]` `Sort.timsort_by` does not detect descending runs (2026-11-11)

`detect_runs` only extends a run while `cmp(prev)(h)` holds, so a strictly descending input splits into
one-element runs that are each padded to 16 by insertion. The result is correct; the cost is the lost
O(n) best case on reversed input. The doc string of `detect_runs` now states this. Performance only.

Repro:

```march
mod A do
needs IO.Console
needs IO.Clock
fn main(_c : Cap(IO.Console), _k : Cap(IO.Clock)) do
  let t0 = unix_time(())
  let ys = Sort.timsort_by(List.reverse(List.range(0, 20000)), fn a -> fn b -> a <= b)
  println(to_string(List.length(ys)) ++ " sorted in " ++ to_string(unix_time(()) -. t0) ++ " s")
end
end
```

Expected: a reversed list costs about the same as an ascending one (one run, one reversal).

Actual (interpreted / compiled): descending 20000 elements takes about 12x the ascending time compiled (0.0052 s against 0.0004 s) and 2.6x interpreted (0.44 s against 0.17 s).

Source: `detect_runs` (`scan_run`) in `stdlib/sort.march`.

Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.


## Fixed (2026-12-14)

`detect_runs` in `stdlib/sort.march` now starts a descending run when the second element is
strictly smaller than the first (`cmp(prev)(h)` false), and extends it while that holds.
`scan_desc` conses each new element onto the front, so the run comes out ascending without a
reversal. Only strict descent counts, so equal keys never swap and the sort stays stable.
Compiled `--opt 2`, 100 sorts of a reversed 20,000-element list went from 10x the ascending time
to 2.5x. Test: "descending runs: sorted, and equal keys keep their order" in
`test/stdlib/test_sort.march`.

Follow-up: the first version read `cmp(prev)(h)` false as descent. Under a strict comparator
(`<`) that is also true for equal elements, so a run of ties was reversed and the sort stopped
being stable ("Sort stability" in `test/stdlib/test_text_data_fixes.march` caught it). A
descending run now needs `strictly_before(cmp, h, prev)`, the helper the stable merges already
use. The test also sorts with a `<` comparator.

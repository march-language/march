# `[P2]` `Regex.find_all`, `replace_all` and `split` are quadratic in the input (2026-12-19)

**Fixed (2026-12-19).** `nfa_find_loop` (`stdlib/regex.march`) now returns as soon as a match
is known and no live non-accepting state started at or before the match's start
(`can_improve`): a later start can never win, so only those states could lengthen or replace
it. The rule is wider than the one proposed below (it also keeps states with an *earlier*
start, which could still produce a more-leftmost match), so results are unchanged: 200,000
random pattern/subject pairs gave identical `find`/`find_all`/`replace_all`/`split` results
against the pre-fix module, and a property test checks the three against a brute-force
leftmost-longest reference. Work is linear in practice: the worst seen is about 3n (2.99n over
3,000 random pattern/subject pairs; 1.99n on the reviewer's adversarial shapes), and the
test's 4n + 4 bound is empirical rather than proven for arbitrary patterns. Compiled `--opt 2`, 1 MB: find_all 205 ms,
replace_all 193 ms, split 128 ms (34 KB was 1.5 s / 2.8 s / 1.8 s; now 4 to 6 ms). The JS
target runs the same code: 34 KB, all three, 6.4 s → 0.08 s. Regression test:
`Regex.search_steps` (an `@[stdlib_internal]` probe) counts the NFA's steps and
`test/stdlib/test_regex.march` bounds them by 4n + 4, a step count rather than a timing, so it
cannot flake; the quadratic version takes 104,081 steps against a bound of 5,124 on the test's 1.3 KB
input.

Found while timing the UTF-8 change for the 2026-12-17 regex todo (stdlib fuzz plan, Task 16).

`find_match_linear` (`stdlib/regex.march`, `nfa_find_loop`) keeps stepping to the end of the
input after it has found a match, even once no active state can still extend it. `find_all`,
`replace_all` and `split` call it once per match, so each call rescans the rest of the input:
O(input * matches). Compiled at `--opt 2`, on main before the UTF-8 change:

```
find_all("[a-z_]+", 32 KB, 3510 matches)        2.9 s
replace_all("[^a-z]", "_", 32 KB, 32760 matches) 12.2 s
find_all("[a-z_]+", 1 MB)                       did not finish in 10 minutes
```

`find` and `matches` on 1 MB take about 0.4 s, so the per-byte cost is fine; the rescan is the
problem. Fix: in `nfa_find_loop`, return `best2` as soon as a match is known and the active set
holds no state whose start is the match's start (no later start can win, and those states are
the only ones that can lengthen it). Add a timing guard test like the existing "stays fast on
input that is catastrophic for backtracking".

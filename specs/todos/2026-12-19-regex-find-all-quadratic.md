# `[P2]` `Regex.find_all`, `replace_all` and `split` are quadratic in the input (2026-12-19)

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

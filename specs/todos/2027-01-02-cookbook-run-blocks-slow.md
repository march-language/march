# The cookbook run-blocks check in the browser REPL got twice as slow in a day

CI job `browser-repl`, step "Cookbook run blocks run in the browser REPL"
(`scripts/cookbook-run-blocks-check.js`): every cookbook block, each in a fresh REPL session.

On three runs of `main` on 2027-01-02 the step took:

| main run | started (UTC) | time |
|---|---|---|
| 53257672695 | 07:06 | 86 s |
| 53270249478 | 09:23 | 114 s |
| 53281295979 | 11:18 | 163 s |

Its limit was 3 minutes. On pull request #1842 (which adds about 160 stdlib lemmas to
`crdt.march` and `vector_clock.march`) it timed out. The limit is now 8 minutes, which hides the
growth and does not explain it.

Not known:

- Which change made it slower. Between the three runs `main` took #1810 (Map laws), #1824, #1818
  (module interface hashing), #1830, #1831 and bot PRs. Runner speed differs too; three runs are
  not a measurement.
- Whether one block is slow or every block is. The script prints nothing per block without
  `--verbose`.
- Whether a fresh session re-reads stdlib modules the blocks do not use, and whether the browser
  REPL parses and checks `@[lemma]` declarations it can never run.

The sibling step over every stdlib `march>` example takes 30 s in the same job, so a fresh
session per block is the first thing to look at.

To do: time each block (`--verbose` with timestamps) on two commits of `main`, find the cause,
and bring the limit back down.

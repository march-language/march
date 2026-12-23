# Flake: the ownership explainer check counts one more "plumbing" allocation on some runs

`conformance`'s step "Check the one-owner explainer's generated data"
(`scripts/gen-ownership-data.py --check`) failed once on a PR that changed only a
Markdown file and a TSV (#1655, head `85b65eab9`, run 51248018772, job
158300254992, 2026-12-23):

```
--- docs/_data/ownership.json
+++ regenerated
-        "plumbing": 13,
+        "plumbing": 14,
-        "total": 53
+        "total": 54
```

The entry is the `inc_parallel` program (`List.pmap_n([l, r], fn half ->
inc_leaves(half), 2)`). `plumbing` is every `march_alloc` cell allocated outside the
named functions (`trace_facts` in the script): list cells, chunks, closures.

What is known:
- `main` passed the same step on `552d344eb`; the commits after it up to the PR's
  base (`b3464979e`) change only `specs/`.
- The same tree, built locally on 4-core x86-64 Linux, passes the check 7 runs out
  of 7 with `plumbing` at 13.
- So the count is not a function of the source alone. The program is parallel, and
  the trace counts runtime allocations, so one allocation appears to depend on
  scheduling (for example a task that is run inline against one that is queued, or
  a chunk allocated only when a worker picks the task up).

To do:
- Find the allocation: run the `inc_parallel` binary with `MARCH_TRACE_GC=1` in a
  loop (try under CPU load and with fewer cores) until a run reports 14, and diff
  that run's per-site table against a 13 run.
- Then either make the runtime path deterministic, or have the generator report
  only counts that do not depend on scheduling for the parallel entry (keep the
  named functions and `tasks`; drop or bound `plumbing` and `total` there).

Policy until fixed (steward skill, one-sighting flakes): one re-run; append the run
URL and the diff to this file.

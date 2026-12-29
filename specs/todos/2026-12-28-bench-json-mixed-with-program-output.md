# `forge bench --json` prints the benchmarks' own output before the JSON

`forge bench --json` says it is for CI, but each benchmark's stdout goes to
forge's stdout, before the array:

```
$ forge bench --json
832040
[
  {"name": "fib", "seconds": 0.013412, "ok": true}
]
```

Most benchmarks print a result, so the output is not valid JSON. Both
versions do this (`forge/lib/cmd_bench.ml`, `forge/march/cmd_bench.march`).
With `--json`, send a benchmark's stdout to stderr. Change both.

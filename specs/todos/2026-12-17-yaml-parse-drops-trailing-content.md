# `[P1]` `Yaml.parse` silently drops whatever follows the first top-level value (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Yaml.parse("a:\n- 1\n- 2")         -- Ok(YMap([("a", YNull)]))       the list is lost
Yaml.parse("- - 1\n  - 2\n- 3")    -- Ok(YSeq([YStr("- 1")]))
Yaml.parse("a: 1\n  b: 2")          -- Ok(YMap([("a", YInt(1))]))
Yaml.parse("a: [1, 2]]")             -- Ok, the stray `]` ignored
```

The first is the common "sequence at the key's own indent" style. A second `---` document is
dropped the same way.

Cause: `Yaml.parse` (`stdlib/yaml.march:978`, the `match parse_block(st3, 0)`) does `Ok((v, _)) -> Ok(v)` and never checks
that the parser reached the end of input. At minimum return `Err` on leftover content; the
key-indent sequence and nested `- - x` forms need real support.

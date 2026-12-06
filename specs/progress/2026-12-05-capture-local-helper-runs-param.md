# Capture pass: a local helper makes its parent "run" a parameter it only wraps

Logged 2026-12-05 (while fixing bastion's `Cmd.map` for `capture_bare_callback`).

```march
mod M do
  type Cmd(m) = CNone | CGet(String -> m)
  fn map(cmd : Cmd(a) needs c2, f : a -> b needs c) : (Cmd(b) needs (c, c2)) needs c do
    fn go(x : Cmd(a) needs c2) : (Cmd(b) needs (c, c2)) do
      match x do
      CNone -> CNone
      CGet(h) -> CGet(fn s -> f(h(s)))
      end
    end
    go(cmd)
  end
end
```

`march check --library m.march` reports `capture_unlisted_call`: "`map` runs `cmd`, which may use
what `c2` stands for". Nothing runs `cmd`'s functions; they are only wrapped in a new closure.
The same body written as a direct `match cmd do ... end` (recursing through `map` itself) checks
clean, so the over-approximation is in how a call to a local function charges the parent with
what the local function's closures capture.

Done when the example checks clean without the workaround; bastion's `Cmd.map` (bastion#27)
can then go back to a local helper if wanted.

## Fixed 2026-12-05

A function value's set flows into the set of the function that creates it (`walk_fn_value`'s
creation edge, the only kind of edge with `names = false`). `generalise` followed that edge when
it computed a scheme's flows, so `x`'s variable reached `go`'s set through the closure `go`
builds, and `go(cmd)` then put it in `map`'s called-values set: "`map` runs `cmd`".

`generalise` no longer follows a creation edge. Making a function value runs nothing; what it
holds from outside its creator already reaches the creator by the capture edges (`use_local`),
and a call of the value charges the caller through the value's own set. A helper that does call
the parameter is still reported (`test/test_captures.ml`, "a local helper that runs a parameter").

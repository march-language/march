# `march check` reports `Unknown module` for a call inside a twice-nested module

Found 2026-11-10 by `test/test_cap_mode_parity.ml` (fixture `ceiling_value`). `march check`
(`run_check_cmd`, the command `forge check`/`forge build` run) wraps every file's module in a
synthetic `LibCheck` module. On this program it reports
`error: Unknown module 'Inner'. [unknown_qualified_name]` at `Inner.go()` in `main`, while
`--check` and `--compile` accept it:

```march
mod Main do
  needs IO.Console, IO.FileRead
  mod Inner do
    needs IO.Console, IO.FileRead
    fn apply1(f : (String) -> a, p : String) : a do f(p) end
    fn go() : () do
      match apply1(file_read, "/x") do
        Ok(_)  -> println("ok")
        Err(_) -> println("e")
      end
    end
  end
  fn main(_c : Cap(IO.Console), _f : Cap(IO.FileRead)) : () do
    Inner.go()
  end
end
```

The parity test skips `ceiling_value` under `march_check` until this is fixed.

Update 2026-11-22 (`40f901bab`): still reproduces on the current `ceiling_value` fixture text (`--check` exits 0, `march check` exits 1 with ``Unknown module `Inner` ``). The reported site is now the `apply1` call inside `Inner.go` (9:27), not `Inner.go()` in `main`.

## Closed: no longer reproduces (2026-12-16)

Re-checked on `e591fe34`. `march check` accepts the current `ceiling_value_ok` fixture text
(exit 0, as `--check`), and on the reject twin it reports the same `[cap_ceiling]` as `--check`
(naming the module `Main.Inner`). No `Unknown module` diagnostic in either. The commit that
fixed it was not bisected.

The pin is the parity test itself: `ceiling_value` and `ceiling_value_ok` in
`test/test_cap_mode_parity.ml` no longer skip `march_check` (the `mc_inner_unresolved` skip
reason is deleted), and "capability checks agree across modes" passes with them.

# `IO` has no way to write to stderr without a line break

`IO.write(s)` prints `s` on stdout as it is. On stderr there is only
`IO.warn(s)`, which adds `"\n"`. The builtin underneath, `print_stderr`, does
not add one, but it is internal to the standard library
(`[stdlib_internal]`).

So a program cannot pass on, byte for byte, what a child process wrote to its
stderr:

```march
mod M do
  needs IO.Console
  needs IO.Process
  fn main() do
    match Process.run("ls", ["/nowhere"]) do
      Ok(Ok(r)) -> IO.warn(Process.stderr(r))   -- prints one "\n" too many
      _ -> Ok(())
    end
  end
end
```

Found porting `forge clean` (`forge/march/cmd_clean.march`), which shows what
`rm -rf` printed. The workaround there drops the text's last line break before
`IO.warn`; that is right only because rm ends every message with one.

Fix: an `IO.write_err(s)` (name to be chosen) next to `IO.write`, the same
capability check as `IO.warn` (`IO.Console`, `stderr`), no line break added.

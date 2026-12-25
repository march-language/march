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

Found porting `forge clean`, which shows what `rm -rf` printed; `forge version`
does the same with git. The workaround (`forge/march/run.march`) drops the
text's last line break before `IO.warn`; that is right only because rm and git
end every message with one.

The same module shows a second gap: there is no way to run a child that
writes straight to the parent's stdout and stderr, as OCaml's `Sys.command`
does. `Process.run` captures both, so the order in which the child wrote to
the two streams is lost, and nothing is shown until the child has ended.

Fix: an `IO.write_err(s)` (name to be chosen) next to `IO.write`, the same
capability check as `IO.warn` (`IO.Console`, `stderr`), no line break added.

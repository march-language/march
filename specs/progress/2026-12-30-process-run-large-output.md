# `Process.run` with more output than a pipe holds

2026-12-30.

## Compiled programs

`march_process_spawn_sync` (`runtime/march_runtime.c`) read up to 64 KiB of the child's
stdout into a buffer on the stack, then up to 16 KiB of its stderr. A pipe holds about
64 KiB. So:

- A child that printed more than that on stdout waited for room in the pipe, while the
  program read stderr, which ends only when the child does. Neither went on.
- The same happened when the child filled stderr before it closed stdout.
- When the child did end, output past the two limits was cut off without a word.

It reads whichever pipe has something now, until both are at their ends, into buffers that
grow. `Process.run_stream` uses the same function.

With that fixed, `Process.run_stream` overflowed the stack at about 30,000 lines:
`Seq.from_string_lines` called itself once for each line to drop the blank ones at the end.
It works on the reversed list now, in constant stack.

## Interpreted programs

The interpreter did not capture stderr: the child wrote to the program's own, and
`Process.stderr` gave "". It captures both now, in the same way.

Found by `forge cap query --dir stdlib` in the March forge, whose compiler run prints 770 KB.

Test: `test/native/process_run_large_output.march` (it hangs with the old runtime, so its
rule ends it after a minute), `test/stdlib/test_seq.march`.

# `Process.run` hung on a child with much output

The compiled runtime read at most 64 KiB of the child's stdout, and only then
at most 16 KiB of its stderr, into two arrays on the stack.

- More stdout than that was cut off, and the closed pipe killed the child
  (exit code -1).
- A child that filled the stderr pipe before it closed stdout waited for this
  process, which waited for stdout to end. Neither moved again.
- After 64 KiB of stdout, the read of stderr waited for a child that was
  itself blocked on stdout. The same hang.

`march_process_spawn_sync` (`runtime/march_runtime.c`) now polls both pipes
and reads whichever has data, into buffers that grow. `Process.run_stream`
goes through the same function. `waitpid` is retried when a signal interrupts it.

Test: `test/native/process_run_large_output.march`, compiled only, because
the interpreter does not capture stderr. Found by `forge lint` in March, whose
`march lint-types` child prints 350 KB for this repository.

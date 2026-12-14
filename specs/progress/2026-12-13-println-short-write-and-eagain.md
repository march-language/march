# println/print finish their write

Fixed 2026-12-13, from a downstream bug report ("println can write only part of
a line when a signal interrupts it").

`march_println` issued one `writev` and discarded its result (`(void)rc`);
`march_print`, `march_print_int` and `march_print_float` one `write` each. A
short count (a signal landing mid-write) or `EAGAIN` (stdout a non-blocking pipe
whose reader is behind) lost the rest of the line, or the whole line.

Now `write_all_iov` (runtime/march_runtime.c) loops: it retries `EINTR`,
advances past a partial write, and on `EAGAIN` waits for `POLLOUT` and retries.
`march_println` still holds `march_stdout_mu` across it, so lines do not tear;
`logbuf_write_fd` uses it too. stderr output (`march_print_stderr`, an `fwrite`
to unbuffered stdio) was already complete.

Test: `test/test_codegen.ml` "compiled println finishes its write on a
non-blocking stdout": 400 lines of 1000 bytes into an O_NONBLOCK pipe read only
after 0.3 s. Before: 65536 bytes (65 lines) arrived and the program exited 0;
after: all 400400.

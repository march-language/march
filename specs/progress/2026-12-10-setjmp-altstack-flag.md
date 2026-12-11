# A caught panic could kill a macOS server with SIGILL (2026-12-10)

## Symptom

Bastion's `test_ws_panic.sh` (25 caught panics, then 600 WebSockets) died on the
`macos-15` CI runner with `Illegal instruction: 4` and nothing on stderr, never on a
local macOS 26 machine. The crash report: `EXC_BAD_ACCESS` on an uncommitted green-stack
page, with `_sigtramp` running ON the green stack.

## Cause

On macOS, plain `setjmp` saves the thread's "on the alternate signal stack" flag and
plain `longjmp` puts it back. On the runner the saved flag was garbage (logged values:
0x4ec, 0x562, 1, ...) while the thread's real flag was 0; where it was odd, the jump
left the thread flagged. The kernel then delivers that thread's signals on the green stack
in spite of `SA_ONSTACK`, and kills the process with SIGILL when a frame does not fit, or
when the stack needs to grow (the growth handler's own frame cannot be written).

How a saved flag can be garbage: Darwin's `setjmp` reads it from a buffer that
`sigaltstack(2)` fills, without checking that the call worked. On macOS 26 a call whose
buffer straddles an uncommitted page reproduces it. Why it is so common on macOS 15 was not
established.

## Fix

The runtime uses `_setjmp`/`_longjmp`, which save neither the flag nor the signal mask. Both
belong to the OS thread, and a green thread may panic on a different one from its `setjmp`,
so restoring either was wrong anyway. It also saves the system calls each caught call made.
The one place that needed the mask, the `MARCH_TEST_TRAP_SIGNALS` handler, unblocks its
signal explicitly.

## Evidence

`macos-15` runner, `test_ws_panic`'s client, 20 runs per build:

| runtime (80d6af8d) | server died |
|---|---|
| stock | 9 |
| stock, logging each jump | 11 |
| `_setjmp`/`_longjmp` | 0 |

`test/test_no_plain_setjmp.sh` (in `runtest`) fails if plain `setjmp`/`longjmp` returns to
the runtime. There is no behavioural test: the garbage depends on stack contents a test
cannot set.

May also explain `specs/todos/2026-10-07-flake-actor-state-released-macos-exit.md` (silent
SIGILL on macos-15 after about 20 caught panics); not verified.

# Fixed: a compiled program could die of a bare SIGSEGV at exit on Linux

**Fixed 2026-12-31.** The preemption daemon called `pthread_kill` on a worker
thread that had already exited. It looks at a scheduler's `running` and `busy`,
then signals its thread; `march_sched_run` joins the workers before it stops the
daemon, so a worker could finish and be joined between the two. glibc then read
a freed thread descriptor.

**Evidence.** `test (ubuntu-24.04, forge)`, PR #1773, head 7b44b4af6, run
53018594338, job 164166232396: `forge interactive` ended with a status the test did not
expect, and the job captured a core of `forge-march` with its binary. Its backtrace:
`preempt_daemon` -> `pthread_kill(threadid=0x7f178d5fe6c0)` faulting at
0x7f178d5fefc4 (`si_code` 1), inside that thread's descriptor, while the main
thread was in `march_sched_run` -> `march_sched_preempt_stop`, past the joins.

**Why it was rare and "bare".** glibc keeps up to 40 MB of finished threads'
stacks mapped, and only a descriptor in an unmapped stack faults, so it needs
several workers or a large `ulimit -s` as well as the race. The fault is on
the daemon's thread and prints no `fatal SIGSEGV` line.

**Fix.** `g_preempt_kill_mu` (`runtime/march_scheduler.c`): the daemon holds it from
the look to the kill, and a worker takes it once after its loop has cleared
`running`, before it exits.

**Test.** `test/test_scheduler_exit_kill.c` compiles the runtime with a 5 ms gap between
the look and the kill. Without the lock it crashed in 5 of 5 runs with the
backtrace above; with it, 5 of 5 runs of 40 rounds pass.

**Not proven:** that the earlier sightings below were this crash. They fit (after
the last line of output, no runtime message), but their cores were not read.

---

The original item: `[P3]` Flake: a native fixture dies of a bare kernel SIGSEGV on Linux CI, cause unknown

**Seen** twice, both on `test (ubuntu-24.04, rest)`, both as a bare
`Segmentation fault (core dumped)` from the fixture's `sh -c ./native_X` rule:

- 2026-10-07, `native_branch_alias_tail_drop`: run 37670650765 (merge train I,
  PR #860, head 365ab779c), job 112961244787.
- 2026-10-04, `native_run_until_idle_ping_pong` (`MARCH_NUM_SCHEDULERS=14`):
  run 37167730689, job 111334108065.

The two fixtures share no code path beyond the runtime's startup and shutdown
(one is a single green thread doing string/record work, the other a 14-scheduler
actor ping-pong). Neither PR in train I touched either.

## Why "bare" matters

A compiled March program installs a SIGSEGV/SIGBUS handler in `march_sched_init`
(`runtime/march_scheduler.c`, `install_stack_growth_handler`) before `main` runs.
For any fault it does not handle as stack growth it writes
`march: fatal SIGSEGV si_code=... addr=... pc=... sched=... pid=...` and
`_exit(139)`. The shell then prints nothing. A shell-printed
`Segmentation fault (core dumped)` therefore means the process was killed by the
kernel's default action, which happens only if:

1. the signal arrived before the handler was installed (the first few ms), or
2. the handler itself faulted (SIGSEGV is blocked while it runs, so the kernel
   kills; e.g. `tl_sched->current` pointing at a dead `march_proc`), or
3. the kernel could not push a signal frame onto the per-thread 64 KiB alternate
   stack (`force_sigsegv`), e.g. a preemption tick or the SIGSEGV itself landing
   on an alt-stack page it could not fault in.

No core survives on a stock runner: its `core_pattern` pipes to apport, which drops
cores of unpackaged binaries.

## Ruled out

- **The fixture itself.** `branch_alias_tail_drop` compiled `--opt 2` from main
  d9fbbf179 (train I's code) ran clean 54,000 times on a real
  `ubuntu-24.04` x86_64 runner (AMD EPYC 7763; 24,000 idle, 30,000 under
  `stress-ng --cpu 8 --vm 2 --vm-bytes 60%`), and `run_until_idle_ping_pong` at
  14 schedulers 3,000 times under the same load: every exit 0, every output
  right (temporary workflow on a scratch branch, run 37693004310).
  Locally (Docker, Ubuntu 24.04): ~5,000 runs on arm64 (idle, 16-way parallel,
  4 schedulers pinned to one or two CPUs), 200 under `MARCH_SANITIZE=1` (ASAN
  clean), ~2,700 on x86_64 under Rosetta, all clean.
- **A full `rest` shard** (`MARCH_CI_RUNTEST_SPLIT=1 dune runtest -j 4`, arm64,
  7 GB, cores captured): no March binary crashed. (One unrelated C harness did:
  `test_reload_activate4_runner` faulted in `__march_init` of a dlopen'd stub on
  the reload-server thread. That was a pre-`march_sched_init` spawn overrunning
  its stack reservation, fixed separately:
  `specs/progress/2026-10-07-preinit-spawn-stack-overruns-reservation.md`.)
- **A signal sent from outside.** Nothing in `test/` or `scripts/` sends SIGSEGV
  to a process, so a stray kill of a recycled PID cannot produce this.
- **Memory pressure (OOM) in the failing job.** Its log has no OOM-killer or
  allocation-failure trace.
- **The runtime-object cache.** `lib/cas/runtime_archive.ml` publishes each `.o`
  with an atomic rename, so concurrent compiles cannot link a torn object.

The 54,000 clean runs set the per-run rate outside `dune runtest` at well under
1/50,000. CI hit two in roughly 37,000 native executions (about 150 Linux runs
times 250 fixtures since 2026-10-01). These are close enough that a plain rare
race is not excluded (P(0 in 57,000) is about 5% at CI's rate). Both crashes
came after the vendored mimalloc landed (fac1b606f, 2026-10-01); 52 failed
Linux job logs from September have none. That is weak evidence (P about 0.3).

## Next step

`ci.yml` now captures cores on the Linux `test` shards (`ulimit -c unlimited`,
`scripts/ci-evidence.sh`) and, when the job fails, backtraces them and uploads
them with the crashing binary and the step's full log as the
`evidence-test-<os>-<shard>` artifact (7 days; before 2026-11-11 it was
`cores-<os>-<shard>`, cores only). On the next occurrence, `p $_siginfo` separates
the three cases above: `si_code` 128 (`SI_KERNEL`) is case 3, a fault code
(1, 2) with the runtime's line missing is case 1 or 2, and the backtrace says
which; 0 or a negative code would mean a signal sent by a process after all.
Fix from that evidence, then move this file to `specs/progress/`.

## TSAN on macOS, 2026-10-11: no race found that explains it

Both fixtures were built with `MARCH_SANITIZE=thread` (macOS arm64, LLVM 22) and run
(`run_until_idle_ping_pong` at 14 schedulers 11 times, `branch_alias_tail_drop` 35
times at 1 to 14 schedulers). Every run that finished printed no TSAN report. The one
refcount race TSAN had flagged elsewhere (the plain immortal-check read in `march_decrc`,
fixed in `specs/progress/2026-10-07-macos-tsan-green-thread-races.md`) cannot cause a
fault: it compares the count against 2^40, and a mortal count cannot reach 2^40, so the
racy read always gave the right answer. So it is not the cause here.
What TSAN did show is a TSAN-only scheduler wedge (`ping_pong` wedged in all 11 runs, with
no output). That is a hang, not a fault, and it never happens in plain or ASAN builds, so
it is not this crash either
(`specs/progress/2026-10-11-macos-tsan-scheduler-wedge.md`). If that wedge turns out to be a
real lost-proc bug that TSAN's timing exposes, look at it again here.

**Update 2026-10-11:** the wedge was not a lost proc. It was TSAN deadlocking in its own
report path, re-entered through the preemption signal handler; fixed, see
`specs/progress/2026-10-11-macos-tsan-scheduler-wedge.md`. It is unrelated to this crash.

## 2026-10-12: did not reproduce under ASAN on Linux arm64

30 runs at `MARCH_NUM_SCHEDULERS=14` under `MARCH_SANITIZE=1
MARCH_DEBUG_RUNTIME=1` (`ASAN_OPTIONS=detect_leaks=0:halt_on_error=1`), Docker
`march-ci-ubuntu-step6b` (arm64, glibc 2.39), concurrently with a 6-way ASAN
sweep for load: 0 failures, no sanitizer report. Both fixtures named above (`branch_alias_tail_drop`, `run_until_idle_ping_pong`) were looped. Both are also clean in
the full `scripts/native-sanitize-sweep.sh` error pass at 1 and 14 schedulers.

## 2026-12-27: a likely third sighting, with the first core

`test (ubuntu-24.04, forge)`, PR #1710, head 62314d8f3, run 52157625772 attempt 1, job
161283167547. The test `forge version leaves the same manifest and repository from both`
failed at `forge version 1.2.3 --tag`: stdout was right, and the status was 255, which
`forge/lib/march_program.ml` returns when the `forge-march` program is killed by a signal.
So the process died after its last line of output, or while exiting. Which signal it was,
and whether the runtime printed its `fatal SIGSEGV` line, is not known: the test compares the
status first and stops there, and the job's log does not show the signal.

The job captured a core of `forge-march` (artifact `evidence-test-ubuntu-24.04-forge`, id
18001610668, kept until 2027-01-03). There is no backtrace: the test had already removed
the binary it compiled in its temp directory. The core still holds `$_siginfo` and the
registers, which is what tells the three cases above apart. `scripts/ci-evidence.sh` could
print those from the core alone when the executable is gone.

Not reproduced: 4,356 runs of the same command, six at a time on four cores (x86_64).

## 2026-12-29: the same again, with a second core

`test (ubuntu-24.04, forge)`, PR #1724, head ace9be28a, run 52471326696 attempt 1, job
162323440722. The test `forge clean leaves the same on disk from both` failed at
`forge clean --all`: stdout was right and the status was 255, so `forge-march` died of a
signal after its last line of output, as on 2026-12-27. Attempt 2 passed.

The core is in the artifact `evidence-test-ubuntu-24.04-forge`, id 18126511881, kept until
2027-01-05. The binary was gone again, so there is no backtrace. Nobody has read `$_siginfo` yet.

Not reproduced: 9,587 runs of the same command, six at a time on four cores (x86_64).

## Decision (2026-11-23, owner)

Closing rule for a flake that cannot be reproduced: it closes after 10 clean CI runs of the
test on the leg that saw it, with evidence capture on. Record the run ids in the progress file.

# `forge audit --paths`: what an upgrade changes, by call

Logged 2026-12-27.

`forge audit` compares what each dependency declares. It could not say which of the
project's calls reach a gained capability, nor see a function that starts to use a
capability its package already had.

**What landed**

- `forge/march/paths.march` (`ForgePaths`): Datalog rules over `forge facts`. A call is the
  first dependency function on a way out of the project (`entry`), stdlib steps in between
  included. The report has three parts: a recorded call that reaches more (`fresh`), a call
  that was not recorded (`started`), and code that uses a gained capability out of the
  project's reach (`idle`). The chains are read from the proofs the engine keeps.
- `forge.caps.lock` ends in a `[calls]` section, written by `forge audit --record`. Its keys
  are not ones the older readers look for, so an older forge reads the file as before.
  `Cmd_audit.update_baseline` (`--accept-caps`) keeps the section.
- `forge/lib/cmd_audit_paths.ml`: collects the facts, without dependency grants, since an
  upgrade that exceeds its grant is what the report is for. `forge add` and `forge deps` call
  it when they refuse, and record the changed packages' calls when they accept.
- Only a report: exit status 0. The pass or fail rules of `forge audit` did not change.

**Why the calls are stored, and not all the facts.** The facts of a project are thousands of
lines and hold machine paths. The calls are one table per dependency function the project
uses, and the file is committed, so CI and other people can compare.

**Tests.** `forge/test/test_audit_paths.ml`: 16 generated upgrades against a plain graph
search (the recorded calls, the report, and every chain checked step by step), a file without
the section, a wider recorded capability, a value of unknown origin, and `forge deps` refusing
and accepting.

**Limits.** Test bodies are not in `forge facts`, so calls made only by tests are not listed.

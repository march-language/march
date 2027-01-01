# `forge cap inspect` and `forge cap run` in March

2027-01-01. The rest of round 5a of `specs/plans/2026-12-30-forge-in-march-plan.md`, and the end of phase 5.

One command is a security gate and the other a sandbox, so the split is careful. Reading a binary stays with the compiler
(`march cap-binary FILE`, `Cmd_cap.binary_text`), and so do the tables of symbols, the ceiling and the resolving of
declared directories. The report, the gate and the sandbox are in March (`forge/march/cap_binary.march`,
`forge/march/cap_sandbox.march`). An answer without its last line is refused. The program a person runs gets their
MARCH_GRANT back. With a compiler that has no `cap-binary`, forge does the work in OCaml.

`Cap_sandbox.command` is new in the OCaml version: it gives the command line for any of the sandboxes, so a test can ask for
all of them on one machine.

Found on the way: compiled March releases a record field twice when it is the value of a branch
(`specs/todos/2027-01-01-branch-value-field-released-twice.md`). `forge cap inspect --json` aborted after its output for
one of the test's programs. `ForgeCapBinary.inspect` avoids the shape.

Tests, in `forge/test/test_forge_march.ml`:

- `test_sandbox_agrees`: profile, flags, notes and command line over all 1,024 sets of ten capabilities, each with eight
  kinds of declared directories.
- `test_cap_binary_agrees`: 20 programs with 21 forms of the two commands. Where the machine has a sandbox, the programs
  run in it and say what they could read and write.
- `test_program_counts_balance`: `march --verify-tir` over the whole program. It reports the double release above.

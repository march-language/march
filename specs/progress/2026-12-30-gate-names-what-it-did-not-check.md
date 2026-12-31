# The capability gate names the packages it did not check

2026-12-30. `gate_dependency_change` (`forge/lib/cmd_audit.ml`) and
`forge/march/gate.march`.

The gate gets the packages whose lock entry is new, and compares what it finds for them
in `[deps]` with forge.caps.lock. A package for development or tests is not in that walk,
so it had no change, and the gate printed `no new authority requested` with its name. It
prints that only for packages it looked at now, and `not checked: NAME` for the others.

Whether it should look at them is open:
`specs/todos/2026-12-30-capability-gate-skips-development-dependencies.md`.

Test: `forge/test/test_add_cap_gate.ml`, `forge/test/test_forge_march.ml` (`forge add`).

# CI never runs a program inside the Linux sandbox of `forge cap run`

`[P3]` 2027-01-01. Ubuntu 24.04 does not let an unprivileged program make a user namespace
(`kernel.apparmor_restrict_unprivileged_userns`), so `bwrap` is installed on GitHub's Ubuntu machines and cannot start. Two tests
notice and check less:

- `forge/test/test_cap_sandbox.ml`, "forge cap run enforces a declared scope";
- `forge/test/test_forge_march.ml`, "forge cap inspect and run judge and confine the same from both", which then only compares
  how both versions report bubblewrap's error.

`sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0` in the set-up of the ubuntu `forge` job would let both run in
full. Expect the first one to run on Linux in CI for the first time (`2026-08-04-path-scope-followups.md`).

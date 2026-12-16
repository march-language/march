# Capability attribution: authority entering through indirect calls is charged to the entry module

**Logged:** 2026-11-11 (phase 2b, Task 6 re-review)

`Cap_attrib.reach_from` (`lib/tir/cap_attrib.ml`) walks the static reverse call graph. Authority
that reaches a capability-using function only through a function value or a stdlib-internal
indirect call (an actor run by stdlib, a spawned task, a stored callback, `Socket.write` passed as
a value) has no static caller, so a lifted stdlib lambda whose host is reached that way falls back
to its own owner: the entry module. A nested module that triggers such a call can therefore rely
on the entry module's `needs` line instead of declaring its own.

This predates the host-charging fix (`specs/progress/2026-11-11-cap-attrib-stdlib-lambdas.md`),
which kept the fallback deliberately: without it, 4 cluster fixtures in `test_cap_mode_parity`
were wrongly rejected as `NetKernel` (a stdlib module, which declares nothing).

**Done when:** attribution follows the function value back to the module that created or passed
it (e.g. charge a closure's capabilities to the module that built it, tracked through Defun's
provenance), the cluster fixtures stay accepted, and a regression fixture shows a nested module
passing `Socket.write` as a value is rejected without its own `needs`.

## Re-checked 2026-12-16: mostly fixed; one route left

Since 2026-12-10 (6365cce8c, atom edges in `Cap_attrib.add_atoms`) a nested module without the
`needs` is rejected by name for: a stdlib fn stored in a Vault and called later, an actor it
declares that `main` spawns, and `Task.async_stream(xs, File.exists)` (`--check` and `--compile`);
and for a stdlib fn passed to a user HOF, to `List.map`, or returned as a value (`--check`; the
`--compile` run of those probes stopped on an unrelated `cap_needs`). `Socket.write` by value is
accepted by design now (socket writes are handle uses that charge nothing), so the "done when"
above is no longer a valid target; use `File.read` / `File.exists`.

Still wrong: `march --check test/native/topology_place.march` exits 0, and `march check` on the
same file exits 1 charging `LibCheck` for `IO.Clock`, `IO.Console`, `IO.Mut` and `IO.Spawn`. Three
routes still reach the entry-module fallback (by reading; which one Topology takes is not
established): a host with no static caller (`cap_attrib.ml:317`), a cycle read as "nobody"
(`:310`), and a host that is gone. The "4 cluster fixtures in `test_cap_mode_parity`" could not be
found in that file. Plan: specs/plans/2026-12-16-large-unblocked-bugs-plan.md, section 3.

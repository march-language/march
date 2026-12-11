# ocap p6: grants written in a dependency's own forge.toml are not applied

Logged 2026-11-22 by ocap phase 6 (specs/plans/2026-11-22-ocap-p6-grants-plan.md, Q1 and
decision 14).

Only the root project's `forge.toml` grants. If package A's manifest grants its dependency B
something, the build ignores it: `Cmd_build.dep_grants_text` writes the root project's grants
only, and `forge audit` lists each such grant as
`grant from A's forge.toml not applied (...)` (`Cmd_audit.dc_nested_grants`).

A nested grant should hold only on calls from A into B, not on the app's own calls into B,
which the app never agreed to limit. That needs per-edge frames (a grant keyed by the calling
package as well as the callee's), a different mechanism from phase 6's per-package wrappers
(`Auth_rt.grants`), which enter the grant on every call from outside B.

What to do: design per-edge grant frames (the call site's package decides which grant is
entered), extend the grants file with a fifth field naming the granting package, apply them
in all five runtimes, and turn the audit's "not applied" note into an applied grant. Pin it
with a conformance fixture where A's grant refuses A's call into B and the app's direct call
into B is allowed.

## Shipped 2026-12-11

Design: `specs/2026-12-10-ocap-nested-grants-design.md`; plan:
`specs/plans/2026-12-11-ocap-nested-grants-plan.md`.

- The grants file gained six-field "edge" lines (`Dep_grants.edge`): B, B's root, A's
  manifest line, scope, A, A's root. forge writes one per grant in a closure package's
  manifest (`Cmd_build.nested_grant_lines`), against the loaded install of B; a missing
  install is an error. `forge audit` reports them as applied.
- Compile time: `Typecheck.check_dep_grants` checks every function of A against each edge
  A -> B (`dep_grant_exceeded`, primary span at A's manifest line); golden
  `test/errors/dep_grant_exceeded_6`.
- Run time, compiled (native, `--jit`, JS): `Auth_rt.edges` retargets A's calls to B
  functions, and B function values taken in A, to per-edge wrappers `f$edge<i>` that enter
  `Authority.grant_layer("<B> (granted by <A>)", scope)`; skipped where the checker proved an
  unscoped edge changes nothing. Interpreter and REPL: `Eval.edge_read` wraps a B fn read in
  A's code the same way.
- Tests: `test/test_dep_grants.ml` (dep_grant_check 14-18, frames 0-3), conformance
  fixtures `nested_grant_edge` and `nested_grant_value` (five modes) via the runner's new
  `-- NESTED:` header.
- Final review fixes: a scoped edge reached only through interface dispatch is
  `dep_grant_exceeded` (no run-time wrapper on that path); a function value held by B's
  module-level `let` and read in A is framed (compiled: the edge wrapper of the zero-arg let
  fn returns a framed closure; interpreter: `Eval.edge_let_values`); the REPL runs the static
  check when only nested grants exist; the resolver's one-module-name-one-side check runs
  under nested grants; JIT REPL fragments keep fn owners across lowerings and build a
  wrapper from the reference's type for a fn an earlier fragment compiled.

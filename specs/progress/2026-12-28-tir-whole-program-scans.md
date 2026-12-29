# Three whole-program scans in the TIR passes

Found by the profile in `specs/plans/audits/2026-12-28-tir-dev-build-profile.md`. Output unchanged.

- **TRMC built a kind table per function.** `Trmc.crosses_actor_boundary` asks whether a function
  returns an actor's struct, and built a `Kind.table` from the module's whole type list to ask it, once
  for every function and nested function. It asks the type list now (`Kind.declares_actor_struct`):
  315 ms to 26 ms on forgepm. The time was in the `dce-pre-mono` stamp, whose name does not suggest it.
- **`Kind.find_variant` searched the type list on every call.** The table now holds an index by name,
  the first declaration of a name kept, as the search did. That was half of what the drop pass spent
  (0.37 s to 0.21 s for the stage).
- **`Auth_rt.reaching`** (which functions reach an actor spawn, a function value, the authority)
  scanned every function until nothing changed, and runs three times per compile with grants. It now
  spreads from callee to caller. Same least fixpoint.
